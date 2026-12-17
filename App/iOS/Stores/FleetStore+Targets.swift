import Foundation
import SSHMonCore
import CryptoKit
import SSHMonShared

extension FleetConfigurationStore {
    public typealias ConnectionPurpose = MobilePeerConnectionPurpose
    public typealias ConnectionTarget = (
        title: String,
        subtitle: String,
        connectionTarget: AirTTYConnectionTarget,
        credentialSource: (any AirTTYCredentialSource)?
    )

    /// The unsaved new-session action owns a single source, also retained by its file and forwarding sheets.
    func quickConnection(
        for server: ServerDefinition, password: String, privateKeyPEM: String, passphrase: String
    ) throws -> (target: AirTTYConnectionTarget, credentialSource: any AirTTYCredentialSource) {
        try editorTarget(
            for: server, basis: .unsaved, enteredPassword: password.isEmpty ? nil : password,
            privateKeyPEM: privateKeyPEM, passphrase: passphrase, overridePassword: nil
        )
    }

    typealias Endpoint = (title: String, subtitle: String, connectionTarget: AirTTYConnectionTarget)

    public func resolveConnectionTarget(
        for hostID: UUID,
        daemonStatus: MeshDaemonStatus,
        purpose: ConnectionPurpose = .terminal
    ) -> ConnectionTarget? {
        guard let endpoint = endpoint(for: hostID, daemonStatus: daemonStatus, purpose: purpose, forDisplay: false) else { return nil }
        let target = endpoint.connectionTarget
        let source: (any AirTTYCredentialSource)?
        if target.peerService == .peer { source = nil }
        else if target.credentialRef != nil { source = boundCredentialSource(for: target) }
        else { source = draftCredentialSource(for: target, oneTimeTarget: nil) }
        return (endpoint.title, endpoint.subtitle, target, source)
    }

    /// View recomputation must not issue a new QuickConnect revision.
    func endpoint(for hostID: UUID, daemonStatus: MeshDaemonStatus, purpose: ConnectionPurpose, forDisplay: Bool = true) -> Endpoint? {
        if let server = localServers.first(where: { $0.id == hostID }) {
            return buildTarget(from: server, daemonStatus: daemonStatus, purpose: purpose, forDisplay: forDisplay)
        }
        guard let peer = daemonStatus.peers.first(where: { DeterministicNodeUUID.uuid(forNodeID: $0.node.id) == hostID }) else {
            return nil
        }
        let node = peer.node
        let title = node.displayName
        switch MobilePeerRoutePolicy.resolveLivePeer(
            purpose: purpose,
            allowHostPTY: node.allowHostPTY,
            allowHostMetrics: node.allowHostMetrics,
            canUseHostSSH: node.canUseHostSSH
        ) {
        case .unavailable:
            return nil
        case .meshPeer:
            let target = AirTTYConnectionTarget(serverID: hostID.uuidString, peerNodeID: node.id, peerService: .peer)
            return (title, node.id, target)
        case .meshHostSSH:
            if let saved = savedHostSSHServer(forPeerNodeID: node.id) {
                return buildTarget(from: saved, daemonStatus: daemonStatus, purpose: purpose, forDisplay: forDisplay)
            }
            guard let user = node.sanitizedHostSSHUser else { return nil }
            let target = AirTTYConnectionTarget(
                serverID: hostID.uuidString, host: ServerDefinition.hostSSHPlaceholderHost,
                port: node.effectiveHostSSHPort, username: user, authMethod: "agent", timeoutSeconds: 20,
                peerNodeID: node.id, peerService: .hostSSH
            )
            return (title, Self.hostSSHSubtitle(user: user, peerLabel: title), target)
        }
    }

    public func savedHostSSHServer(forPeerNodeID nodeID: String) -> ServerDefinition? {
        localServers.first { $0.usesPeerHostSSH && $0.peerNodeID == nodeID }
    }

    static func hostSSHSubtitle(user: String, peerLabel: String) -> String {
        "\(user)@\(peerLabel)"
    }

    func requiredJumpChannel(for id: UUID?) throws(MobileBridgeError) -> SSHJumpChannel {
        guard let id else {
            throw .message(String(localized: "请选择一个已配置的跳板通道。"))
        }
        guard let jump = jumpChannels.first(where: { $0.id == id }) else {
            throw .message(String(localized: "所选跳板通道已不存在，请重新选择。"))
        }
        guard jump.parentJumpChannelID == nil else {
            throw .message(String(localized: "iOS 当前只支持单级跳板，请选择没有上级跳板的通道。"))
        }
        return jump
    }

    func configuredJumpChannel(for server: ServerDefinition) throws(MobileBridgeError) -> SSHJumpChannel? {
        guard let jumpID = server.jumpChannelID else { return nil }
        guard server.peerNodeID == nil, !server.isPeerSelfHost else {
            throw .message(String(localized: "iOS 无法同时使用 SSH 跳板和组网通道，请重新选择连接通道。"))
        }
        return try requiredJumpChannel(for: jumpID)
    }

    func connectionConfigurationError(for hostID: UUID) -> String? {
        guard let server = localServers.first(where: { $0.id == hostID }) else { return nil }
        do {
            _ = try connectionTarget(for: server, hasInlinePrivateKey: false, forDisplay: true)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Builds a credential-free `AirTTYConnectionTarget` from non-secret metadata only (zero Keychain secret reads).
    func connectionTarget(
        for server: ServerDefinition,
        hasInlinePrivateKey: Bool? = nil,
        inlinePrivateKeyPEM: String? = nil,
        hostSSHPort: Int? = nil, forDisplay: Bool = false
    ) throws -> AirTTYConnectionTarget {
        let jump = try configuredJumpChannel(for: server)
        let configuration = server.sshConfiguration(jumpChain: jump.map { [$0] } ?? [])
        let vault = credentialVault
        return try validatedTarget(forDisplay: forDisplay, jumpOnly: hasInlinePrivateKey != nil) {
            var target = try configuration.connectionTarget(
                peerNodeID: server.isPeerSelfHost ? server.peerNodeID : nil
            ) { candidate in
                if candidate.identifier == configuration.identifier {
                    return AirTTYTargetIdentityMetadata(
                        inlineIdentity: Self.resolveInlineIdentity(
                            authMethod: server.authentication,
                            explicitHasKey: hasInlinePrivateKey,
                            explicitPEM: inlinePrivateKeyPEM,
                            storedMetadata: { vault.inlineKeyMetadata(for: .server(server.id)) }
                        )
                    )
                }
                let hopInline = jump.flatMap { hop in
                    Self.resolveInlineIdentity(
                        authMethod: hop.authentication == .privateKey ? .privateKey : .password,
                        explicitHasKey: nil,
                        explicitPEM: nil,
                        storedMetadata: { vault.inlineKeyMetadata(for: .jump(hop.id)) }
                    )
                }
                return AirTTYTargetIdentityMetadata(inlineIdentity: hopInline)
            }
            if let hostSSHPort { target.setDynamicHostSSHPort(hostSSHPort) }
            return target
        }
    }

    /// Builds a credential-free `AirTTYConnectionTarget` for a jump channel (zero Keychain secret reads).
    func connectionTarget(
        for jump: SSHJumpChannel,
        hasInlinePrivateKey: Bool? = nil,
        inlinePrivateKeyPEM: String? = nil, forDisplay: Bool = false
    ) throws -> AirTTYConnectionTarget {
        let upstream = try jump.parentJumpChannelID.map { try requiredJumpChannel(for: $0) }
        let configuration = jump.configuration(upstreamChain: upstream.map { [$0] } ?? [])
        let vault = credentialVault
        return try validatedTarget(forDisplay: forDisplay, jumpOnly: hasInlinePrivateKey != nil) {
            let target = try configuration.connectionTarget { candidate in
                if candidate.identifier == configuration.identifier {
                    return AirTTYTargetIdentityMetadata(
                        inlineIdentity: Self.resolveInlineIdentity(
                            authMethod: jump.authentication == .privateKey ? .privateKey : .password,
                            explicitHasKey: hasInlinePrivateKey,
                            explicitPEM: inlinePrivateKeyPEM,
                            storedMetadata: { vault.inlineKeyMetadata(for: .jump(jump.id)) }
                        )
                    )
                }
                let upstreamInline = upstream.flatMap { hop in
                    Self.resolveInlineIdentity(
                        authMethod: hop.authentication == .privateKey ? .privateKey : .password,
                        explicitHasKey: nil,
                        explicitPEM: nil,
                        storedMetadata: { vault.inlineKeyMetadata(for: .jump(hop.id)) }
                    )
                }
                return AirTTYTargetIdentityMetadata(inlineIdentity: upstreamInline)
            }
            return target
        }
    }

    /// Rendering may show a legacy record without opening its PEM. An explicit action needs the public
    /// key before it can declare an identity, so rebuild once from the committed migration metadata.
    private func validatedTarget(
        forDisplay: Bool, jumpOnly: Bool, build: () throws -> AirTTYConnectionTarget
    ) throws -> AirTTYConnectionTarget {
        var target = try build()
        if hasLegacyKeyWithoutMetadata(target) {
            if forDisplay { return target }
            try migrateLegacy(for: credentialBindingRegistry.snapshot(for: target), jumpOnly: jumpOnly)
            target = try build()
        }
        try Self.validateInlineIdentities(on: target)
        return target
    }

    private func hasLegacyKeyWithoutMetadata(_ target: AirTTYConnectionTarget) -> Bool {
        func needsMigration(_ identity: AirTTYInlineIdentity?, _ ref: AirTTYCredentialRef?) -> Bool {
            guard let ref, identity?.kind == .privateKey, identity?.publicKey == nil else { return false }
            return credentialVault.manifest.isLegacy(ref)
        }
        return needsMigration(target.inlineIdentity, target.credentialRef) ||
            (target.jumpChain ?? []).contains { needsMigration($0.inlineIdentity, $0.credentialRef) }
    }

    private static func validateInlineIdentities(on target: AirTTYConnectionTarget) throws {
        if target.inlineIdentity?.kind == .privateKey, target.inlineIdentity?.publicKey == nil {
            throw MobileBridgeError.message(
                String(localized: "无法从私钥解析公钥元数据，请重新导入 OpenSSH 格式私钥。")
            )
        }
        for hop in target.jumpChain ?? [] {
            if hop.inlineIdentity?.kind == .privateKey, hop.inlineIdentity?.publicKey == nil {
                throw MobileBridgeError.message(
                    String(localized: "跳板私钥缺少可解析的公钥元数据，请重新导入 OpenSSH 格式私钥。")
                )
            }
        }
    }

    private static func resolveInlineIdentity(
        authMethod: AuthenticationMethod,
        explicitHasKey: Bool?,
        explicitPEM: String?,
        storedMetadata: () -> (hasPrivateKey: Bool, publicKey: String?, keyType: String?)
    ) -> AirTTYInlineIdentity? {
        if let explicitPEM, !explicitPEM.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let pubLine = AirTTYOpenSSHPublicKey.extractPublicKeyLine(fromPEM: explicitPEM)
            let keyType = pubLine.flatMap { try? AirTTYOpenSSHPublicKey.parsePublicKey($0).algorithm }
            return AirTTYInlineIdentity(
                kind: .privateKey,
                keyType: keyType,
                publicKey: pubLine,
                hasCertificate: false
            )
        }
        if let explicitHasKey {
            guard explicitHasKey else { return nil }
            let meta = storedMetadata()
            return AirTTYInlineIdentity(
                kind: .privateKey,
                keyType: meta.keyType,
                publicKey: meta.publicKey,
                hasCertificate: false
            )
        }
        guard authMethod == .privateKey else { return nil }
        let meta = storedMetadata()
        guard meta.hasPrivateKey else { return nil }
        return AirTTYInlineIdentity(
            kind: .privateKey,
            keyType: meta.keyType,
            publicKey: meta.publicKey,
            hasCertificate: false
        )
    }

    /// Keychain-backed source bound to `target`'s immutable registry snapshot. The reader reads ONLY the
    /// snapshot's credential revisions (target and each hop); a retired snapshot latches closed and reads nothing.
    public func boundCredentialSource(for target: AirTTYConnectionTarget) -> any AirTTYCredentialSource {
        makeBoundSource(for: target, jumpOnly: false)
    }

    /// Jump-only source for unsaved quick-connect / editor drafts that ride a saved jump channel.
    public func boundJumpOnlyCredentialSource(for target: AirTTYConnectionTarget) -> any AirTTYCredentialSource {
        makeBoundSource(for: target, jumpOnly: true)
    }

    /// Unsaved editor draft or quick connect: a standalone snapshot whose one-time target input is consumed once;
    /// saved hops keep their own registry-bound source.
    public func draftCredentialSource(
        for target: AirTTYConnectionTarget, oneTimeTarget: AirTTYEndpointCredentials?
    ) -> any AirTTYCredentialSource {
        let hasSavedHops = target.jumpChain?.contains { $0.credentialRef != nil } == true
        return AirTTYQuickConnectCredentialSource(
            target: target, oneTimeTarget: oneTimeTarget,
            jumpSource: hasSavedHops ? boundJumpOnlyCredentialSource(for: target) : nil, registry: credentialBindingRegistry
        )
    }

    private func makeBoundSource(for target: AirTTYConnectionTarget, jumpOnly: Bool) -> any AirTTYCredentialSource {
        let readContext = publishedReadContext
        return FleetCredentialVault.boundSource(
            for: target, registry: credentialBindingRegistry, context: { readContext.value }, jumpOnly: jumpOnly,
            prepare: { [weak self] snapshot, context in
                guard context.source == .foreground else { return }
                try await self?.preparePull(snapshot: snapshot, target: target, jumpOnly: jumpOnly)
            }
        )
    }

    private func preparePull(snapshot: AirTTYAuthSnapshot, target: AirTTYConnectionTarget, jumpOnly: Bool) throws {
        guard credentialBindingRegistry.isCurrent(snapshot, target: target) else { return }
        try migrateLegacy(for: snapshot, jumpOnly: jumpOnly)
    }

    private func buildTarget(
        from server: ServerDefinition,
        daemonStatus: MeshDaemonStatus,
        purpose: ConnectionPurpose, forDisplay: Bool
    ) -> Endpoint? {
        if let peerID = server.peerNodeID, server.isPeerSelfHost || server.usesPeerHostSSH {
            // A malformed jump must not silently disappear when live metadata also offers a peer route.
            guard server.jumpChannelID == nil else { return nil }
            let livePeer = daemonStatus.peers.first { $0.node.id == peerID }
            let decision = MobilePeerRoutePolicy.resolveSavedHostSSHPeer(
                purpose: purpose,
                liveAllowHostPTY: livePeer?.node.allowHostPTY,
                liveAllowHostMetrics: livePeer?.node.allowHostMetrics
            )
            if server.usesPeerHostSSH && decision == .unavailable { return nil }
            if server.isPeerSelfHost || (decision == .meshPeer && server.enginePreference == .auto) {
                let target = AirTTYConnectionTarget(
                    serverID: server.id.uuidString, timeoutSeconds: server.connectionTimeoutSeconds,
                    peerNodeID: peerID, peerService: .peer
                )
                return (server.displayName, peerID, target)
            }
            do {
                let port = livePeer?.node.effectiveHostSSHPort ?? MeshHostSSHPort.effective(server.port)
                let target = try connectionTarget(for: server, hostSSHPort: port, forDisplay: forDisplay)
                let label = livePeer?.node.displayName ?? server.displayName
                return (server.displayName, Self.hostSSHSubtitle(user: target.username, peerLabel: label), target)
            } catch {
                return nil
            }
        }

        do {
            let target = try connectionTarget(for: server, forDisplay: forDisplay)
            return (server.displayName, "\(target.username)@\(server.host):\(server.port)", target)
        } catch {
            return nil
        }
    }
}

/// Deterministic UUIDv5 (SHA-1 OID namespace) matching server-alerts for non-UUID node IDs.
enum DeterministicNodeUUID {
    private static let oidNamespaceBytes: [UInt8] = [
        0x6b, 0xa7, 0xb8, 0x12, 0x9d, 0xad, 0x11, 0xd1,
        0x80, 0xb4, 0x00, 0xc0, 0x4f, 0xd4, 0x30, 0xc8,
    ]

    static func uuid(forNodeID nodeID: String) -> UUID {
        if let direct = UUID(uuidString: nodeID) {
            return direct
        }
        var input = oidNamespaceBytes
        input.append(contentsOf: ("sshmon-node:" + nodeID).utf8)
        let digest = Array(Insecure.SHA1.hash(data: Data(input)))
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
}
