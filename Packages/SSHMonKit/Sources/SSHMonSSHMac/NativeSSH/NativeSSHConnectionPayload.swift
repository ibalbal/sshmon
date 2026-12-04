#if os(macOS)
import Foundation
import SSHMonCore

public struct NativeSSHExternalKeySpec: Codable, Equatable, Sendable {
    public var keyRef: String
    public var publicKey: String
    public var certificate: String?

    public init(keyRef: String, publicKey: String, certificate: String? = nil) {
        self.keyRef = keyRef
        self.publicKey = publicKey
        self.certificate = certificate
    }
}

public struct NativeSSHJumpPayload: Codable, Equatable, Sendable {
    public var id: String?
    public var host: String
    public var port: Int
    public var username: String
    public var authMethod: String
    public var password: String?
    public var privateKeyPath: String?
    public var identityFiles: [String]?
    public var privateKeyPEM: String?
    public var passphrase: String?
    public var certificatePath: String?
    public var certificatePEM: String?
    public var identityAgent: String?
    public var externalKeys: [NativeSSHExternalKeySpec]?

    public init(
        id: String? = nil,
        host: String,
        port: Int = 22,
        username: String,
        authMethod: String = "agent",
        password: String? = nil,
        privateKeyPath: String? = nil,
        identityFiles: [String]? = nil,
        privateKeyPEM: String? = nil,
        passphrase: String? = nil,
        certificatePath: String? = nil,
        certificatePEM: String? = nil,
        identityAgent: String? = nil,
        externalKeys: [NativeSSHExternalKeySpec]? = nil
    ) {
        self.id = id
        self.host = host
        self.port = port
        self.username = username
        self.authMethod = authMethod
        self.password = password
        self.privateKeyPath = privateKeyPath
        self.identityFiles = identityFiles
        self.privateKeyPEM = privateKeyPEM
        self.passphrase = passphrase
        self.certificatePath = certificatePath
        self.certificatePEM = certificatePEM
        self.identityAgent = identityAgent
        self.externalKeys = externalKeys
    }
}

public struct NativeSSHConnectionPayload: Codable, Equatable, Sendable {
    public var serverId: String
    public var host: String
    public var port: Int
    public var username: String
    public var authMethod: String
    public var password: String?
    public var privateKeyPath: String?
    public var identityFiles: [String]?
    public var privateKeyPEM: String?
    public var passphrase: String?
    public var certificatePath: String?
    public var certificatePEM: String?
    public var identityAgent: String?
    public var externalKeys: [NativeSSHExternalKeySpec]?
    public var knownHostsPath: String?
    public var timeoutSeconds: Int
    public var bypassTUN: Bool
    public var peerNodeId: String?
    /// `"HOST_SSH"` dials the peer's own loopback `sshd` via `StreamHostSSH`; `nil` keeps `SUBNET_TCP`.
    public var peerRoute: String?
    public var meshControlSocket: String?
    public var jump: NativeSSHJumpPayload?
    public var jumpChain: [NativeSSHJumpPayload]?
    public var poolLane: String?
    public var preferredLocale: String?
    public var persistentSessionMode: String?
    public var persistentSessionName: String?

    public static let hostSSHPeerRoute = "HOST_SSH"

    public init(
        serverId: String,
        host: String,
        port: Int = 22,
        username: String,
        authMethod: String = "agent",
        password: String? = nil,
        privateKeyPath: String? = nil,
        identityFiles: [String]? = nil,
        privateKeyPEM: String? = nil,
        passphrase: String? = nil,
        certificatePath: String? = nil,
        certificatePEM: String? = nil,
        identityAgent: String? = nil,
        externalKeys: [NativeSSHExternalKeySpec]? = nil,
        knownHostsPath: String? = nil,
        timeoutSeconds: Int = 30,
        bypassTUN: Bool = false,
        peerNodeId: String? = nil,
        peerRoute: String? = nil,
        meshControlSocket: String? = nil,
        jump: NativeSSHJumpPayload? = nil,
        jumpChain: [NativeSSHJumpPayload]? = nil,
        poolLane: String? = nil,
        preferredLocale: String? = nil,
        persistentSessionMode: String? = nil,
        persistentSessionName: String? = nil
    ) {
        self.serverId = serverId
        self.host = host
        self.port = port
        self.username = username
        self.authMethod = authMethod
        self.password = password
        self.privateKeyPath = privateKeyPath
        self.identityFiles = identityFiles
        self.privateKeyPEM = privateKeyPEM
        self.passphrase = passphrase
        self.certificatePath = certificatePath
        self.certificatePEM = certificatePEM
        self.identityAgent = identityAgent
        self.externalKeys = externalKeys
        self.knownHostsPath = knownHostsPath
        self.timeoutSeconds = timeoutSeconds
        self.bypassTUN = bypassTUN
        self.peerNodeId = peerNodeId
        self.peerRoute = peerRoute
        self.meshControlSocket = meshControlSocket
        self.jump = jump ?? jumpChain?.last
        self.jumpChain = jumpChain
        self.poolLane = poolLane
        self.preferredLocale = preferredLocale
        self.persistentSessionMode = persistentSessionMode
        self.persistentSessionName = persistentSessionName
    }

    public static func from(
        configuration: SSHConnectionConfiguration,
        credentialStore: (any CredentialsStoring)? = nil,
        identities: [SSHIdentityProfile]? = nil
    ) -> NativeSSHConnectionPayload {
        let effectiveConfig = applyingIdentityIfNeeded(to: configuration, identities: identities)
        let targetAuth = resolveEndpointAuthMaterial(
            configuration: effectiveConfig,
            allowsSaved: effectiveConfig.useSavedCredentials,
            credentialStore: credentialStore
        )

        let hops = effectiveConfig.effectiveJumpChain
        let jumpAllowsSaved = effectiveConfig.jumpUsesSavedCredentials ?? effectiveConfig.useSavedCredentials
        var builtJumpChain: [NativeSSHJumpPayload] = []
        builtJumpChain.reserveCapacity(hops.count)

        for hop in hops {
            let hopIdentity = resolveIdentity(for: hop.identityID, explicit: nil, identities: identities)
            let hopConfig = hop.configuration(
                useSavedCredentials: jumpAllowsSaved,
                allowsInteraction: effectiveConfig.allowsAuthenticationInteraction,
                timeout: effectiveConfig.connectionTimeoutSeconds,
                identity: hopIdentity
            )
            let hopAuth = resolveEndpointAuthMaterial(
                configuration: hopConfig,
                allowsSaved: jumpAllowsSaved,
                credentialStore: credentialStore
            )
            builtJumpChain.append(NativeSSHJumpPayload(
                id: hop.id.uuidString.lowercased(),
                host: hop.host,
                port: hop.port,
                username: hopConfig.username ?? hop.username,
                authMethod: Self.wireAuthMethod(hopConfig.authentication),
                password: hopAuth.password,
                privateKeyPath: hopAuth.wirePrivateKeyPath,
                identityFiles: hopAuth.expandedIdentityFiles,
                privateKeyPEM: hopAuth.privateKeyPEM,
                passphrase: hopAuth.passphrase,
                certificatePath: hopAuth.certificatePath,
                certificatePEM: hopAuth.certificatePEM,
                identityAgent: hopAuth.identityAgent,
                externalKeys: hopAuth.externalKeys
            ))
        }

        let knownHosts = effectiveConfig.knownHostsPath ?? SSHKnownHostsStore.defaultKnownHostsURL.path
        let persistentMode = effectiveConfig.persistentSessionMode == .none
            ? nil
            : effectiveConfig.persistentSessionMode.rawValue

        return NativeSSHConnectionPayload(
            serverId: effectiveConfig.identifier,
            host: effectiveConfig.host,
            port: effectiveConfig.port ?? 22,
            username: effectiveConfig.username ?? "",
            authMethod: Self.wireAuthMethod(effectiveConfig.authentication),
            password: targetAuth.password,
            privateKeyPath: targetAuth.wirePrivateKeyPath,
            identityFiles: targetAuth.expandedIdentityFiles,
            privateKeyPEM: targetAuth.privateKeyPEM,
            passphrase: targetAuth.passphrase,
            certificatePath: targetAuth.certificatePath,
            certificatePEM: targetAuth.certificatePEM,
            identityAgent: targetAuth.identityAgent,
            externalKeys: targetAuth.externalKeys,
            knownHostsPath: knownHosts,
            timeoutSeconds: effectiveConfig.connectionTimeoutSeconds,
            bypassTUN: effectiveConfig.bypassTUN && effectiveConfig.peerNodeID == nil,
            peerNodeId: effectiveConfig.peerNodeID,
            peerRoute: effectiveConfig.usesPeerHostSSH ? Self.hostSSHPeerRoute : nil,
            meshControlSocket: effectiveConfig.peerNodeID != nil ? effectiveConfig.meshControlSocket : nil,
            jump: builtJumpChain.last,
            jumpChain: builtJumpChain.isEmpty ? nil : builtJumpChain,
            poolLane: effectiveConfig.poolLane,
            preferredLocale: effectiveConfig.preferredLocale,
            persistentSessionMode: persistentMode,
            persistentSessionName: effectiveConfig.persistentSessionName
        )
    }

    private struct ResolvedEndpointAuth {
        var password: String?
        var wirePrivateKeyPath: String?
        var expandedIdentityFiles: [String]?
        var privateKeyPEM: String?
        var passphrase: String?
        var certificatePath: String?
        var certificatePEM: String?
        var identityAgent: String?
        var externalKeys: [NativeSSHExternalKeySpec]?
    }

    private static func resolveEndpointAuthMaterial(
        configuration: SSHConnectionConfiguration,
        allowsSaved: Bool,
        credentialStore: (any CredentialsStoring)?
    ) -> ResolvedEndpointAuth {
        let rawKey = configuration.identityFile?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let lowerKey = rawKey.lowercased()
        let isKeychainKey = lowerKey.hasPrefix("keychain://")
        let isSEKey = lowerKey.hasPrefix("se://")
        let hasBookmark = !(configuration.privateKeyBookmarkBase64?.isEmpty ?? true)
        let expandedKeyPath = (isKeychainKey || isSEKey) ? nil : Self.expandedKeyPath(configuration.identityFile)

        // Resolve User Certificate (inline / bookmark / explicit path)
        let certPEMFromBookmark: String?
        if let override = configuration.certificatePEMOverride, !override.isEmpty {
            certPEMFromBookmark = override
        } else if !(configuration.certificateBookmarkBase64?.isEmpty ?? true) {
            certPEMFromBookmark = CredentialsStore.resolveCertificateAuthorizedKey(for: configuration)
        } else {
            certPEMFromBookmark = nil
        }
        let wireCertPath: String? = (certPEMFromBookmark == nil)
            ? Self.expandedKeyPath(configuration.certificatePath)
            : nil

        // Resolve Secure Enclave hardware key (`se://...`)
        var externalKeys: [NativeSSHExternalKeySpec]?
        if isSEKey {
            if let pubLine = SecureEnclaveKeyManager.shared.resolvePublicKeyLine(
                keyURI: rawKey,
                fallbackPublicKey: configuration.identityProfile?.publicKey,
                credentialStore: credentialStore
            ) {
                let explicitCert = certPEMFromBookmark ?? CredentialsStore.resolveCertificateAuthorizedKey(for: configuration)
                externalKeys = [NativeSSHExternalKeySpec(
                    keyRef: rawKey.lowercased(),
                    publicKey: pubLine,
                    certificate: explicitCert
                )]
            }
        }

        let resolvedPrivateKeyPEM: String?
        if isSEKey {
            resolvedPrivateKeyPEM = nil
        } else if let override = configuration.privateKeyPEMOverride, !override.isEmpty {
            resolvedPrivateKeyPEM = override
        } else if isKeychainKey || hasBookmark || configuration.identityID != nil {
            let candidate = CredentialsStore.resolveIdentityOrKeychainPEM(
                for: configuration,
                credentialStore: credentialStore
            )
            if isKeychainKey || hasBookmark {
                resolvedPrivateKeyPEM = candidate
            } else if let identityID = configuration.identityID,
                      let vaultPEM = try? credentialStore?.readIdentityPrivateKey(for: identityID),
                      !vaultPEM.isEmpty {
                resolvedPrivateKeyPEM = vaultPEM
            } else {
                resolvedPrivateKeyPEM = nil
            }
        } else {
            resolvedPrivateKeyPEM = nil
        }

        let wirePrivateKeyPath: String?
        if isSEKey {
            wirePrivateKeyPath = rawKey.lowercased()
        } else if isKeychainKey || resolvedPrivateKeyPEM != nil {
            wirePrivateKeyPath = nil
        } else {
            wirePrivateKeyPath = expandedKeyPath
        }

        let expandedFiles = configuration.identityFiles
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.lowercased().hasPrefix("keychain://") && !$0.lowercased().hasPrefix("se://") }
            .map { NSString(string: $0).expandingTildeInPath }

        let resolvedPassword: String?
        if let override = configuration.passwordOverride, !override.isEmpty {
            resolvedPassword = override
        } else if allowsSaved, let store = credentialStore {
            resolvedPassword = Self.readSavedPassword(for: configuration, from: store)
        } else {
            resolvedPassword = nil
        }

        let resolvedPassphrase: String?
        if let override = configuration.passphraseOverride, !override.isEmpty {
            resolvedPassphrase = override
        } else if allowsSaved, let store = credentialStore {
            resolvedPassphrase = Self.readSavedPassphrase(
                for: configuration,
                rawKeyPath: configuration.identityFile,
                expandedKeyPath: expandedKeyPath,
                from: store
            )
        } else {
            resolvedPassphrase = nil
        }

        let rawAgent = configuration.identityAgent?.trimmingCharacters(in: .whitespacesAndNewlines)
        let wireAgent = (rawAgent?.isEmpty == false) ? rawAgent : nil

        return ResolvedEndpointAuth(
            password: resolvedPassword,
            wirePrivateKeyPath: wirePrivateKeyPath,
            expandedIdentityFiles: expandedFiles.isEmpty ? nil : expandedFiles,
            privateKeyPEM: resolvedPrivateKeyPEM,
            passphrase: resolvedPassphrase,
            certificatePath: wireCertPath,
            certificatePEM: certPEMFromBookmark,
            identityAgent: wireAgent,
            externalKeys: externalKeys
        )
    }

}
#endif
