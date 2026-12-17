import Foundation

extension AirTTYCredentialBindingRegistry {
    /// Called under the issuance lock. The factory only acquires a lease, never reads a secret.
    public func setMaterialRetention(_ retain: @escaping @Sendable ([String: String]) -> any Sendable) {
        lock.withLock { retainFields = retain }
    }

    static func storageFields(_ fields: [String: String]?, identityID: UUID?) -> [String: String]? {
        guard let identityID, let shared = SSHIdentityRegistry.shared.profile(for: identityID)?.credentialFields else {
            return fields
        }
        return (fields ?? [:]).merging(shared) { _, profile in profile }
    }

    func storageFieldsLocked(_ binding: AirTTYCredentialIdentityBinding) -> [String: String] {
        var result: [String: String] = [:]
        for reference in [binding.credentialRef] + binding.jumpHops.map(\.credentialRef) {
            let fields: [String: String]?
            switch reference {
            case .server(let id): fields = servers[id]?.fields
            case .jump(let id): fields = jumps[id]?.fields
            case nil: continue
            }
            if let fields { result.merge(fields) { current, _ in current } }
        }
        return result
    }

    // Validate the full chain before changing any record. An identical declaration
    // can reuse its snapshot but cannot lower the high-water mark.
    func acceptObservationsLocked(
        _ target: AirTTYConnectionTarget, binding: AirTTYCredentialIdentityBinding, commit: Bool
    ) -> Bool {
        var pending: [AirTTYCredentialRef: (sequence: UInt64, declaration: AirTTYEndpointAuthDeclaration)] = [:]
        func accept(_ ref: AirTTYCredentialRef?, _ seq: UInt64, _ declaration: AirTTYEndpointAuthDeclaration) -> Bool {
            guard let ref else { return true }
            if let previous = observations[ref], seq <= previous.sequence {
                return declaration == previous.declaration
            }
            pending[ref] = (seq, declaration)
            return true
        }
        guard accept(binding.credentialRef, target.observedSeq, binding.declaration) else { return false }
        for (hop, bound) in zip(target.jumpChain ?? [], binding.jumpHops) {
            guard accept(bound.credentialRef, hop.observedSeq, bound.declaration) else { return false }
        }
        if commit { observations.merge(pending) { _, new in new } }
        return true
    }

    func registerDeclarationsLocked(
        _ binding: AirTTYCredentialIdentityBinding, transitChanges: inout Set<AirTTYCredentialRef>
    ) -> Bool {
        let previous = configurationRevision
        func register(_ reference: AirTTYCredentialRef?, _ declaration: AirTTYEndpointAuthDeclaration) {
            switch reference {
            case .server(let id):
                if let old = servers[id]?.declaration, old != declaration {
                    configurationRevision += 1
                    servers[id]?.authRevision = configurationRevision
                    servers[id]?.publishSeq = AirTTYPublicationSequence.shared.next()
                }
                servers[id]?.declaration = declaration
            case .jump(let id):
                if let old = jumps[id]?.declaration, old != declaration {
                    configurationRevision += 1
                    jumps[id]?.authRevision = configurationRevision
                    jumps[id]?.publishSeq = AirTTYPublicationSequence.shared.next()
                    if reference != binding.credentialRef { transitChanges.insert(.jump(id)) }
                    bumpAffectedServersLocked(jumpID: id, revision: configurationRevision)
                }
                jumps[id]?.declaration = declaration
            case nil: break
            }
        }
        for hop in binding.jumpHops { register(hop.credentialRef, hop.declaration) }
        register(binding.credentialRef, binding.declaration)
        return previous != configurationRevision
    }

    public var currentRevision: UInt64 {
        lock.withLock { configurationRevision }
    }

    /// Captured on editor open. Includes inherited jump changes and the account generation.
    public func editorRevision(_ reference: AirTTYCredentialRef) -> String? {
        lock.withLock {
            switch reference {
            case .server(let id):
                return servers[id].map { "\(accountGeneration):\($0.authRevision):\($0.sourceRevision)" }
            case .jump(let id):
                return jumps[id].map { "\(accountGeneration):\($0.authRevision):\($0.sourceRevision)" }
            }
        }
    }

    /// True while the snapshot still names the live record identities, revisions and account.
    public func isCurrent(_ snapshot: AirTTYAuthSnapshot, target: AirTTYConnectionTarget) -> Bool {
        lock.withLock {
            snapshot.binding.matchesTarget(target)
                && issuedVersions[snapshot.binding.snapshotKey]?.matches(snapshot) == true
                && isLiveLocked(snapshot.binding)
        }
    }

    /// Saved records declare their registry revision; any endpoint without a live record gets a fresh one.
    func sourceRevisionsLocked(for target: AirTTYConnectionTarget, temporary: Bool) -> AirTTYSourceRevisions {
        let targetRevision: String? = switch target.credentialRef {
        case .server(let id): servers[id]?.sourceRevision
        case .jump(let id): jumps[id]?.sourceRevision
        case nil: nil
        }
        var saved: [String: String] = [:]
        for hop in target.jumpChain ?? [] {
            if case .jump(let id) = hop.credentialRef, let revision = jumps[id]?.sourceRevision { saved[hop.id] = revision }
        }
        let fresh = AirTTYSourceRevisions.fresh(hopIDs: (target.jumpChain ?? []).map(\.id), known: saved)
        return AirTTYSourceRevisions(target: temporary ? fresh.target : (targetRevision ?? fresh.target), hops: fresh.hops)
    }

    func makeBindingLocked(for target: AirTTYConnectionTarget) -> AirTTYCredentialIdentityBinding {
        var targetRev: UInt64 = 0
        var targetMutRev: UInt64 = 0
        var targetCredentialRevision: String?
        switch target.credentialRef {
        case .server(let sid):
            let fallback = retiredServerRevisions[sid] ?? 0
            targetRev = servers[sid]?.authRevision ?? fallback
            targetMutRev = servers[sid]?.mutationRevision ?? fallback
            targetCredentialRevision = servers[sid]?.identity.credentialRevision
        case .jump(let jid):
            let fallback = retiredJumpRevisions[jid] ?? 0
            targetRev = jumps[jid]?.authRevision ?? fallback
            targetMutRev = jumps[jid]?.mutationRevision ?? fallback
            targetCredentialRevision = jumps[jid]?.identity.credentialRevision
        case nil:
            break
        }
        var hopRevs: [String: UInt64] = [:]
        var hopMutRevs: [String: UInt64] = [:]
        var hopCredentialRevisions: [String: String] = [:]
        for hop in target.jumpChain ?? [] {
            guard case .jump(let jid) = hop.credentialRef else { continue }
            let fallback = retiredJumpRevisions[jid] ?? 0
            hopRevs[hop.id] = jumps[jid]?.authRevision ?? fallback
            hopMutRevs[hop.id] = jumps[jid]?.mutationRevision ?? fallback
            hopCredentialRevisions[hop.id] = jumps[jid]?.identity.credentialRevision
        }
        return AirTTYCredentialIdentityBinding(
            target: target,
            accountScope: accountScope,
            accountGeneration: accountGeneration,
            configurationRevision: configurationRevision,
            targetAuthRevision: targetRev,
            hopAuthRevisions: hopRevs,
            targetMutationRevision: targetMutRev,
            hopMutationRevisions: hopMutRevs,
            targetCredentialRevision: targetCredentialRevision,
            hopCredentialRevisions: hopCredentialRevisions
        )
    }

    func isLiveLocked(_ binding: AirTTYCredentialIdentityBinding, jumpOnly: Bool = false) -> Bool {
        guard !binding.superseded, binding.accountScope == accountScope, binding.accountGeneration == accountGeneration else { return false }
        if !jumpOnly {
            switch binding.credentialRef {
            case .server(let serverID):
                guard binding.serverID.lowercased() == serverID.uuidString.lowercased(),
                      let entry = servers[serverID], entry.authRevision == binding.targetAuthRevision,
                      matchesServer(entry.identity, binding: binding) else { return false }
            case .jump(let jumpID):
                guard binding.serverID.lowercased() == "jump:" + jumpID.uuidString.lowercased(),
                      let entry = jumps[jumpID], entry.authRevision == binding.targetAuthRevision,
                      entry.identity.method == binding.declaration.authMethod, entry.identity.paths.accepts(binding.declaration),
                      entry.identity.parentJumpChannelID.map(AirTTYCredentialRef.jump) == binding.jumpHops.last?.credentialRef,
                      entry.identity.host == binding.host, entry.identity.port == binding.port,
                      entry.identity.username == binding.username else { return false }
            case nil:
                break
            }
        }
        var parent: UUID?
        var visited = Set<UUID>()
        for hop in binding.jumpHops {
            guard case .jump(let jumpID) = hop.credentialRef else {
                if binding.credentialRef != nil || parent != nil { return false }
                continue
            }
            guard visited.insert(jumpID).inserted, hop.id == jumpID.uuidString.lowercased(),
                  let entry = jumps[jumpID], entry.identity.parentJumpChannelID == parent,
                  entry.identity.method == hop.declaration.authMethod, entry.identity.paths.accepts(hop.declaration),
                  entry.authRevision == binding.hopAuthRevisions[hop.id],
                  entry.identity.host == hop.host, entry.identity.port == hop.port,
                  entry.identity.username == hop.username else { return false }
            parent = jumpID
        }
        return true
    }

    private func matchesServer(_ identity: ServerIdentity, binding: AirTTYCredentialIdentityBinding) -> Bool {
        let endpoint = identity.endpoint
        let dynamic = endpoint.peerService == .hostSSH && identity.jumpChannelID == nil &&
            binding.jumpHops.isEmpty && binding.dynamicHostSSHPort == binding.port &&
            binding.host == ServerDefinition.hostSSHPlaceholderHost
        guard !binding.local, identity.method == binding.declaration.authMethod, identity.engine == binding.engine,
              identity.paths.accepts(binding.declaration),
              endpoint.host == binding.host, endpoint.port == binding.port || dynamic,
              endpoint.username == binding.username,
              endpoint.sshConfigAlias == binding.sshConfigAlias,
              endpoint.peerNodeID == binding.peerNodeID,
              endpoint.peerService == binding.peerService else {
            return false
        }
        let expectedLeafJumpID = binding.jumpHops.last.flatMap { hop -> UUID? in
            if case .jump(let jid) = hop.credentialRef { return jid }
            return nil
        }
        return identity.jumpChannelID == expectedLeafJumpID
    }

    func matchesWriteBindingLocked(
        binding: AirTTYCredentialIdentityBinding,
        target: AirTTYConnectionTarget,
        reference: AirTTYCredentialRef,
        jumpHop: Int?
    ) -> Bool {
        guard binding.matchesTarget(target), isLiveLocked(binding) else { return false }
        if let hopIndex = jumpHop {
            guard binding.jumpHops.indices.contains(hopIndex),
                  binding.jumpHops[hopIndex].credentialRef == reference,
                  case .jump = reference else { return false }
        } else {
            guard binding.credentialRef == reference else { return false }
        }
        switch binding.credentialRef {
        case .server(let serverID):
            guard servers[serverID]?.mutationRevision == binding.targetMutationRevision else { return false }
        case .jump(let jumpID):
            guard jumps[jumpID]?.mutationRevision == binding.targetMutationRevision else { return false }
        case nil:
            break
        }
        for hop in binding.jumpHops {
            guard case .jump(let jumpID) = hop.credentialRef else { continue }
            guard jumps[jumpID]?.mutationRevision == binding.hopMutationRevisions[hop.id] else { return false }
        }
        return true
    }
}
