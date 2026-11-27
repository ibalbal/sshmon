import Foundation

public struct SSHAuthenticationRequest: Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable { case hostTrust, password, privateKeyPassphrase, challenge, oneTimeCode }
    public let id: UUID
    public let kind: Kind
    public let prompt: String
    public let fingerprint: String?
    public let target: String
    public let isJumpHost: Bool
    public let promptTitle: String?
    public let instruction: String?
    public let promptText: String?
    public let echo: Bool
    public let hostKeyAlgorithm: String?
    public let isHostKeyChanged: Bool
    public var canRemember: Bool { kind == .password || kind == .privateKeyPassphrase }

    public init(
        id: UUID = UUID(),
        kind: Kind,
        prompt: String,
        fingerprint: String? = nil,
        target: String = "",
        isJumpHost: Bool = false,
        promptTitle: String? = nil,
        instruction: String? = nil,
        promptText: String? = nil,
        echo: Bool = false,
        hostKeyAlgorithm: String? = nil,
        isHostKeyChanged: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.prompt = prompt
        self.fingerprint = fingerprint
        self.target = target
        self.isJumpHost = isJumpHost
        self.promptTitle = promptTitle
        self.instruction = instruction
        self.promptText = promptText
        self.echo = echo
        self.hostKeyAlgorithm = hostKeyAlgorithm
        self.isHostKeyChanged = isHostKeyChanged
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

    public init(standardOutput: String, standardError: String, exitCode: Int32) {
        self.standardOutput = standardOutput
        self.standardError = standardError
        self.exitCode = exitCode
    }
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
    package init(reason: SSHError, stage: SSHConnectionStage, redactedDiagnostic: String) {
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

public enum SSHOutputSanitizer {
    private static let ansiRegex = try! NSRegularExpression(pattern: "\u{001B}\\[[0-?]*[ -/]*[@-~]")
    public static func clean(_ input: String) -> String {
        if input.utf8.allSatisfy({ ($0 >= 0x20 && $0 != 0x7F) || $0 == 0x0A || $0 == 0x09 }) {
            return input
        }
        let stripped: String
        if input.utf8.contains(0x1B) {
            let range = NSRange(input.startIndex..., in: input)
            stripped = ansiRegex.stringByReplacingMatches(in: input, range: range, withTemplate: "")
        } else {
            stripped = input
        }
        return String(String.UnicodeScalarView(stripped.unicodeScalars.filter {
            $0 == "\n" || $0 == "\t" || !CharacterSet.controlCharacters.contains($0)
        }))
    }
}
