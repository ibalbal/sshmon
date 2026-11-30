#if os(macOS)
import Foundation
import SSHMonCore

public struct NativeSSHJumpPayload: Codable, Equatable, Sendable {
    public var host: String
    public var port: Int
    public var username: String
    public var authMethod: String
    public var password: String?
    public var privateKeyPath: String?
    public var privateKeyPEM: String?
    public var passphrase: String?

    public init(
        host: String,
        port: Int = 22,
        username: String,
        authMethod: String = "agent",
        password: String? = nil,
        privateKeyPath: String? = nil,
        privateKeyPEM: String? = nil,
        passphrase: String? = nil
    ) {
        self.host = host
        self.port = port
        self.username = username
        self.authMethod = authMethod
        self.password = password
        self.privateKeyPath = privateKeyPath
        self.privateKeyPEM = privateKeyPEM
        self.passphrase = passphrase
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
    public var privateKeyPEM: String?
    public var passphrase: String?
    public var knownHostsPath: String?
    public var timeoutSeconds: Int
    public var bypassTUN: Bool
    public var peerNodeId: String?
    /// `"HOST_SSH"` dials the peer's own loopback `sshd` via `StreamHostSSH`; `nil` keeps `SUBNET_TCP`.
    public var peerRoute: String?
    public var jump: NativeSSHJumpPayload?

    public static let hostSSHPeerRoute = "HOST_SSH"

    public init(
        serverId: String,
        host: String,
        port: Int = 22,
        username: String,
        authMethod: String = "agent",
        password: String? = nil,
        privateKeyPath: String? = nil,
        privateKeyPEM: String? = nil,
        passphrase: String? = nil,
        knownHostsPath: String? = nil,
        timeoutSeconds: Int = 30,
        bypassTUN: Bool = false,
        peerNodeId: String? = nil,
        peerRoute: String? = nil,
        jump: NativeSSHJumpPayload? = nil
    ) {
        self.serverId = serverId
        self.host = host
        self.port = port
        self.username = username
        self.authMethod = authMethod
        self.password = password
        self.privateKeyPath = privateKeyPath
        self.privateKeyPEM = privateKeyPEM
        self.passphrase = passphrase
        self.knownHostsPath = knownHostsPath
        self.timeoutSeconds = timeoutSeconds
        self.bypassTUN = bypassTUN
        self.peerNodeId = peerNodeId
        self.peerRoute = peerRoute
        self.jump = jump
    }

    public static func from(
        configuration: SSHConnectionConfiguration,
        credentialStore: (any CredentialsStoring)? = nil,
        identities: [SSHIdentityProfile]? = nil
    ) -> NativeSSHConnectionPayload {
        let effectiveConfig = applyingIdentityIfNeeded(to: configuration, identities: identities)
        let isKeychainKey = effectiveConfig.identityFile?.lowercased().hasPrefix("keychain://") == true
        let hasBookmark = !(effectiveConfig.privateKeyBookmarkBase64?.isEmpty ?? true)
        let expandedKeyPath = isKeychainKey ? nil : Self.expandedKeyPath(effectiveConfig.identityFile)

        let resolvedPrivateKeyPEM: String?
        if let override = effectiveConfig.privateKeyPEMOverride, !override.isEmpty {
            resolvedPrivateKeyPEM = override
        } else if isKeychainKey || hasBookmark || effectiveConfig.identityID != nil {
            let candidate = CredentialsStore.resolveIdentityOrKeychainPEM(
                for: effectiveConfig,
                credentialStore: credentialStore
            )
            // Only inline PEM over the wire when key comes from Keychain or Bookmark; plain local paths stay as paths unless resolved from identity vault.
            if isKeychainKey || hasBookmark {
                resolvedPrivateKeyPEM = candidate
            } else if let identityID = effectiveConfig.identityID,
                      let vaultPEM = try? credentialStore?.readIdentityPrivateKey(for: identityID),
                      !vaultPEM.isEmpty {
                resolvedPrivateKeyPEM = vaultPEM
            } else {
                resolvedPrivateKeyPEM = nil
            }
        } else {
            resolvedPrivateKeyPEM = nil
        }
        let wirePrivateKeyPath = (isKeychainKey || resolvedPrivateKeyPEM != nil)
            ? nil
            : expandedKeyPath

        let resolvedPassword: String?
        if let override = effectiveConfig.passwordOverride, !override.isEmpty {
            resolvedPassword = override
        } else if effectiveConfig.useSavedCredentials, let store = credentialStore {
            resolvedPassword = Self.readSavedPassword(for: effectiveConfig, from: store)
        } else {
            resolvedPassword = nil
        }

        let resolvedPassphrase: String?
        if let override = effectiveConfig.passphraseOverride, !override.isEmpty {
            resolvedPassphrase = override
        } else if effectiveConfig.useSavedCredentials, let store = credentialStore {
            resolvedPassphrase = Self.readSavedPassphrase(
                for: effectiveConfig,
                rawKeyPath: effectiveConfig.identityFile,
                expandedKeyPath: expandedKeyPath,
                from: store
            )
        } else {
            resolvedPassphrase = nil
        }

        let jumpPayload: NativeSSHJumpPayload?
        if let jump = effectiveConfig.jumpHost {
            let jumpAllowsSaved = effectiveConfig.jumpUsesSavedCredentials ?? effectiveConfig.useSavedCredentials
            let jumpIdentity = resolveIdentity(for: jump.identityID, explicit: nil, identities: identities)
            let jumpConfig = jump.configuration(
                useSavedCredentials: jumpAllowsSaved,
                allowsInteraction: effectiveConfig.allowsAuthenticationInteraction,
                timeout: effectiveConfig.connectionTimeoutSeconds,
                identity: jumpIdentity
            )
            let jumpIsKeychain = jumpConfig.identityFile?.lowercased().hasPrefix("keychain://") == true
            let jumpHasBookmark = !(jumpConfig.privateKeyBookmarkBase64?.isEmpty ?? true)
            let jumpExpandedKey = jumpIsKeychain ? nil : Self.expandedKeyPath(jumpConfig.identityFile)
            let jumpKeyPEM: String?
            if jumpIsKeychain || jumpHasBookmark {
                jumpKeyPEM = CredentialsStore.resolveIdentityOrKeychainPEM(
                    for: jumpConfig,
                    credentialStore: credentialStore
                )
            } else if let jIdentityID = jumpConfig.identityID,
                      let vaultPEM = try? credentialStore?.readIdentityPrivateKey(for: jIdentityID),
                      !vaultPEM.isEmpty {
                jumpKeyPEM = vaultPEM
            } else {
                jumpKeyPEM = nil
            }
            let jumpPassword = jumpAllowsSaved
                ? credentialStore.flatMap { Self.readSavedPassword(for: jumpConfig, from: $0) }
                : nil
            let jumpPassphrase = jumpAllowsSaved
                ? credentialStore.flatMap {
                    Self.readSavedPassphrase(
                        for: jumpConfig,
                        rawKeyPath: jumpConfig.identityFile,
                        expandedKeyPath: jumpExpandedKey,
                        from: $0
                    )
                }
                : nil
            jumpPayload = NativeSSHJumpPayload(
                host: jump.host,
                port: jump.port,
                username: jumpConfig.username ?? jump.username,
                authMethod: Self.wireAuthMethod(jumpConfig.authentication),
                password: jumpPassword,
                privateKeyPath: (jumpIsKeychain || jumpKeyPEM != nil) ? nil : jumpExpandedKey,
                privateKeyPEM: jumpKeyPEM,
                passphrase: jumpPassphrase
            )
        } else {
            jumpPayload = nil
        }

        let knownHosts = effectiveConfig.knownHostsPath ?? SSHKnownHostsStore.defaultKnownHostsURL.path
        return NativeSSHConnectionPayload(
            serverId: effectiveConfig.identifier,
            host: effectiveConfig.host,
            port: effectiveConfig.port ?? 22,
            username: effectiveConfig.username ?? "",
            authMethod: Self.wireAuthMethod(effectiveConfig.authentication),
            password: resolvedPassword,
            privateKeyPath: wirePrivateKeyPath,
            privateKeyPEM: resolvedPrivateKeyPEM,
            passphrase: resolvedPassphrase,
            knownHostsPath: knownHosts,
            timeoutSeconds: effectiveConfig.connectionTimeoutSeconds,
            bypassTUN: effectiveConfig.bypassTUN && effectiveConfig.peerNodeID == nil,
            peerNodeId: effectiveConfig.peerNodeID,
            peerRoute: effectiveConfig.usesPeerHostSSH ? Self.hostSSHPeerRoute : nil,
            jump: jumpPayload
        )
    }

    private static func resolveIdentity(
        for identityID: UUID?,
        explicit: SSHIdentityProfile?,
        identities: [SSHIdentityProfile]?
    ) -> SSHIdentityProfile? {
        guard let identityID else { return nil }
        if let found = identities?.first(where: { $0.id == identityID }) {
            return found
        }
        if let explicit, explicit.id == identityID {
            return explicit
        }
        return SSHIdentityRegistry.shared.profile(for: identityID)
    }

    private static func applyingIdentityIfNeeded(
        to configuration: SSHConnectionConfiguration,
        identities: [SSHIdentityProfile]?
    ) -> SSHConnectionConfiguration {
        guard let identity = resolveIdentity(
            for: configuration.identityID,
            explicit: configuration.identityProfile,
            identities: identities
        ) else {
            return configuration
        }
        var updated = configuration
        updated.identityProfile = identity
        updated.authentication = identity.sshAuthenticationMethod
        let hostUser = configuration.username?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if hostUser.isEmpty {
            let idUser = identity.username.trimmingCharacters(in: .whitespacesAndNewlines)
            updated.username = idUser.isEmpty ? nil : idUser
        } else {
            updated.username = hostUser
        }
        let keyPath = identity.privateKeyPath.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.identityFile = keyPath.isEmpty ? nil : keyPath
        updated.privateKeyBookmarkBase64 = identity.privateKeyBookmarkBase64
        return updated
    }

    static func wireAuthMethod(_ method: SSHAuthenticationMethod) -> String {
        switch method {
        case .password: return "password"
        case .privateKey: return "privateKey"
        case .automatic: return "agent"
        }
    }

    static func expandedKeyPath(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        return NSString(string: raw).expandingTildeInPath
    }

    static func canonicalPasswordPrompt(for configuration: SSHConnectionConfiguration) -> String {
        let user = configuration.username?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !user.isEmpty && !configuration.host.isEmpty {
            return "\(user)@\(configuration.host)'s password: "
        }
        return "native:password"
    }

    static func canonicalPassphrasePrompt(for configuration: SSHConnectionConfiguration, keyPath: String? = nil) -> String {
        if let expanded = expandedKeyPath(keyPath ?? configuration.identityFile) {
            return "Enter passphrase for key '\(expanded)': "
        }
        return "native:passphrase"
    }

    private static func readSavedPassword(
        for configuration: SSHConnectionConfiguration,
        from store: any CredentialsStoring
    ) -> String? {
        if let identityID = configuration.identityID,
           let shared = try? store.readIdentityPassword(for: identityID),
           !shared.isEmpty {
            return shared
        }
        var prompts = [canonicalPasswordPrompt(for: configuration)]
        if let user = configuration.username, !user.isEmpty, !configuration.host.isEmpty {
            prompts.append("(\(user)@\(configuration.host)) Password: ")
        }
        prompts.append("native:password")
        for prompt in prompts {
            let ref = SSHCredentialReference.make(configuration, prompt: prompt)
            if let value = try? store.read(reference: ref), !value.isEmpty {
                return value
            }
        }
        return nil
    }

    private static func readSavedPassphrase(
        for configuration: SSHConnectionConfiguration,
        rawKeyPath: String?,
        expandedKeyPath: String?,
        from store: any CredentialsStoring
    ) -> String? {
        if let identityID = configuration.identityID,
           let shared = try? store.readIdentityPassphrase(for: identityID),
           !shared.isEmpty {
            return shared
        }
        var prompts: [String] = []
        if let expandedKeyPath {
            prompts.append("Enter passphrase for key '\(expandedKeyPath)': ")
        }
        if let rawKeyPath, !rawKeyPath.isEmpty, rawKeyPath != expandedKeyPath {
            prompts.append("Enter passphrase for key '\(rawKeyPath)': ")
        }
        prompts.append("native:passphrase")
        for prompt in prompts {
            let ref = SSHCredentialReference.make(configuration, prompt: prompt)
            if let value = try? store.read(reference: ref), !value.isEmpty {
                return value
            }
        }
        return nil
    }
}
#endif
