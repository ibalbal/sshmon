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
    public var meshControlSocket: String?
    public var netdURL: URL?
    /// Runtime-only outer transport flag: bypasses local TUN proxy via physical NIC without touching remote shell.
    public var bypassTUN: Bool
    // Runtime-only, constructed from an authenticated, app-owned jump master.
    public var jumpUsesSavedCredentials: Bool?
    public var knownHostsPath: String?
    var jumpProxyCommand: String?

    public init(identifier: String = UUID().uuidString, host: String, username: String? = nil,
                port: Int? = nil, authentication: SSHAuthenticationMethod = .automatic,
                identityFile: String? = nil, usesSSHConfig: Bool = true, useSavedCredentials: Bool = true,
                allowsAuthenticationInteraction: Bool = true, connectionTimeoutSeconds: Int = 30,
                peerNodeID: String? = nil, meshControlSocket: String? = nil, netdURL: URL? = nil,
                bypassTUN: Bool = false) {
        self.identifier = identifier; self.host = host; self.username = username
        self.port = port; self.authentication = authentication; self.identityFile = identityFile
        self.useSavedCredentials = useSavedCredentials
        self.usesSSHConfig = usesSSHConfig
        self.allowsAuthenticationInteraction = allowsAuthenticationInteraction
        self.connectionTimeoutSeconds = connectionTimeoutSeconds
        self.jumpChannelID = nil; self.jumpHost = nil; self.jumpProxyCommand = nil
        self.peerNodeID = peerNodeID; self.meshControlSocket = meshControlSocket; self.netdURL = netdURL
        self.bypassTUN = bypassTUN
        self.jumpUsesSavedCredentials = nil; self.knownHostsPath = nil
    }

    enum CodingKeys: CodingKey { case identifier, host, username, port, authentication, identityFile, useSavedCredentials, usesSSHConfig, allowsAuthenticationInteraction, connectionTimeoutSeconds, jumpChannelID, jumpHost, peerNodeID }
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
        meshControlSocket = nil; netdURL = nil; bypassTUN = false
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
    public init(id: UUID = UUID(), name: String = "", host: String = "", port: Int = 22,
                username: String = "", authentication: SSHAuthenticationMethod = .password, identityFile: String = "") {
        self.id = id; self.name = name; self.host = host; self.port = port
        self.username = username; self.authentication = authentication; self.identityFile = identityFile
    }
    public var displayName: String { name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? host : name }
    public func configuration(useSavedCredentials: Bool = true, allowsInteraction: Bool = true, timeout: Int = 30) -> SSHConnectionConfiguration {
        SSHConnectionConfiguration(identifier: "jump:" + id.uuidString, host: host, username: username, port: port,
            authentication: authentication, identityFile: authentication == .privateKey && !identityFile.isEmpty ? identityFile : nil,
            usesSSHConfig: false, useSavedCredentials: useSavedCredentials,
            allowsAuthenticationInteraction: allowsInteraction, connectionTimeoutSeconds: timeout)
    }
    public var validationMessage: String? {
        guard !username.isEmpty else { return "请输入跳板用户名。" }
        do { try SSHArguments.validate(configuration()); return nil }
        catch { return error.localizedDescription }
    }
}

public struct SSHAuthenticationRequest: Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable { case hostTrust, password, privateKeyPassphrase, challenge }
    public let id: UUID
    public let kind: Kind
    public let prompt: String
    public let fingerprint: String?
    public let target: String
    public let isJumpHost: Bool
    public var canRemember: Bool { kind == .password || kind == .privateKeyPassphrase }

    public init(id: UUID = UUID(), kind: Kind, prompt: String, fingerprint: String? = nil, target: String = "", isJumpHost: Bool = false) {
        self.id = id; self.kind = kind; self.prompt = prompt; self.fingerprint = fingerprint; self.target = target; self.isJumpHost = isJumpHost
    }
}

public enum SSHAuthenticationResponse: Sendable {
    case provide(String, remember: Bool)
    case approveHost
    case cancel
    case requireUserInteraction
}

public struct SSHCommandResult: Sendable {
    public let standardOutput: String
    public let standardError: String
    public let exitCode: Int32
}

public enum SSHError: Error, LocalizedError, Equatable, Sendable {
    case invalidConfiguration(String), helperUnavailable, alreadyRunning, cancelled, timedOut
    case connectionFailed, authenticationFailed, authenticationRequired, hostKeyChanged, hostTrustFailed
    case outputLimitExceeded, ipcFailure, ipcPermissionDenied, invalidMetrics
    case localStorageFull, localPreparationFailed(String)
    case firstSampleTimedOut(Int), sampleStreamTimedOut(Int)

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let reason): return reason
        case .helperUnavailable: return "找不到可用的 SSH 认证辅助程序。"
        case .alreadyRunning: return "该连接已有任务正在执行。"
        case .cancelled: return "连接已取消。"
        case .timedOut: return "SSH 任务超时。"
        case .connectionFailed: return "SSH 连接失败，请检查地址、端口和网络。"
        case .authenticationFailed: return "认证失败。已停止尝试，避免反复使用错误凭据。"
        case .authenticationRequired: return "自动重连需要密码、口令或主机身份确认，请手动开始监控。"
        case .localStorageFull: return "Mac 本地磁盘空间不足，无法创建 SSH 认证资源。请释放本机磁盘空间后重新开始监控。"
        case .localPreparationFailed(let reason): return "无法准备本地 SSH 连接：\(reason)"
        case .firstSampleTimedOut(let seconds): return "SSH 已连接，但 \(seconds) 秒内未收到有效的基础指标。请检查远端 shell、/proc 读取权限及采集诊断。"
        case .sampleStreamTimedOut(let seconds): return "连续 \(seconds) 秒未收到新的基础指标，监控连接已停止。"
        case .hostKeyChanged: return "服务器主机密钥已变化。连接已阻止，请核对服务器身份。"
        case .hostTrustFailed: return "服务器身份未获信任，连接已停止。"
        case .outputLimitExceeded: return "SSH 输出超过允许大小，任务已停止。"
        case .ipcFailure: return "SSH 认证辅助程序通信失败。"
        case .ipcPermissionDenied: return "当前运行环境禁止建立本地认证通道，请在正常 macOS App 环境中运行。"
        case .invalidMetrics: return "服务器返回的采集帧无效或超出大小限制，已停止连接。"
        }
    }
}

public typealias SSHInteraction = @Sendable (SSHAuthenticationRequest) async -> SSHAuthenticationResponse

public enum SSHConnectionStage: String, Sendable {
    case jumpAuthentication = "跳板 SSH 登录"
    case authentication = "SSH 登录"
    case multiplexing = "建立采集通道"
    case collection = "读取监控数据"
}

/// Preserve the underlying retry category and a bounded, redacted SSH diagnostic.
public struct SSHConnectionFailure: Error, LocalizedError, Sendable {
    public let reason: SSHError
    public let stage: SSHConnectionStage
    public let diagnostic: String
    init(reason: SSHError, stage: SSHConnectionStage, redactedDiagnostic: String) {
        self.reason = reason; self.stage = stage
        diagnostic = String(SSHOutputSanitizer.clean(redactedDiagnostic)
            .trimmingCharacters(in: .whitespacesAndNewlines).prefix(4_096))
    }
    public var errorDescription: String? {
        let summary = "\(stage.rawValue)：\(reason.localizedDescription)"
        return diagnostic.isEmpty ? summary : summary + "\n" + diagnostic
    }
}

/// An internal askpass wire message. Secret replies are never Codable app configuration.
public struct SSHAskpassRequest: Codable, Sendable {
    public let token: String
    public let prompt: String
    public let hint: String?
    public init(token: String, prompt: String, hint: String?) {
        self.token = token; self.prompt = prompt; self.hint = hint
    }
}

public struct SSHAskpassReply: Codable, Sendable {
    public let value: String?
    public init(value: String?) { self.value = value }
}
