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
    public var jump: NativeSSHJumpPayload?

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
        self.jump = jump
    }

    public static func from(
        configuration: SSHConnectionConfiguration,
        credentialStore: (any CredentialsStoring)? = nil
    ) -> NativeSSHConnectionPayload {
        let isKeychainKey = configuration.identityFile?.hasPrefix("keychain://") == true
        let hasBookmark = !(configuration.privateKeyBookmarkBase64?.isEmpty ?? true)
        let expandedKeyPath = isKeychainKey ? nil : Self.expandedKeyPath(configuration.identityFile)

        let resolvedPrivateKeyPEM: String?
        if let override = configuration.privateKeyPEMOverride, !override.isEmpty {
            resolvedPrivateKeyPEM = override
        } else if isKeychainKey || hasBookmark {
            resolvedPrivateKeyPEM = CredentialsStore.resolvePrivateKeyPEM(
                for: configuration,
                credentialStore: credentialStore
            )
        } else {
            resolvedPrivateKeyPEM = nil
        }
        let wirePrivateKeyPath = (isKeychainKey || (hasBookmark && resolvedPrivateKeyPEM != nil))
            ? nil
            : expandedKeyPath

        let resolvedPassword: String?
        if let override = configuration.passwordOverride, !override.isEmpty {
            resolvedPassword = override
        } else if configuration.useSavedCredentials, let store = credentialStore {
            resolvedPassword = Self.readSavedPassword(for: configuration, from: store)
        } else {
            resolvedPassword = nil
        }

        let resolvedPassphrase: String?
        if let override = configuration.passphraseOverride, !override.isEmpty {
            resolvedPassphrase = override
        } else if configuration.useSavedCredentials, let store = credentialStore {
            resolvedPassphrase = Self.readSavedPassphrase(
                for: configuration,
                rawKeyPath: configuration.identityFile,
                expandedKeyPath: expandedKeyPath,
                from: store
            )
        } else {
            resolvedPassphrase = nil
        }

        let jumpPayload: NativeSSHJumpPayload?
        if let jump = configuration.jumpHost {
            let jumpAllowsSaved = configuration.jumpUsesSavedCredentials ?? configuration.useSavedCredentials
            let jumpConfig = jump.configuration(
                useSavedCredentials: jumpAllowsSaved,
                allowsInteraction: configuration.allowsAuthenticationInteraction,
                timeout: configuration.connectionTimeoutSeconds
            )
            let jumpIsKeychain = jumpConfig.identityFile?.hasPrefix("keychain://") == true
            let jumpExpandedKey = jumpIsKeychain ? nil : Self.expandedKeyPath(jumpConfig.identityFile)
            let jumpKeyPEM = jumpIsKeychain
                ? CredentialsStore.resolvePrivateKeyPEM(for: jumpConfig, credentialStore: credentialStore)
                : nil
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
                username: jump.username,
                authMethod: Self.wireAuthMethod(jump.authentication),
                password: jumpPassword,
                privateKeyPath: jumpIsKeychain ? nil : jumpExpandedKey,
                privateKeyPEM: jumpKeyPEM,
                passphrase: jumpPassphrase
            )
        } else {
            jumpPayload = nil
        }

        let knownHosts = configuration.knownHostsPath ?? SSHKnownHostsStore.defaultKnownHostsURL.path
        return NativeSSHConnectionPayload(
            serverId: configuration.identifier,
            host: configuration.host,
            port: configuration.port ?? 22,
            username: configuration.username ?? "",
            authMethod: Self.wireAuthMethod(configuration.authentication),
            password: resolvedPassword,
            privateKeyPath: wirePrivateKeyPath,
            privateKeyPEM: resolvedPrivateKeyPEM,
            passphrase: resolvedPassphrase,
            knownHostsPath: knownHosts,
            timeoutSeconds: configuration.connectionTimeoutSeconds,
            bypassTUN: configuration.bypassTUN && configuration.peerNodeID == nil,
            peerNodeId: configuration.peerNodeID,
            jump: jumpPayload
        )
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
