import CryptoKit
import Foundation

public enum SSHAuthenticationMethod: String, Codable, CaseIterable, Sendable {
    case automatic, password, privateKey
}

/// Contains connection metadata only. Never encode credentials in this value.
public struct SSHConnectionConfiguration: Codable, Equatable, Sendable {
    public var identifier: String
    public var host: String
    public var username: String?
    public var port: Int?
    public var authentication: SSHAuthenticationMethod
    public var identityFile: String?
    public var useSavedCredentials: Bool
    public var usesSSHConfig: Bool
    /// Runtime policy only, deliberately excluded from credential identity.
    public var allowsAuthenticationInteraction: Bool
    public var connectionTimeoutSeconds: Int
    public var jumpChannelID: UUID?
    public var jumpHost: SSHJumpChannel?
    public var peerNodeID: String?
    /// Mesh stream used to reach `peerNodeID` (`SUBNET_TCP` connector vs peer's own `HOST_SSH`).
    public var peerRouteMode: MeshPeerRouteMode = .subnet
    public var meshControlSocket: String?
    public var netdURL: URL?
    /// Runtime-only outer transport flag: bypasses local TUN proxy via physical NIC without touching remote shell.
    public var bypassTUN: Bool
    public var engineMode: SSHEngineMode
    public var portForwards: [SSHPortForwardRule]
    public var privateKeyBookmarkBase64: String?
    public var identityID: UUID?
    /// Runtime-resolved identity profile metadata when bound to `identityID`.
    public var identityProfile: SSHIdentityProfile?
    /// Runtime-only in-memory overrides; deliberately excluded from Codable encoding.
    public var passwordOverride: String?
    public var privateKeyPEMOverride: String?
    public var passphraseOverride: String?
    // Runtime-only, constructed from an authenticated, app-owned jump master.
    public var jumpUsesSavedCredentials: Bool?
    public var knownHostsPath: String?
    package var jumpProxyCommand: String?

    /// SSH to the peer Mac's own Remote Login through the `HOST_SSH` Mesh tunnel.
    public var usesPeerHostSSH: Bool {
        peerRouteMode == .hostSSH && !(peerNodeID?.isEmpty ?? true)
    }

    /// Canonical OpenSSH `known_hosts` hostname used by Go `sshcore` for `HOST_SSH` peers (`mesh-host-ssh-<nodeId>`).
    public var hostSSHKnownHostToken: String? {
        guard usesPeerHostSSH,
              let peerID = peerNodeID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !peerID.isEmpty else {
            return nil
        }
        return "mesh-host-ssh-\(peerID)"
    }

    /// Canonical `HostKeyTrustStore` scope key used by Go `sshcore` for `HOST_SSH` peers (`mesh-host-ssh:<nodeId>`).
    public var hostSSHTrustScopeKey: String? {
        guard usesPeerHostSSH,
              let peerID = peerNodeID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !peerID.isEmpty else {
            return nil
        }
        return "mesh-host-ssh:\(peerID)"
    }

    public init(identifier: String = UUID().uuidString, host: String, username: String? = nil,
                port: Int? = nil, authentication: SSHAuthenticationMethod = .automatic,
                identityFile: String? = nil, usesSSHConfig: Bool = true, useSavedCredentials: Bool = true,
                allowsAuthenticationInteraction: Bool = true, connectionTimeoutSeconds: Int = 30,
                peerNodeID: String? = nil, meshControlSocket: String? = nil, netdURL: URL? = nil,
                bypassTUN: Bool = false,
                engineMode: SSHEngineMode = .native,
                portForwards: [SSHPortForwardRule] = [],
                passwordOverride: String? = nil,
                privateKeyPEMOverride: String? = nil,
                passphraseOverride: String? = nil,
                privateKeyBookmarkBase64: String? = nil,
                identityID: UUID? = nil,
                identityProfile: SSHIdentityProfile? = nil) {
        self.identifier = identifier; self.host = host; self.username = username
        self.port = port; self.authentication = authentication; self.identityFile = identityFile
        self.useSavedCredentials = useSavedCredentials
        self.usesSSHConfig = usesSSHConfig
        self.allowsAuthenticationInteraction = allowsAuthenticationInteraction
        self.connectionTimeoutSeconds = connectionTimeoutSeconds
        self.jumpChannelID = nil; self.jumpHost = nil; self.jumpProxyCommand = nil
        self.peerNodeID = peerNodeID; self.meshControlSocket = meshControlSocket; self.netdURL = netdURL
        self.bypassTUN = bypassTUN
        self.engineMode = engineMode
        self.portForwards = portForwards
        self.privateKeyBookmarkBase64 = privateKeyBookmarkBase64
        self.identityID = identityID
        self.identityProfile = identityProfile
        self.passwordOverride = passwordOverride
        self.privateKeyPEMOverride = privateKeyPEMOverride
        self.passphraseOverride = passphraseOverride
        self.jumpUsesSavedCredentials = nil; self.knownHostsPath = nil
    }

    enum CodingKeys: CodingKey { case identifier, host, username, port, authentication, identityFile, useSavedCredentials, usesSSHConfig, allowsAuthenticationInteraction, connectionTimeoutSeconds, jumpChannelID, jumpHost, peerNodeID, engineMode, portForwards, privateKeyBookmarkBase64, identityID, peerRouteMode }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        identifier = try c.decodeIfPresent(String.self, forKey: .identifier) ?? UUID().uuidString
        host = try c.decode(String.self, forKey: .host)
        username = try c.decodeIfPresent(String.self, forKey: .username)
        port = try c.decodeIfPresent(Int.self, forKey: .port)
        authentication = try c.decodeIfPresent(SSHAuthenticationMethod.self, forKey: .authentication) ?? .automatic
        identityFile = try c.decodeIfPresent(String.self, forKey: .identityFile)
        useSavedCredentials = try c.decodeIfPresent(Bool.self, forKey: .useSavedCredentials) ?? true
        usesSSHConfig = try c.decodeIfPresent(Bool.self, forKey: .usesSSHConfig) ?? true
        allowsAuthenticationInteraction = try c.decodeIfPresent(Bool.self, forKey: .allowsAuthenticationInteraction) ?? true
        let timeout = try c.decodeIfPresent(Int.self, forKey: .connectionTimeoutSeconds) ?? 30
        connectionTimeoutSeconds = (5...300).contains(timeout) ? timeout : 30
        jumpChannelID = try c.decodeIfPresent(UUID.self, forKey: .jumpChannelID)
        jumpHost = try c.decodeIfPresent(SSHJumpChannel.self, forKey: .jumpHost)
        peerNodeID = try c.decodeIfPresent(String.self, forKey: .peerNodeID)
        peerRouteMode = try c.decodeIfPresent(MeshPeerRouteMode.self, forKey: .peerRouteMode) ?? .subnet
        engineMode = try c.decodeIfPresent(SSHEngineMode.self, forKey: .engineMode) ?? .native
        portForwards = try c.decodeIfPresent([SSHPortForwardRule].self, forKey: .portForwards) ?? []
        let decodedBookmark = try c.decodeIfPresent(String.self, forKey: .privateKeyBookmarkBase64)
        privateKeyBookmarkBase64 = (decodedBookmark?.isEmpty == false) ? decodedBookmark : nil
        identityID = try c.decodeIfPresent(UUID.self, forKey: .identityID)
        identityProfile = nil
        meshControlSocket = nil; netdURL = nil; bypassTUN = false
        passwordOverride = nil; privateKeyPEMOverride = nil; passphraseOverride = nil
        jumpProxyCommand = nil; jumpUsesSavedCredentials = nil; knownHostsPath = nil
    }
}

/// Reusable channel metadata. Passwords and passphrases live only in Keychain.
public struct SSHJumpChannel: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var host: String
    public var port: Int
    public var username: String
    public var authentication: SSHAuthenticationMethod
    public var identityFile: String
    public var identityID: UUID?
    public var privateKeyBookmarkBase64: String?

    public init(
        id: UUID = UUID(),
        name: String = "",
        host: String = "",
        port: Int = 22,
        username: String = "",
        authentication: SSHAuthenticationMethod = .password,
        identityFile: String = "",
        identityID: UUID? = nil,
        privateKeyBookmarkBase64: String? = nil
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.username = username
        self.authentication = authentication
        self.identityFile = identityFile
        self.identityID = identityID
        self.privateKeyBookmarkBase64 = (privateKeyBookmarkBase64?.isEmpty == false) ? privateKeyBookmarkBase64 : nil
    }

    enum CodingKeys: String, CodingKey {
        case id, name, host, port, username, authentication, identityFile, identityID, privateKeyBookmarkBase64
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        host = try c.decode(String.self, forKey: .host)
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? 22
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
        authentication = try c.decodeIfPresent(SSHAuthenticationMethod.self, forKey: .authentication) ?? .password
        identityFile = try c.decodeIfPresent(String.self, forKey: .identityFile) ?? ""
        identityID = try c.decodeIfPresent(UUID.self, forKey: .identityID)
        let decodedBookmark = try c.decodeIfPresent(String.self, forKey: .privateKeyBookmarkBase64)
        privateKeyBookmarkBase64 = (decodedBookmark?.isEmpty == false) ? decodedBookmark : nil
    }

    public static func keychainPrivateKeyPath(for channelID: UUID) -> String {
        "keychain://jump/\(channelID.uuidString.lowercased())"
    }

    public var usesKeychainPrivateKey: Bool {
        identityFile.lowercased().hasPrefix("keychain://")
    }

    public var displayName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? host : name
    }

    public func configuration(
        useSavedCredentials: Bool = true,
        allowsInteraction: Bool = true,
        timeout: Int = 30,
        identity: SSHIdentityProfile? = nil
    ) -> SSHConnectionConfiguration {
        let resolvedIdentity = identity ?? identityID.flatMap { SSHIdentityRegistry.shared.profile(for: $0) }
        let effectiveAuth = resolvedIdentity?.sshAuthenticationMethod ?? authentication
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveUser: String
        if !trimmedUser.isEmpty {
            effectiveUser = trimmedUser
        } else {
            effectiveUser = resolvedIdentity?.username.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        let rawKeyPath = resolvedIdentity.map(\.privateKeyPath) ?? identityFile
        let effectiveKeyFile = (effectiveAuth == .privateKey && !rawKeyPath.isEmpty) ? rawKeyPath : nil
        let effectiveBookmark = resolvedIdentity?.privateKeyBookmarkBase64 ?? privateKeyBookmarkBase64

        return SSHConnectionConfiguration(
            identifier: "jump:" + id.uuidString,
            host: host,
            username: effectiveUser.isEmpty ? nil : effectiveUser,
            port: port,
            authentication: effectiveAuth,
            identityFile: effectiveKeyFile,
            usesSSHConfig: false,
            useSavedCredentials: useSavedCredentials,
            allowsAuthenticationInteraction: allowsInteraction,
            connectionTimeoutSeconds: timeout,
            privateKeyBookmarkBase64: effectiveBookmark,
            identityID: identityID,
            identityProfile: resolvedIdentity
        )
    }

    public var validationMessage: String? {
        let resolvedIdentity = identityID.flatMap { SSHIdentityRegistry.shared.profile(for: $0) }
        let effectiveUser = username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (resolvedIdentity?.username.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
            : username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !effectiveUser.isEmpty else { return "请输入跳板用户名。" }
        do {
            try SSHConfigurationValidator.validate(configuration(identity: resolvedIdentity))
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}

public enum SSHConfigurationValidator {
    public static func validate(_ value: SSHConnectionConfiguration) throws {
        if value.jumpChannelID != nil && value.peerNodeID != nil {
            throw SSHError.invalidConfiguration("不能同时绑定 SSH 跳板通道与组网设备通道。")
        }
        if let id = value.jumpChannelID {
            guard let jump = value.jumpHost, jump.id == id else { throw SSHError.invalidConfiguration("跳板通道不存在，请重新选择通道。") }
            guard let username = value.username, !username.isEmpty else { throw SSHError.invalidConfiguration("通过跳板连接时请输入目标服务器用户名。") }
            try validate(jump.configuration())
        } else if value.jumpHost != nil { throw SSHError.invalidConfiguration("跳板通道标识不匹配。") }
        if let peerNodeID = value.peerNodeID {
            guard MeshNodeIDValidator.isValid(peerNodeID) else {
                throw SSHError.invalidConfiguration("组网节点标识格式无效。")
            }
            guard let username = value.username, !username.isEmpty else {
                throw SSHError.invalidConfiguration("通过组网设备连接时请输入目标服务器用户名。")
            }
        }
        guard !value.host.isEmpty, value.host.utf8.count <= 253,
              !value.host.hasPrefix("-"), !value.host.contains(where: { $0.isWhitespace || $0.isNewline }),
              value.host.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }),
              value.host.unicodeScalars.allSatisfy({
                  CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-:[]%").contains($0)
              }) else {
            throw SSHError.invalidConfiguration("请输入完整主机地址或 SSH Host 别名。")
        }
        if let username = value.username {
            guard !username.isEmpty, !username.hasPrefix("-"), username.utf8.count <= 128,
                  username.unicodeScalars.allSatisfy({ CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-\\").contains($0) }) else {
                throw SSHError.invalidConfiguration("SSH 用户名格式无效。")
            }
        }
        if let port = value.port, !(1...65535).contains(port) { throw SSHError.invalidConfiguration("端口范围为 1–65535。") }
        guard (5...300).contains(value.connectionTimeoutSeconds) else { throw SSHError.invalidConfiguration("SSH 超时应为 5–300 秒。") }
        let resolvedIdentity = value.identityProfile ?? value.identityID.flatMap { SSHIdentityRegistry.shared.profile(for: $0) }
        let hasIdentityKey = resolvedIdentity.map { !$0.privateKeyPath.isEmpty || !($0.privateKeyBookmarkBase64?.isEmpty ?? true) } ?? false
        if value.authentication == .privateKey
            && (value.identityFile?.isEmpty ?? true)
            && (value.privateKeyPEMOverride?.isEmpty ?? true)
            && (value.privateKeyBookmarkBase64?.isEmpty ?? true)
            && !hasIdentityKey {
            throw SSHError.invalidConfiguration("请选择 SSH 私钥文件。")
        }
        if let path = value.identityFile, path.contains("\0") || path.contains("\n") || path.contains("\r") {
            throw SSHError.invalidConfiguration("私钥路径无效。")
        }
    }

    public static func hostKeyAlias(_ value: SSHConnectionConfiguration) -> String? {
        if value.jumpChannelID != nil || value.identifier.hasPrefix("jump:") {
            let scope = [(value.jumpChannelID?.uuidString ?? "jump"), value.identifier, value.host, String(value.port ?? 22)].joined(separator: "\0")
            return "sshmon-" + SHA256.hash(data: Data(scope.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        if let peerNodeID = value.peerNodeID {
            let peerScope = value.usesPeerHostSSH ? "mesh-host-ssh:" + peerNodeID : "peer:" + peerNodeID
            let scope = [peerScope, value.identifier, value.host, String(value.port ?? 22)].joined(separator: "\0")
            return "sshmon-" + SHA256.hash(data: Data(scope.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        return nil
    }
}
