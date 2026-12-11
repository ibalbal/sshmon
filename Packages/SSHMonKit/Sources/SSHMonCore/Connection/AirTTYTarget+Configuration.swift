import Foundation

/// Resolved credentials supplied by the platform that owns the credential store.
public struct AirTTYConnectionCredentials: Sendable {
    public let password: String?
    public let wirePrivateKeyPath: String?
    public let expandedIdentityFiles: [String]?
    public let privateKeyPEM: String?
    public let passphrase: String?
    public let certificatePath: String?
    public let certificatePEM: String?
    public let identityAgent: String?
    public let externalKeys: [AirTTYExternalKeySpec]?

    public init(
        password: String? = nil,
        wirePrivateKeyPath: String? = nil,
        expandedIdentityFiles: [String]? = nil,
        privateKeyPEM: String? = nil,
        passphrase: String? = nil,
        certificatePath: String? = nil,
        certificatePEM: String? = nil,
        identityAgent: String? = nil,
        externalKeys: [AirTTYExternalKeySpec]? = nil
    ) {
        self.password = password
        self.wirePrivateKeyPath = wirePrivateKeyPath
        self.expandedIdentityFiles = expandedIdentityFiles
        self.privateKeyPEM = privateKeyPEM
        self.passphrase = passphrase
        self.certificatePath = certificatePath
        self.certificatePEM = certificatePEM
        self.identityAgent = identityAgent
        self.externalKeys = externalKeys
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

extension SSHConnectionConfiguration {
    public func connectionTarget(
        local: Bool = false,
        peerNodeID directPeerID: String? = nil,
        persistentSession: AirTTYPersistentSession? = nil,
        resolveCredentials: (SSHConnectionConfiguration) -> AirTTYConnectionCredentials
    ) throws -> AirTTYTarget {
        let usesSSH = !local && directPeerID == nil
        if usesSSH {
            try SSHConfigurationValidator.validateJumpRoute(self)
        }
        let hops = usesSSH ? jumpChain : []
        let peerID = local ? nil : (directPeerID ?? peerNodeID)
        let peerService: AirTTYPeerService? = peerID.map { _ in
            if directPeerID != nil { return .peer }
            return usesPeerHostSSH ? .hostSSH : .subnet
        }
        let alias = usesSSH && usesSSHConfig && peerID == nil && hops.isEmpty ? host : nil
        let credentials = usesSSH ? resolveCredentials(self) : AirTTYConnectionCredentials()
        let wireJumpChain = hops.map { hop in
            let configuration = hop.configuration(useSavedCredentials: jumpUsesSavedCredentials ?? useSavedCredentials)
            let credentials = resolveCredentials(configuration)
            return AirTTYJumpConfig(
                id: hop.id.uuidString.lowercased(),
                host: configuration.host,
                port: hop.port,
                username: configuration.username ?? "",
                authMethod: AirTTYConnectionCredentials.wireAuthMethod(configuration.authentication),
                password: credentials.password,
                privateKeyPath: credentials.wirePrivateKeyPath,
                identityFiles: credentials.expandedIdentityFiles,
                privateKeyPEM: credentials.privateKeyPEM,
                passphrase: credentials.passphrase,
                certificatePath: credentials.certificatePath,
                certificatePEM: credentials.certificatePEM,
                identityAgent: credentials.identityAgent,
                externalKeys: credentials.externalKeys,
                credentialRef: .jump(hop.id)
            )
        }
        let persistent = persistentSession.flatMap { $0.mode == .off || !usesSSH ? nil : $0 }
        return AirTTYTarget(
            serverID: identifier,
            local: local,
            host: usesSSH && alias == nil ? host : "",
            port: usesSSH ? port ?? 0 : 22,
            username: usesSSH ? username ?? "" : "",
            authMethod: usesSSH ? AirTTYConnectionCredentials.wireAuthMethod(authentication) : "automatic",
            password: credentials.password,
            privateKeyPath: credentials.wirePrivateKeyPath,
            identityFiles: credentials.expandedIdentityFiles,
            privateKeyPEM: credentials.privateKeyPEM,
            passphrase: credentials.passphrase,
            certificatePath: credentials.certificatePath,
            certificatePEM: credentials.certificatePEM,
            identityAgent: credentials.identityAgent,
            externalKeys: credentials.externalKeys,
            timeoutSeconds: usesSSH ? connectionTimeoutSeconds : 15,
            engine: usesSSH ? enginePreference : .auto,
            peerNodeID: peerID,
            peerService: peerService,
            sshConfigAlias: alias,
            jumpChain: wireJumpChain.isEmpty ? nil : wireJumpChain,
            preferredLocale: usesSSH ? preferredLocale : nil,
            persistentSessionMode: persistent?.mode.rawValue,
            persistentSessionName: persistent?.name,
            credentialRef: usesSSH ? credentialRef : nil
        )
    }
}
