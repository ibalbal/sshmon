import SSHMonShared
#if os(macOS)
import SSHMonCore

extension SSHConnectionConfiguration {
    /// Builds a credential-free `AirTTYConnectionTarget` from non-secret metadata only.
    public func connectionTarget(
        local: Bool = false,
        peerNodeID: String? = nil,
        persistentSession: AirTTYPersistentSession? = nil,
        credentialStore: (any CredentialsStoring)? = nil
    ) throws -> AirTTYConnectionTarget {
        let store = credentialStore ?? CredentialsStore(service: AirTTYDataRoot.process.macCredentialService, allowInteraction: false)
        return try connectionTarget(local: local, peerNodeID: peerNodeID, persistentSession: persistentSession) {
            AirTTYMacCredentials.targetIdentityMetadata(for: $0, credentialStore: store)
        }
    }

    /// Returns the snapshot-bound `AirTTYCredentialSource` for `target` (see `AirTTYMacCredentials.credentialSource`).
    public func credentialSource(
        target: AirTTYConnectionTarget,
        registry: AirTTYCredentialBindingRegistry?,
        local: Bool = false,
        peerNodeID: String? = nil,
        credentialStore: (any CredentialsStoring)? = nil,
        oneTimeTargetOverride: AirTTYEndpointCredentials? = nil
    ) -> any AirTTYCredentialSource {
        AirTTYMacCredentials.credentialSource(
            for: self,
            target: target,
            registry: registry,
            local: local,
            peerNodeID: peerNodeID,
            credentialStore: credentialStore,
            oneTimeTargetOverride: oneTimeTargetOverride
        )
    }

    /// Resolve aliases with the same planner that will dial them. The provider verifies
    /// the actual endpoint, while a remembered password still belongs to the saved alias.
    public func preparedCredentials(
        target: AirTTYConnectionTarget,
        registry: AirTTYCredentialBindingRegistry?,
        service: any ConnectionService,
        local: Bool = false,
        peerNodeID: String? = nil,
        credentialStore: (any CredentialsStoring)? = nil,
        oneTimeTargetOverride: AirTTYEndpointCredentials? = nil
    ) async throws -> (target: AirTTYConnectionTarget, source: any AirTTYCredentialSource, originalSnapshot: AirTTYAuthSnapshot) {
        guard let alias = target.sshConfigAlias, !alias.isEmpty, !local, peerNodeID == nil,
              let input = AirTTYMacCredentials.overrideCredentials(for: self, target: target, input: oneTimeTargetOverride),
              input.password != nil || input.passphrase != nil else {
            let source = credentialSource(
                target: target, registry: registry, local: local, peerNodeID: peerNodeID,
                credentialStore: credentialStore, oneTimeTargetOverride: oneTimeTargetOverride
            )
            return (target, source, source.snapshot)
        }

        let original = registry?.snapshot(for: target, oneTimeOverride: true) ?? .standalone(for: target)
        guard registry?.isCurrent(original, target: target) ?? true else {
            throw AirTTYConnError.authRequired(.configChanged, message: "SSH configuration changed")
        }
        var request = target
        if input.password != nil { request.authMethod = "password" }
        let plan = try await service.plan(request)
        try Task.checkCancellation()
        let endpoint = plan.target
        guard endpoint.serverID == target.serverID, endpoint.sshConfigAlias == alias,
              !endpoint.local, endpoint.peerNodeID == nil, !endpoint.host.isEmpty,
              (1...65535).contains(endpoint.port), target.port == 0 || endpoint.port == target.port,
              target.username.isEmpty || endpoint.username == target.username,
              registry?.isCurrent(original, target: target) ?? true else {
            throw AirTTYConnError.authRequired(.configChanged, message: "SSH configuration changed")
        }

        var resolved = target
        resolved.host = endpoint.host
        resolved.port = endpoint.port
        resolved.username = endpoint.username
        resolved.jumpChain = endpoint.jumpChain
        resolved.identityFiles = target.identityFiles ?? endpoint.identityFiles
        resolved.identityAgent = target.identityAgent ?? endpoint.identityAgent
        let binding = AirTTYCredentialIdentityBinding(
            target: resolved, accountScope: original.binding.accountScope,
            accountGeneration: original.binding.accountGeneration
        )
        var hopRevisions: [String: String] = [:]
        for hop in endpoint.jumpChain ?? [] {
            guard AirTTYSourceRevisions.isGoResolvedHop(hop.id), let revision = hop.credentialRevision,
                  AirTTYSourceRevisions.isCanonical(revision), hopRevisions[hop.id] == nil else {
                throw AirTTYConnError.authRequired(.configChanged, message: "Invalid SSH proxy configuration")
            }
            hopRevisions[hop.id] = revision
        }
        let snapshot = AirTTYAuthSnapshot(
            binding: binding, configVersion: original.configVersion,
            revisions: .init(target: original.revisions.target, hops: hopRevisions)
        )
        let source = AirTTYMacCredentials.makeSource(
            for: self, target: target, registry: registry, snapshot: snapshot, aliasSnapshot: original,
            local: local, peerNodeID: peerNodeID, credentialStore: credentialStore, extractedOverride: input
        )
        return (resolved, source, original)
    }
}
#endif
