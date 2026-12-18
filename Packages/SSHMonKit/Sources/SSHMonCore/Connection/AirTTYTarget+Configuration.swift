import Foundation

/// Non-secret identity metadata supplied by the platform when building `AirTTYConnectionTarget`.
/// Never contains raw passwords, private key PEMs, passphrases, or certificate contents.
public struct AirTTYTargetIdentityMetadata: Sendable, Equatable {
    public let wirePrivateKeyPath: String?
    public let expandedIdentityFiles: [String]?
    public let certificatePath: String?
    public let identityAgent: String?
    public let externalKeys: [AirTTYExternalKeySpec]?
    public let inlineIdentity: AirTTYInlineIdentity?

    public init(
        wirePrivateKeyPath: String? = nil,
        expandedIdentityFiles: [String]? = nil,
        certificatePath: String? = nil,
        identityAgent: String? = nil,
        externalKeys: [AirTTYExternalKeySpec]? = nil,
        inlineIdentity: AirTTYInlineIdentity? = nil
    ) {
        self.wirePrivateKeyPath = wirePrivateKeyPath
        self.expandedIdentityFiles = expandedIdentityFiles
        self.certificatePath = certificatePath
        self.identityAgent = identityAgent
        self.externalKeys = externalKeys
        self.inlineIdentity = inlineIdentity
    }

    public static func wireAuthMethod(_ method: SSHAuthenticationMethod) -> String {
        switch method {
        case .password: return "password"
        case .privateKey: return "privateKey"
        case .automatic: return "agent"
        }
    }
}

public struct AirTTYPersistentSession: Sendable {
    public let mode: TerminalPersistentSessionMode
    public let name: String

    public init(mode: TerminalPersistentSessionMode, name: String) {
        self.mode = mode
        self.name = name
    }
}

/// The SSH authentication endpoint exactly as `connectionTarget` puts it on the wire. The credential binding
/// registry derives a saved record's live identity through the same projection, so a snapshot can never drift
/// from the target it authorizes (ssh_config alias mode, default port, trimmed / identity-profile username).
public struct AirTTYWireEndpoint: Sendable, Equatable {
    public let host: String
    public let port: Int
    public let username: String
    public let sshConfigAlias: String?
    public let peerNodeID: String?
    public let peerService: AirTTYPeerService?
}

extension SSHConnectionConfiguration {
    /// `hasHops`: whether the target carries a jump chain (an aliased ssh_config host is only sent without hops).
    public func wireEndpoint(local: Bool = false, peerNodeID directPeerID: String? = nil, hasHops: Bool) -> AirTTYWireEndpoint {
        let usesSSH = !local && directPeerID == nil
        let peerID = local ? nil : (directPeerID ?? peerNodeID)
        let peerService: AirTTYPeerService? = peerID.map { _ in
            if directPeerID != nil { return .peer }
            return usesPeerHostSSH ? .hostSSH : .subnet
        }
        let alias = usesSSH && usesSSHConfig && peerID == nil && !hasHops ? host : nil
        return AirTTYWireEndpoint(
            host: usesSSH && alias == nil ? host : "",
            port: usesSSH ? port ?? 0 : 22,
            username: usesSSH ? username ?? "" : "",
            sshConfigAlias: alias,
            peerNodeID: peerID,
            peerService: peerService
        )
    }

    public func connectionTarget(
        local: Bool = false,
        peerNodeID directPeerID: String? = nil,
        persistentSession: AirTTYPersistentSession? = nil,
        resolveMetadata: (SSHConnectionConfiguration) -> AirTTYTargetIdentityMetadata
    ) throws -> AirTTYConnectionTarget {
        let usesSSH = !local && directPeerID == nil
        if usesSSH {
            try SSHConfigurationValidator.validateJumpRoute(self)
        }
        let hops = usesSSH ? jumpChain : []
        let endpoint = wireEndpoint(local: local, peerNodeID: directPeerID, hasHops: !hops.isEmpty)
        let observedSeq = usesSSH && (credentialRef != nil || !hops.isEmpty) ? AirTTYPublicationSequence.shared.next() : 0
        let metadata = usesSSH ? resolveMetadata(self) : AirTTYTargetIdentityMetadata()
        let wireJumpChain = hops.map { hop in
            let configuration = hop.configuration(useSavedCredentials: jumpUsesSavedCredentials ?? useSavedCredentials)
            let hopMetadata = resolveMetadata(configuration)
            var endpoint = AirTTYConnectionHop(
                id: hop.id.uuidString.lowercased(),
                host: configuration.host,
                port: hop.port,
                username: configuration.username ?? "",
                authMethod: AirTTYTargetIdentityMetadata.wireAuthMethod(configuration.authentication),
                privateKeyPath: hopMetadata.wirePrivateKeyPath,
                identityFiles: hopMetadata.expandedIdentityFiles,
                certificatePath: hopMetadata.certificatePath,
                identityAgent: hopMetadata.identityAgent,
                externalKeys: hopMetadata.externalKeys,
                inlineIdentity: hopMetadata.inlineIdentity,
                credentialRef: .jump(hop.id)
            )
            endpoint.observedSeq = observedSeq
            return endpoint
        }
        let persistent = persistentSession.flatMap { $0.mode == .off || !usesSSH ? nil : $0 }
        var target = AirTTYConnectionTarget(
            serverID: identifier,
            local: local,
            host: endpoint.host,
            port: endpoint.port,
            username: endpoint.username,
            authMethod: usesSSH ? AirTTYTargetIdentityMetadata.wireAuthMethod(authentication) : "automatic",
            privateKeyPath: metadata.wirePrivateKeyPath,
            identityFiles: metadata.expandedIdentityFiles,
            certificatePath: metadata.certificatePath,
            identityAgent: metadata.identityAgent,
            externalKeys: metadata.externalKeys,
            inlineIdentity: metadata.inlineIdentity,
            timeoutSeconds: usesSSH ? connectionTimeoutSeconds : 15,
            engine: usesSSH ? enginePreference : .auto,
            peerNodeID: endpoint.peerNodeID,
            peerService: endpoint.peerService,
            sshConfigAlias: endpoint.sshConfigAlias,
            jumpChain: wireJumpChain.isEmpty ? nil : wireJumpChain,
            preferredLocale: usesSSH ? preferredLocale : nil,
            persistentSessionMode: persistent?.mode.rawValue,
            persistentSessionName: persistent?.name,
            credentialRef: usesSSH ? credentialRef : nil
        )
        target.observedSeq = observedSeq
        return target
    }
}
