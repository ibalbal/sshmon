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

/// Which Mesh stream carries an SSH session to `peerNodeID` (only meaningful when
/// `peerNodeID != nil && !isPeerSelfHost`; `isPeerSelfHost` entries always use zero-SSHD `PEER_PTY`).
public enum MeshPeerRouteMode: String, Codable, CaseIterable, Sendable {
    /// `SUBNET_TCP`: the peer acts as a LAN connector and dials `host:port` on its network.
    case subnet = "SUBNET_TCP"
    /// `HOST_SSH`: the peer pipes the stream into its OWN loopback Remote Login (`sshd`);
    /// `host`/`port` are advisory only — the peer always dials `127.0.0.1:<its hostSSHPort>`.
    case hostSSH = "HOST_SSH"

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = MeshPeerRouteMode(rawValue: raw.uppercased()) ?? .subnet
    }

    public var title: String {
        switch self {
        case .subnet: return L10n.tr("内网穿透（经组网）")
        case .hostSSH: return L10n.tr("本机 SSH（经组网隧道）")
        }
    }
}

/// Connection metadata only. Credentials are deliberately excluded from persistence.
public struct ServerDefinition: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var host: String
    public var port: Int
    public var username: String
    public var authentication: AuthenticationMethod
    public var privateKeyPath: String
    public var identityFiles: [String]
    public var certificatePath: String?
    public var identityAgent: String?
    public var usesSSHConfig: Bool
    public var connectionTimeoutSeconds: Int
    public var jumpChannelID: UUID?
    public var peerNodeID: String?
    public var isPeerSelfHost: Bool
    public var tunBypassPolicy: SSHTUNBypassPolicy
    public var sshEngineMode: SSHEngineMode
    public var portForwards: [SSHPortForwardRule]
    public var privateKeyBookmarkBase64: String?
    public var certificateBookmarkBase64: String?
    public var identityID: UUID?
    /// Mesh stream kind used when `peerNodeID` is set and this is not a zero-SSHD peer-self entry.
    public var peerRouteMode: MeshPeerRouteMode
    public var persistentSessionMode: SSHPersistentSessionMode
    public var persistentSessionName: String
    /// Optional pixel worker sprite override (`nil` resolves automatically from node attributes).
    public var spriteID: String? = nil

    public init(id: UUID = UUID(), name: String = "", host: String = "", port: Int = 22,
                username: String = "", authentication: AuthenticationMethod = .agent,
                privateKeyPath: String = "",
                identityFiles: [String] = [],
                certificatePath: String? = nil,
                identityAgent: String? = nil,
                usesSSHConfig: Bool = true, connectionTimeoutSeconds: Int = 30,
                jumpChannelID: UUID? = nil, peerNodeID: String? = nil, isPeerSelfHost: Bool = false,
                tunBypassPolicy: SSHTUNBypassPolicy = .inherit,
                sshEngineMode: SSHEngineMode = .native,
                portForwards: [SSHPortForwardRule] = [],
                privateKeyBookmarkBase64: String? = nil,
                certificateBookmarkBase64: String? = nil,
                identityID: UUID? = nil,
                peerRouteMode: MeshPeerRouteMode = .subnet,
                persistentSessionMode: SSHPersistentSessionMode = .none,
                persistentSessionName: String = "",
                spriteID: String? = nil) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.username = username
        self.authentication = authentication
        self.privateKeyPath = privateKeyPath
        self.identityFiles = identityFiles
        self.certificatePath = (certificatePath?.isEmpty == false) ? certificatePath : nil
        self.identityAgent = (identityAgent?.isEmpty == false) ? identityAgent : nil
        self.usesSSHConfig = usesSSHConfig
        self.connectionTimeoutSeconds = connectionTimeoutSeconds
        self.jumpChannelID = jumpChannelID
        self.peerNodeID = peerNodeID
        self.isPeerSelfHost = isPeerSelfHost
        self.tunBypassPolicy = tunBypassPolicy
        self.sshEngineMode = sshEngineMode
        self.portForwards = portForwards
        self.privateKeyBookmarkBase64 = privateKeyBookmarkBase64
        self.certificateBookmarkBase64 = certificateBookmarkBase64
        self.identityID = identityID
        self.peerRouteMode = peerRouteMode
        self.persistentSessionMode = persistentSessionMode
        self.persistentSessionName = persistentSessionName
        let trimmedSprite = spriteID?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.spriteID = (trimmedSprite?.isEmpty == false) ? trimmedSprite : nil
    }

    /// Placeholder target host for `HOST_SSH` routes (the remote peer ignores it and dials its own loopback).
    public static let hostSSHPlaceholderHost = "127.0.0.1"

    /// SSH session to a remote Mac's own Remote Login (`sshd`) via the sandbox-compliant `HOST_SSH` Mesh tunnel.
    public var usesPeerHostSSH: Bool {
        peerNodeID != nil && !isPeerSelfHost && peerRouteMode == .hostSSH
    }

    /// Zero-SSHD Mesh `PEER_PTY` / `PEER_SFTP` / `PEER_METRICS` entry.
    public var isPeerDirect: Bool {
        isPeerSelfHost && peerNodeID != nil
    }

    public static func keychainPrivateKeyPath(for serverID: UUID) -> String {
        "keychain://server/\(serverID.uuidString.lowercased())"
    }

    public static func secureEnclavePrivateKeyPath(for serverID: UUID) -> String {
        "se://server/\(serverID.uuidString.lowercased())"
    }

    public var usesKeychainPrivateKey: Bool {
        privateKeyPath.lowercased().hasPrefix("keychain://")
    }

    public var usesSecureEnclavePrivateKey: Bool {
        privateKeyPath.lowercased().hasPrefix("se://")
    }

    enum CodingKeys: CodingKey {
        case id, name, host, port, username, authentication, privateKeyPath, identityFiles, certificatePath, identityAgent
        case usesSSHConfig, connectionTimeoutSeconds, jumpChannelID, peerNodeID, isPeerSelfHost
        case tunBypassPolicy, sshEngineMode, portForwards, privateKeyBookmarkBase64, certificateBookmarkBase64
        case identityID, peerRouteMode, persistentSessionMode, persistentSessionName, spriteID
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
        identityFiles = try c.decodeIfPresent([String].self, forKey: .identityFiles) ?? []
        let decodedCert = try c.decodeIfPresent(String.self, forKey: .certificatePath)
        certificatePath = (decodedCert?.isEmpty == false) ? decodedCert : nil
        let decodedAgent = try c.decodeIfPresent(String.self, forKey: .identityAgent)
        identityAgent = (decodedAgent?.isEmpty == false) ? decodedAgent : nil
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
        let decodedCertBookmark = try c.decodeIfPresent(String.self, forKey: .certificateBookmarkBase64)
        certificateBookmarkBase64 = (decodedCertBookmark?.isEmpty == false) ? decodedCertBookmark : nil
        identityID = try c.decodeIfPresent(UUID.self, forKey: .identityID)
        peerRouteMode = try c.decodeIfPresent(MeshPeerRouteMode.self, forKey: .peerRouteMode) ?? .subnet
        persistentSessionMode = try c.decodeIfPresent(SSHPersistentSessionMode.self, forKey: .persistentSessionMode) ?? .none
        persistentSessionName = try c.decodeIfPresent(String.self, forKey: .persistentSessionName) ?? ""
        let decodedSprite = try c.decodeIfPresent(String.self, forKey: .spriteID)?.trimmingCharacters(in: .whitespacesAndNewlines)
        spriteID = (decodedSprite?.isEmpty == false) ? decodedSprite : nil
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
            && identityFiles == other.identityFiles && certificatePath == other.certificatePath
            && identityAgent == other.identityAgent
            && usesSSHConfig == other.usesSSHConfig && jumpChannelID == other.jumpChannelID
            && peerNodeID == other.peerNodeID && isPeerSelfHost == other.isPeerSelfHost
            && identityID == other.identityID && peerRouteMode == other.peerRouteMode
    }

    public var validationMessage: String? {
        if isPeerSelfHost && jumpChannelID != nil {
            return "节点直连本机（零 SSHD）模式无需同时指定 SSH 跳板通道。"
        }
        if isPeerSelfHost && peerNodeID == nil {
            return "直连对端本机模式必须指定组网节点。"
        }
        if let peerID = peerNodeID, !MeshNodeIDValidator.isValid(peerID) {
            return "组网节点标识格式无效。"
        }
        let address = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if usesPeerHostSSH && jumpChannelID == nil {
            guard (1...65535).contains(port) else { return "端口应为 1–65535。" }
            guard (5...300).contains(connectionTimeoutSeconds) else { return "SSH 超时应为 5–300 秒。" }
            let resolvedIdentity = identityID.flatMap { SSHIdentityRegistry.shared.profile(for: $0) }
            let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveUser = trimmedUser.isEmpty
                ? (resolvedIdentity?.username.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
                : trimmedUser
            guard !effectiveUser.isEmpty else { return "请输入对端 Mac 的登录用户名（本机 SSH 隧道）。" }
            guard !effectiveUser.hasPrefix("-"), !effectiveUser.contains(where: { $0.isWhitespace || $0.isNewline || $0 == "\0" }) else {
                return "用户名不能以连字符开头，也不能包含空白字符。"
            }
            let effectiveAuth = resolvedIdentity?.authentication ?? authentication
            let effectiveKeyPath = resolvedIdentity.map(\.privateKeyPath) ?? privateKeyPath
            let effectiveBookmark = resolvedIdentity?.privateKeyBookmarkBase64 ?? privateKeyBookmarkBase64
            let hasExtraKeys = identityFiles.contains(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
            if effectiveAuth == .privateKey && effectiveKeyPath.isEmpty && !hasExtraKeys && (effectiveBookmark?.isEmpty ?? true) {
                return "请选择私钥文件。"
            }
            return nil
        }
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
        let hasExtraKeys = identityFiles.contains(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        if effectiveAuth == .privateKey
            && effectiveKeyPath.isEmpty
            && !hasExtraKeys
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
                                 jumpChain: [SSHJumpChannel]? = nil,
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
        let effectiveCertPath = resolvedIdentity?.certificatePath ?? certificatePath
        let effectiveCertBookmark = resolvedIdentity?.certificateBookmarkBase64 ?? certificateBookmarkBase64
        let effectiveAgent = resolvedIdentity?.identityAgent ?? identityAgent
        let effectiveBypass = bypassTUN && peerNodeID == nil
        let resolvedChain: [SSHJumpChannel]
        if let jumpChain {
            resolvedChain = jumpChain
        } else if let jumpID = jumpChannelID {
            var pool = SSHJumpChannelRegistry.shared.allChannels()
            if let jumpHost, let idx = pool.firstIndex(where: { $0.id == jumpHost.id }) {
                pool[idx] = jumpHost
            } else if let jumpHost {
                pool.append(jumpHost)
            }
            resolvedChain = (try? SSHJumpChannel.resolveChain(leafID: jumpID, channels: pool)) ?? []
        } else if let jumpHost {
            resolvedChain = [jumpHost]
        } else {
            resolvedChain = []
        }
        let hostSSHDirect = usesPeerHostSSH && resolvedChain.isEmpty && jumpChannelID == nil

        var result = SSHConnectionConfiguration(
            identifier: id.uuidString,
            host: hostSSHDirect ? Self.hostSSHPlaceholderHost : host,
            username: effectiveUser.isEmpty ? nil : effectiveUser,
            port: usesSSHConfig && jumpChannelID == nil && peerNodeID == nil && port == 22 ? nil : port,
            authentication: method,
            identityFile: effectiveKeyPath.isEmpty ? nil : effectiveKeyPath,
            identityFiles: identityFiles,
            certificatePath: effectiveCertPath,
            identityAgent: effectiveAgent,
            usesSSHConfig: hostSSHDirect ? false : usesSSHConfig,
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
            certificateBookmarkBase64: effectiveCertBookmark,
            identityID: identityID,
            identityProfile: resolvedIdentity,
            jumpChain: resolvedChain,
            persistentSessionMode: persistentSessionMode,
            persistentSessionName: persistentSessionName.isEmpty ? nil : persistentSessionName
        )
        result.jumpChannelID = jumpChannelID
        result.peerRouteMode = (peerNodeID != nil && !isPeerSelfHost) ? peerRouteMode : .subnet
        return result
    }
}
