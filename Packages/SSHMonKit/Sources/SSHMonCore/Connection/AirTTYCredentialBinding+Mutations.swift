import Foundation

extension AirTTYCredentialBindingRegistry {
    /// Record edit without any material write: identity-affecting changes retire, display-only ones do not (B.19-4).
    public func performServerMutation(_ server: ServerDefinition) {
        mutate { applyServerLocked(server) }
    }

    /// macOS record edit whose operation writes or clears this record's material (Keychain is not revisioned):
    /// the live identity is updated, then the write runs under the same lock — no reader observes a new secret
    /// through an old snapshot — and the record's material revision rotates afterwards, even when the write
    /// failed part-way (B.21 K9-6), so every snapshot that authenticated with the old material retires.
    public func performServerMutation(_ server: ServerDefinition, writingMaterial write: () throws -> Void) rethrows {
        try mutate {
            let previous = servers[server.id]
            applyServerLocked(server)
            defer { rotateMaterialLocked([.server(server.id)]) }
            do {
                try write()
            } catch {
                // The caller keeps the previous record: restore its identity (the rotation above still retires).
                if let previous { servers[server.id] = previous } else {
                    retiredServerRevisions[server.id] = configurationRevision
                    servers.removeValue(forKey: server.id)
                }
                throw error
            }
        }
    }

    private func applyServerLocked(_ server: ServerDefinition) {
        let previous = servers[server.id]
        let nextIdentity = Self.serverIdentity(for: server)
        configurationRevision += 1
        let unchanged = previous.map { $0.identity == nextIdentity } ?? false
        servers[server.id] = ServerEntry(
            identity: nextIdentity,
            authRevision: unchanged ? (previous?.authRevision ?? configurationRevision) : configurationRevision,
            mutationRevision: configurationRevision,
            sourceRevision: unchanged ? (previous?.sourceRevision ?? AirTTYSourceRevisions.generate()) : AirTTYSourceRevisions.generate()
        )
    }

    /// Jump record edit without any material write.
    public func performJumpMutation(_ jump: SSHJumpChannel) {
        mutate { applyJumpLocked(jump) }
    }

    /// Jump record edit whose operation writes or clears the jump's material: rotates the jump's material revision
    /// and recursively retires every dependent jump and server snapshot, also after a partial write (K9-6).
    public func performJumpMutation(_ jump: SSHJumpChannel, writingMaterial write: () throws -> Void) rethrows {
        try mutate {
            let previous = jumps[jump.id]
            applyJumpLocked(jump)
            defer { rotateMaterialLocked([.jump(jump.id)]) }
            do {
                try write()
            } catch {
                if let previous { jumps[jump.id] = previous } else {
                    retiredJumpRevisions[jump.id] = configurationRevision
                    bumpAffectedServersLocked(jumpID: jump.id, revision: configurationRevision)
                    jumps.removeValue(forKey: jump.id)
                }
                throw error
            }
        }
    }

    private func applyJumpLocked(_ jump: SSHJumpChannel) {
        let previous = jumps[jump.id]
        let nextIdentity = Self.jumpIdentity(for: jump)
        let identityChanged = previous?.identity != nextIdentity
        configurationRevision += 1
        jumps[jump.id] = JumpEntry(
            identity: nextIdentity,
            authRevision: identityChanged ? configurationRevision : (previous?.authRevision ?? configurationRevision),
            mutationRevision: configurationRevision,
            sourceRevision: identityChanged ? AirTTYSourceRevisions.generate() : (previous?.sourceRevision ?? AirTTYSourceRevisions.generate())
        )
        if identityChanged { bumpAffectedServersLocked(jumpID: jump.id, revision: configurationRevision) }
    }

    /// B.21 K9-6 — the single entry for an authentication-material write that changes no record field (saving or
    /// clearing a password / passphrase, generating, importing or replacing a key — same URI included —, rotating
    /// a certificate, manual jump secrets, identity-profile secrets). The write runs under the registry lock; then,
    /// whether it completed or failed part-way, every endpoint whose material it may have touched gets a new
    /// `credentialRevision`, and every snapshot depending on it (servers behind a jump, records bound to an identity
    /// profile) invalidates the corresponding provider requests.
    @discardableResult
    public func performMaterialWrite<Result>(_ owners: Set<AirTTYMaterialOwner>, _ write: () throws -> Result) rethrows -> Result {
        try mutate {
            defer { rotateMaterialLocked(owners) }
            return try write()
        }
    }

    /// macOS deletion: retires the record (and every snapshot referencing it) before the Keychain cleanup runs.
    public func performServerDeletion(id: UUID, operation: () throws -> Void) rethrows {
        try mutate {
            configurationRevision += 1
            retiredServerRevisions[id] = configurationRevision
            servers.removeValue(forKey: id)
            observations[.server(id)] = nil
            try operation()
        }
    }

    public func performJumpDeletion(id: UUID, operation: () throws -> Void) rethrows {
        try mutate {
            configurationRevision += 1
            retiredJumpRevisions[id] = configurationRevision
            bumpAffectedServersLocked(jumpID: id, revision: configurationRevision)
            jumps.removeValue(forKey: id)
            observations[.jump(id)] = nil
            try operation()
        }
    }

    /// Rotates the material revision of every endpoint owned by `owners` (and, for jumps, retires dependents).
    func rotateMaterialLocked(_ owners: Set<AirTTYMaterialOwner>) {
        configurationRevision += 1
        let revision = configurationRevision
        var serverIDs: Set<UUID> = []
        var jumpIDs: Set<UUID> = []
        for owner in owners {
            switch owner {
            case .server(let id): serverIDs.insert(id)
            case .jump(let id): jumpIDs.insert(id)
            case .identityProfile(let id):
                serverIDs.formUnion(servers.filter { $0.value.identity.identityID == id }.keys)
                jumpIDs.formUnion(jumps.filter { $0.value.identity.identityID == id }.keys)
            }
        }
        for id in serverIDs {
            guard let entry = servers[id] else { continue }
            servers[id] = ServerEntry(
                identity: entry.identity, authRevision: revision, mutationRevision: revision,
                sourceRevision: AirTTYSourceRevisions.generate()
            )
        }
        for id in jumpIDs {
            guard let entry = jumps[id] else { continue }
            jumps[id] = JumpEntry(
                identity: entry.identity, authRevision: revision, mutationRevision: revision,
                sourceRevision: AirTTYSourceRevisions.generate()
            )
            bumpAffectedServersLocked(jumpID: id, revision: revision)
        }
    }

    func bumpAffectedServersLocked(jumpID: UUID, revision: UInt64) {
        var affectedJumps: Set<UUID> = [jumpID]
        var expanded = true
        while expanded {
            expanded = false
            for (id, entry) in jumps {
                if let parent = entry.identity.parentJumpChannelID, affectedJumps.contains(parent),
                   affectedJumps.insert(id).inserted {
                    jumps[id] = JumpEntry(
                        identity: entry.identity, authRevision: revision, mutationRevision: revision, sourceRevision: entry.sourceRevision
                    )
                    expanded = true
                }
            }
        }
        for (sid, entry) in servers {
            if let jid = entry.identity.jumpChannelID, affectedJumps.contains(jid) {
                servers[sid] = ServerEntry(
                    identity: entry.identity, authRevision: revision, mutationRevision: revision, sourceRevision: entry.sourceRevision
                )
            }
        }
    }
}
