import Foundation

// MARK: - §13.5 Managed Local PTY Launch Contract (Cross-Platform Core Types)

/// Parameterized local PTY launch specification for `POST /v1/agent/local-pty` (§13.5).
/// Plain default login shells (`requiresManagedCreate == false`) bypass this endpoint and open
/// directly via `ConnectionService.openPTY(.local, resume: nil)`.
public struct AirTTYLocalPTYLaunchRequest: Sendable, Equatable {
    public static let maxColumns = 1000
    public static let maxRows = 500
    public static let maxTermBytes = 128
    public static let maxArgsCount = 256
    public static let maxEnvCount = 128
    public static let maxEnvKeyBytes = 128
    public static let maxEnvValueBytes = 32_768
    public static let maxLabelsCount = 32
    public static let maxLabelKeyBytes = 64
    public static let maxLabelValueBytes = 256

    public var sessionID: UUID
    public var cwd: String?
    public var command: String?
    public var args: [String]
    public var env: [String: String]
    public var injectHookEnv: Bool
    public var term: String
    public var size: TerminalSize
    public var labels: [String: String]

    public init(
        sessionID: UUID,
        cwd: String? = nil,
        command: String? = nil,
        args: [String] = [],
        env: [String: String] = [:],
        injectHookEnv: Bool = false,
        term: String = "xterm-256color",
        size: TerminalSize = TerminalSize(cols: 80, rows: 24),
        labels: [String: String] = [:]
    ) {
        self.sessionID = sessionID
        self.cwd = cwd
        self.command = command
        self.args = args
        self.env = env
        self.injectHookEnv = injectHookEnv
        self.term = term
        self.size = size
        self.labels = labels
    }

    /// True when the session needs `POST /v1/agent/local-pty` before attaching.
    public var requiresManagedCreate: Bool {
        cwd != nil || command != nil || !args.isEmpty || !env.isEmpty || injectHookEnv
    }

    /// Validates all §13.5 structural and security boundaries before sending IPC.
    public func validate() throws {
        guard size.cols >= 2, size.cols <= Self.maxColumns,
              size.rows >= 1, size.rows <= Self.maxRows else {
            throw AirTTYLocalPTYLaunchError.invalidRequest(
                message: "终端尺寸无效（\(size.cols)×\(size.rows)）。"
            )
        }
        let trimmedTerm = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTerm.isEmpty,
              trimmedTerm.utf8.count <= Self.maxTermBytes,
              trimmedTerm.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw AirTTYLocalPTYLaunchError.invalidRequest(message: "终端 TERM 名称无效。")
        }
        if let cwd {
            guard cwd.hasPrefix("/"), !cwd.contains("\0") else {
                throw AirTTYLocalPTYLaunchError.invalidRequest(message: "工作目录必须是绝对路径。")
            }
        }
        if let command {
            let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !command.contains("\0") else {
                throw AirTTYLocalPTYLaunchError.invalidRequest(message: "启动命令不能为空或包含非法字符。")
            }
        } else if !args.isEmpty {
            throw AirTTYLocalPTYLaunchError.invalidRequest(message: "指定命令参数时必须同时指定可执行命令。")
        }
        guard args.count <= Self.maxArgsCount else {
            throw AirTTYLocalPTYLaunchError.invalidRequest(message: "命令参数数量超过上限（\(Self.maxArgsCount)）。")
        }
        for arg in args where arg.contains("\0") {
            throw AirTTYLocalPTYLaunchError.invalidRequest(message: "命令参数包含非法空字符。")
        }
        guard env.count <= Self.maxEnvCount else {
            throw AirTTYLocalPTYLaunchError.invalidRequest(message: "环境变量覆盖数量超过上限（\(Self.maxEnvCount)）。")
        }
        for (key, value) in env {
            guard Self.isValidEnvKey(key), !Self.isForbiddenEnvKey(key) else {
                throw AirTTYLocalPTYLaunchError.invalidRequest(message: "禁止覆盖受保护环境变量：\(key)")
            }
            guard value.utf8.count <= Self.maxEnvValueBytes, !value.contains("\0") else {
                throw AirTTYLocalPTYLaunchError.invalidRequest(message: "环境变量值超出限制或包含非法字符：\(key)")
            }
        }
        guard labels.count <= Self.maxLabelsCount else {
            throw AirTTYLocalPTYLaunchError.invalidRequest(message: "标签数量超过上限（\(Self.maxLabelsCount)）。")
        }
        for (key, value) in labels {
            let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedKey.isEmpty,
                  trimmedKey.utf8.count <= Self.maxLabelKeyBytes,
                  !Self.containsControlChar(trimmedKey),
                  !Self.isSecretBearingLabelKey(trimmedKey) else {
                throw AirTTYLocalPTYLaunchError.invalidRequest(message: "标签键非法或包含敏感字段：\(key)")
            }
            guard value.utf8.count <= Self.maxLabelValueBytes,
                  !Self.containsControlChar(value) else {
                throw AirTTYLocalPTYLaunchError.invalidRequest(message: "标签值超出长度上限或包含控制字符：\(key)")
            }
        }
    }

    public static func isForbiddenEnvKey(_ key: String) -> Bool {
        let upper = key.uppercased()
        if forbiddenExactEnvKeys.contains(upper) { return true }
        return forbiddenEnvPrefixes.contains { upper.hasPrefix($0) }
    }

    public static func isSecretBearingLabelKey(_ key: String) -> Bool {
        let lower = key.lowercased()
        return secretLabelSubstrings.contains { lower.contains($0) }
    }

    private static func isValidEnvKey(_ key: String) -> Bool {
        let bytes = Array(key.utf8)
        guard !bytes.isEmpty, bytes.count <= maxEnvKeyBytes else { return false }
        let first = bytes[0]
        guard (65...90).contains(first) || (97...122).contains(first) || first == 95 else { return false }
        return bytes.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 95
        }
    }

    private static func containsControlChar(_ value: String) -> Bool {
        value.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }

    private static let forbiddenExactEnvKeys: Set<String> = [
        "PATH", "SHELL", "HOME", "USER", "LOGNAME", "ZDOTDIR",
        "ENV", "BASH_ENV", "IFS", "CDPATH", "FPATH", "TMPDIR",
        "PROMPT_COMMAND", "PS4", "PYTHONPATH", "RUBYOPT", "NODE_OPTIONS",
        "PERL5OPT", "JAVA_TOOL_OPTIONS",
        "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY", "FTP_PROXY",
        "AIRTTY_HOOK_TOKEN", "AIRTTY_HOOK_ENDPOINT", "AIRTTY_SESSION_ID"
    ]

    private static let forbiddenEnvPrefixes: [String] = [
        "DYLD_", "LD_", "BASH_FUNC_"
    ]

    private static let secretLabelSubstrings: [String] = [
        "token", "secret", "password", "passwd", "apikey", "api_key",
        "private_key", "credential", "authorization", "cookie"
    ]
}

public struct AirTTYLocalPTYLaunchResult: Sendable, Equatable {
    public let ptySessionID: String

    public init(ptySessionID: String) {
        self.ptySessionID = ptySessionID
    }
}

public enum AirTTYLocalPTYLaunchError: Error, Sendable, Equatable {
    case policyDenied(message: String)
    case conflict(sessionID: String, message: String)
    case invalidRequest(message: String)
    case maxSessions(message: String)
    case daemonUnavailable(message: String)
    case upgradeRequired(AirTTYConnError)
    case invalidResponse(message: String)
    case indeterminate(message: String)

    public var userFacingSummary: String {
        switch self {
        case .policyDenied(let message):
            return message.isEmpty ? "当前环境不允许启动本地宿主终端。" : message
        case .conflict(_, let message):
            return message.isEmpty ? "会话标识已存在，请新建会话后重试。" : "会话标识冲突：\(message)"
        case .invalidRequest(let message):
            return message.isEmpty ? "本地终端启动参数无效。" : message
        case .maxSessions(let message):
            return message.isEmpty ? "本地持久终端会话数已达上限，请关闭闲置会话后重试。" : message
        case .daemonUnavailable(let message):
            return message.isEmpty ? "本地后台服务不可用，请检查后台服务状态后重试。" : message
        case .upgradeRequired(let error):
            return error.message.isEmpty ? "本地后台服务版本过旧，请升级后重试。" : error.message
        case .invalidResponse(let message):
            return message.isEmpty ? "本地后台服务返回了无效响应。" : message
        case .indeterminate(let message):
            return message.isEmpty
                ? "创建请求已发送但连接中断，请先检查后台会话列表再决定操作。"
                : message
        }
    }

    public var isIndeterminate: Bool {
        if case .indeterminate = self { return true }
        return false
    }
}

/// Platform-side client contract for creating a parameterized hosted local PTY in `netd`.
public protocol AirTTYLocalPTYLaunching: Sendable {
    func createLocalPTY(_ request: AirTTYLocalPTYLaunchRequest) async throws -> AirTTYLocalPTYLaunchResult
}

/// Explicit fail-closed launcher for environments where local host PTY creation is unsupported
/// (e.g. Mac App Store sandbox or iOS). Never synthesizes fake readiness.
public struct AirTTYUnsupportedLocalPTYLauncher: AirTTYLocalPTYLaunching {
    public let message: String

    public init(message: String = "App Store 沙盒版不支持启动本机宿主终端，请使用官网直装版或连接远程节点。") {
        self.message = message
    }

    public func createLocalPTY(_ request: AirTTYLocalPTYLaunchRequest) async throws -> AirTTYLocalPTYLaunchResult {
        _ = request
        throw AirTTYLocalPTYLaunchError.policyDenied(message: message)
    }
}

/// Resolves local hosted PTY attachments to `.localDaemon` on direct-daemon builds and `.unknown`
/// elsewhere so checkpoints never enable on non-hosted or sandboxed transports (§13.9.1).
public struct AirTTYLocalPTYHostingResolver: TerminalHostingResolver {
    public let isDirectDaemon: Bool

    public init(isDirectDaemon: Bool) {
        self.isDirectDaemon = isDirectDaemon
    }

    public func hosting(for attachment: AirTTYTerminalAttachedInfo) -> TerminalHosting {
        guard isDirectDaemon, attachment.route.kind == .local, attachment.ptySessionID != nil else {
            return .unknown
        }
        return .localDaemon
    }
}

/// Reconciled host exit outcome discovered via `ptySessions.list()` after an `.indeterminate` POST.
public struct AirTTYLocalPTYReconciledExit: Sendable, Equatable {
    public let ptySessionID: String
    public let exitCode: Int32?

    public init(ptySessionID: String, exitCode: Int32?) {
        self.ptySessionID = ptySessionID
        self.exitCode = exitCode
    }
}

/// Actionable lifecycle outcome surfaced when `forget(_:)` / `close(expecting:)` cannot remove a tab.
public enum AirTTYLocalPTYLifecycleNotice: Sendable, Equatable {
    case closeDenied(reason: String)
    case terminationUnconfirmed(message: String)
    case removalFailed(hostExitConfirmed: Bool)
    case targetChanged
}
