import Foundation
import SSHMonShared

public enum AuthenticationMethod: String, Codable, CaseIterable, Sendable {
    case password
    case privateKey
    case agent

    public var title: String {
        switch self {
        case .password: return L10n.tr("账号密码")
        case .privateKey: return L10n.tr("SSH 私钥")
        case .agent: return L10n.tr("SSH 代理")
        }
    }
}

public enum SSHTUNBypassPolicy: String, Codable, CaseIterable, Sendable {
    case inherit
    case bypass
    case allowTUN

    public var title: String {
        switch self {
        case .inherit: return L10n.tr("跟随全局")
        case .bypass: return L10n.tr("绕过 TUN 直连")
        case .allowTUN: return L10n.tr("允许走系统 TUN")
        }
    }

    public func resolvesToBypass(globalEnabled: Bool) -> Bool {
        switch self {
        case .inherit: return globalEnabled
        case .bypass: return true
        case .allowTUN: return false
        }
    }
}

/// Connection metadata only. Credentials are deliberately excluded from persistence.
public struct ServerDefinition: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var host: String
    public var port: Int
    public var username: String
    public var authentication: AuthenticationMethod
    public var privateKeyPath: String
    public var usesSSHConfig: Bool
    public var connectionTimeoutSeconds: Int
    public var jumpChannelID: UUID?
    public var peerNodeID: String?
    public var isPeerSelfHost: Bool
    public var tunBypassPolicy: SSHTUNBypassPolicy
    public var sshEngineMode: SSHEngineMode
    public var portForwards: [SSHPortForwardRule]
    public var privateKeyBookmarkBase64: String?
    public var identityID: UUID?

    public init(id: UUID = UUID(), name: String = "", host: String = "", port: Int = 22,
                username: String = "", authentication: AuthenticationMethod = .agent,
                privateKeyPath: String = "", usesSSHConfig: Bool = true, connectionTimeoutSeconds: Int = 30,
                jumpChannelID: UUID? = nil, peerNodeID: String? = nil, isPeerSelfHost: Bool = false,
                tunBypassPolicy: SSHTUNBypassPolicy = .inherit,
                sshEngineMode: SSHEngineMode = .native,
                portForwards: [SSHPortForwardRule] = [],
                privateKeyBookmarkBase64: String? = nil,
                identityID: UUID? = nil) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.username = username
        self.authentication = authentication
        self.privateKeyPath = privateKeyPath
        self.usesSSHConfig = usesSSHConfig
        self.connectionTimeoutSeconds = connectionTimeoutSeconds
        self.jumpChannelID = jumpChannelID
        self.peerNodeID = peerNodeID
        self.isPeerSelfHost = isPeerSelfHost
        self.tunBypassPolicy = tunBypassPolicy
        self.sshEngineMode = sshEngineMode
        self.portForwards = portForwards
        self.privateKeyBookmarkBase64 = privateKeyBookmarkBase64
        self.identityID = identityID
    }

    public static func keychainPrivateKeyPath(for serverID: UUID) -> String {
        "keychain://server/\(serverID.uuidString.lowercased())"
    }

    public var usesKeychainPrivateKey: Bool {
        privateKeyPath.hasPrefix("keychain://")
    }

    enum CodingKeys: CodingKey {
        case id, name, host, port, username, authentication, privateKeyPath, usesSSHConfig, connectionTimeoutSeconds, jumpChannelID, peerNodeID, isPeerSelfHost, tunBypassPolicy, sshEngineMode, portForwards, privateKeyBookmarkBase64, identityID
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        host = try c.decode(String.self, forKey: .host)
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? 22
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
        authentication = try c.decodeIfPresent(AuthenticationMethod.self, forKey: .authentication) ?? .agent
        privateKeyPath = try c.decodeIfPresent(String.self, forKey: .privateKeyPath) ?? ""
        usesSSHConfig = try c.decodeIfPresent(Bool.self, forKey: .usesSSHConfig) ?? true
        let timeout = try c.decodeIfPresent(Int.self, forKey: .connectionTimeoutSeconds) ?? 30
        connectionTimeoutSeconds = (5...300).contains(timeout) ? timeout : 30
        jumpChannelID = try c.decodeIfPresent(UUID.self, forKey: .jumpChannelID)
        let decodedPeer = try c.decodeIfPresent(String.self, forKey: .peerNodeID)?.trimmingCharacters(in: .whitespacesAndNewlines)
        peerNodeID = (decodedPeer?.isEmpty == false) ? decodedPeer : nil
        isPeerSelfHost = try c.decodeIfPresent(Bool.self, forKey: .isPeerSelfHost) ?? false
        tunBypassPolicy = try c.decodeIfPresent(SSHTUNBypassPolicy.self, forKey: .tunBypassPolicy) ?? .inherit
        if let decodedEngineMode = try c.decodeIfPresent(SSHEngineMode.self, forKey: .sshEngineMode) {
            sshEngineMode = decodedEngineMode
        } else if authentication == .agent && usesSSHConfig && privateKeyPath.isEmpty && jumpChannelID == nil && peerNodeID == nil {
            sshEngineMode = .systemOpenSSH
        } else {
            sshEngineMode = .native
        }
        portForwards = try c.decodeIfPresent([SSHPortForwardRule].self, forKey: .portForwards) ?? []
        let decodedBookmark = try c.decodeIfPresent(String.self, forKey: .privateKeyBookmarkBase64)
        privateKeyBookmarkBase64 = (decodedBookmark?.isEmpty == false) ? decodedBookmark : nil
        identityID = try c.decodeIfPresent(UUID.self, forKey: .identityID)
    }

    public var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        let hostTrimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if !hostTrimmed.isEmpty { return hostTrimmed }
        return peerNodeID ?? host
    }

    public func hasSameAuthenticationTarget(as other: Self) -> Bool {
        id == other.id && host == other.host && port == other.port && username == other.username
            && authentication == other.authentication && privateKeyPath == other.privateKeyPath
            && usesSSHConfig == other.usesSSHConfig && jumpChannelID == other.jumpChannelID
            && peerNodeID == other.peerNodeID && isPeerSelfHost == other.isPeerSelfHost
            && identityID == other.identityID
    }

    public var validationMessage: String? {
        if jumpChannelID != nil && peerNodeID != nil {
            return "不能同时选择 SSH 跳板通道与组网设备通道。"
        }
        if isPeerSelfHost && peerNodeID == nil {
            return "直连对端本机模式必须指定组网节点。"
        }
        if let peerID = peerNodeID, !MeshNodeIDValidator.isValid(peerID) {
            return "组网节点标识格式无效。"
        }
        let address = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if isPeerSelfHost && peerNodeID != nil {
            if !address.isEmpty {
                guard !address.hasPrefix("-"), !address.contains(where: { $0.isWhitespace || $0.isNewline || $0 == "\0" }) else {
                    return "地址不能以连字符开头，也不能包含空白字符。"
                }
            }
            guard (1...65535).contains(port) else { return "端口应为 1–65535。" }
            guard (5...300).contains(connectionTimeoutSeconds) else { return "超时应为 5–300 秒。" }
            return nil
        }
        guard !address.isEmpty else { return "请输入服务器地址或 SSH Host 别名。" }
        guard !address.hasPrefix("-"), !address.contains(where: { $0.isWhitespace || $0.isNewline || $0 == "\0" }) else {
            return "地址不能以连字符开头，也不能包含空白字符。"
        }
        guard (1...65535).contains(port) else { return "端口应为 1–65535。" }
        guard (5...300).contains(connectionTimeoutSeconds) else { return "SSH 超时应为 5–300 秒。" }
        let resolvedIdentity = identityID.flatMap { SSHIdentityRegistry.shared.profile(for: $0) }
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveUser = trimmedUser.isEmpty
            ? (resolvedIdentity?.username.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
            : trimmedUser
        if (!usesSSHConfig || jumpChannelID != nil || peerNodeID != nil) && effectiveUser.isEmpty {
            if jumpChannelID != nil { return "通过跳板连接时请输入目标服务器用户名。" }
            if peerNodeID != nil { return "通过组网设备连接时请输入目标服务器用户名。" }
            return "直接连接时请输入 Linux 用户名。"
        }
        let effectiveAuth = resolvedIdentity?.authentication ?? authentication
        let effectiveKeyPath = resolvedIdentity.map(\.privateKeyPath) ?? privateKeyPath
        let effectiveBookmark = resolvedIdentity?.privateKeyBookmarkBase64 ?? privateKeyBookmarkBase64
        if effectiveAuth == .privateKey
            && effectiveKeyPath.isEmpty
            && (effectiveBookmark?.isEmpty ?? true) {
            return "请选择私钥文件。"
        }
        return nil
    }
}

extension ServerDefinition {
    public func sshConfiguration(useSavedCredentials: Bool = true,
                                 allowsAuthenticationInteraction: Bool = true,
                                 jumpHost: SSHJumpChannel? = nil,
                                 netdURL: URL? = nil,
                                 meshControlSocket: String? = nil,
                                 bypassTUN: Bool = false,
                                 identity: SSHIdentityProfile? = nil) -> SSHConnectionConfiguration {
        let resolvedIdentity = identity ?? identityID.flatMap { SSHIdentityRegistry.shared.profile(for: $0) }
        let effectiveAuth = resolvedIdentity?.authentication ?? authentication
        let method: SSHAuthenticationMethod
        switch effectiveAuth { case .password: method = .password; case .privateKey: method = .privateKey; case .agent: method = .automatic }
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveUser = trimmedUser.isEmpty
            ? (resolvedIdentity?.username.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
            : trimmedUser
        let effectiveKeyPath = resolvedIdentity.map(\.privateKeyPath) ?? privateKeyPath
        let effectiveBookmark = resolvedIdentity?.privateKeyBookmarkBase64 ?? privateKeyBookmarkBase64
        // `bypassTUN` must already account for the user's own ssh config (see
        // SSHUserConfigProxyProbe); this function stays synchronous and side-effect free.
        let effectiveBypass = bypassTUN && peerNodeID == nil
        var result = SSHConnectionConfiguration(
            identifier: id.uuidString,
            host: host,
            username: effectiveUser.isEmpty ? nil : effectiveUser,
            port: usesSSHConfig && jumpChannelID == nil && peerNodeID == nil && port == 22 ? nil : port,
            authentication: method,
            identityFile: effectiveKeyPath.isEmpty ? nil : effectiveKeyPath,
            usesSSHConfig: usesSSHConfig,
            useSavedCredentials: useSavedCredentials,
            allowsAuthenticationInteraction: allowsAuthenticationInteraction,
            connectionTimeoutSeconds: connectionTimeoutSeconds,
            peerNodeID: peerNodeID,
            meshControlSocket: meshControlSocket,
            netdURL: netdURL,
            bypassTUN: effectiveBypass,
            engineMode: sshEngineMode,
            portForwards: portForwards,
            privateKeyBookmarkBase64: effectiveBookmark,
            identityID: identityID,
            identityProfile: resolvedIdentity
        )
        result.jumpChannelID = jumpChannelID; result.jumpHost = jumpHost
        return result
    }
}
