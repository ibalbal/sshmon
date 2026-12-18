import Foundation

// MARK: - Connection Service Protocols (P1-00 §4 & §8)

/// 由 `ConnectionClient` 在 macOS 和 iOS 上提供，测试可使用 `FakeConnectionService`。
public protocol ConnectionService: Sendable {
    func plan(_ target: AirTTYConnectionTarget) async throws -> AirTTYRoutePlan
    func openPTY(
        _ target: AirTTYConnectionTarget,
        size: TerminalSize,
        term: String,
        name: String?,
        labels: [String: String],
        resume: AirTTYPTYResume?,
        interactive: Bool,
        credentialSource: (any AirTTYCredentialSource)?,
        requestContext: AirTTYConnectionRequestContext
    ) async throws -> any PTYHandle
    func openExec(
        _ target: AirTTYConnectionTarget,
        command: String,
        timeoutSeconds: Int,
        interactive: Bool,
        credentialSource: (any AirTTYCredentialSource)?,
        requestContext: AirTTYConnectionRequestContext
    ) async throws -> any ExecHandle
    func openSFTP(
        _ target: AirTTYConnectionTarget,
        interactive: Bool,
        credentialSource: (any AirTTYCredentialSource)?,
        requestContext: AirTTYConnectionRequestContext
    ) async throws -> any SFTPHandle
    func openMonitor(
        _ target: AirTTYConnectionTarget,
        options: AirTTYMonitorOptions,
        interactive: Bool,
        credentialSource: (any AirTTYCredentialSource)?,
        requestContext: AirTTYConnectionRequestContext
    ) async throws -> any MonitorHandle
    /// 声明式同步指定主机的 SSH 端口转发规则（`target == nil, rules == []` 表示清空，P1-00 §8 Q4）。
    /// 每次同步使用独立操作 ID；绝不传入活终端 / monitor 的 sessionID 作为复用依据（R2 C1 P1-1）。
    /// `mayAuthenticate == false`（自动转发）不弹出交互提示。
    func syncForwards(
        serverID: String,
        target: AirTTYConnectionTarget?,
        rules: [ForwardSpec],
        interactive: Bool,
        credentialSource: (any AirTTYCredentialSource)?,
        mayAuthenticate: Bool,
        requestContext: AirTTYConnectionRequestContext
    ) async throws -> [AirTTYForwardStatus]
    /// 查询 SSH 端口转发实时状态（`serverID == nil` 查询全部主机，P1-00 §8 Q4）。
    func forwardStatuses(serverID: String?) async throws -> [AirTTYForwardStatus]
    var ptySessions: any PTYSessionService { get }
    var trust: any TrustService { get }
    var events: ConnectionEventStore { get }
    func respond(promptID: String, _ answer: AirTTYPromptAnswer) async throws
    /// 立即触发会话重连（对应 `POST /v1/conn/sessions/{id}/reconnect`，P1-00 §8 Q9）。
    func reconnectNow(sessionID: String) async throws
    /// 驱逐指定主机的空闲池化连接，不影响活动会话（对应 `POST /v1/conn/servers/{id}/evict`，P1-00 §8 Q13）。
    @discardableResult
    func evictIdle(serverID: String) async throws -> Int
    func notifyEnvironment(_ event: AirTTYEnvironmentEvent) async
    var preferences: any ConnectionPreferencesService { get }
    /// 运维与诊断辅助子服务（P1-00 §8 Q12）。
    var maintenance: any ConnectionMaintenanceService { get }
}

public extension ConnectionService {
    func openPTY(
        _ target: AirTTYConnectionTarget,
        size: TerminalSize,
        term: String,
        name: String? = nil,
        labels: [String: String] = [:],
        resume: AirTTYPTYResume? = nil,
        interactive: Bool = true,
        credentialSource: (any AirTTYCredentialSource)? = nil,
        requestContext: AirTTYConnectionRequestContext
    ) async throws -> any PTYHandle {
        try await openPTY(
            target, size: size, term: term, name: name, labels: labels, resume: resume,
            interactive: interactive, credentialSource: credentialSource, requestContext: requestContext
        )
    }

    func openExec(
        _ target: AirTTYConnectionTarget,
        command: String,
        timeoutSeconds: Int = AirTTYConnectionWireConstants.execDefaultTimeoutSeconds,
        interactive: Bool = true,
        credentialSource: (any AirTTYCredentialSource)? = nil,
        requestContext: AirTTYConnectionRequestContext
    ) async throws -> any ExecHandle {
        try await openExec(
            target,
            command: command,
            timeoutSeconds: timeoutSeconds,
            interactive: interactive,
            credentialSource: credentialSource,
            requestContext: requestContext
        )
    }

    func openSFTP(
        _ target: AirTTYConnectionTarget,
        interactive: Bool = true,
        credentialSource: (any AirTTYCredentialSource)? = nil,
        requestContext: AirTTYConnectionRequestContext
    ) async throws -> any SFTPHandle {
        try await openSFTP(target, interactive: interactive, credentialSource: credentialSource, requestContext: requestContext)
    }

    func openMonitor(
        _ target: AirTTYConnectionTarget,
        options: AirTTYMonitorOptions = AirTTYMonitorOptions(),
        interactive: Bool = true,
        credentialSource: (any AirTTYCredentialSource)? = nil,
        requestContext: AirTTYConnectionRequestContext
    ) async throws -> any MonitorHandle {
        try await openMonitor(
            target,
            options: options,
            interactive: interactive,
            credentialSource: credentialSource,
            requestContext: requestContext
        )
    }

    func syncForwards(
        serverID: String,
        target: AirTTYConnectionTarget?,
        rules: [ForwardSpec],
        interactive: Bool = true,
        credentialSource: (any AirTTYCredentialSource)? = nil,
        mayAuthenticate: Bool = true,
        requestContext: AirTTYConnectionRequestContext
    ) async throws -> [AirTTYForwardStatus] {
        try await syncForwards(
            serverID: serverID,
            target: target,
            rules: rules,
            interactive: interactive,
            credentialSource: credentialSource,
            mayAuthenticate: mayAuthenticate,
            requestContext: requestContext
        )
    }

    func forwardStatuses() async throws -> [AirTTYForwardStatus] {
        try await forwardStatuses(serverID: nil)
    }
}

// MARK: - Maintenance Sub-Service (P1-00 §8 Q12)

/// 运维与诊断辅助服务（对应 `/v1/conn/{test,engine-options,keygen,deploy-key,cwd,agents}`）。
/// 注：`GET /v1/conn/agents` 无请求体（`agents.request.json == null`），发现本机 SSH Agent socket 候选。
public protocol ConnectionMaintenanceService: Sendable {
    func engineOptions(target: AirTTYConnectionTarget) async throws -> AirTTYEngineOptions
    func test(
        _ target: AirTTYConnectionTarget,
        timeoutSeconds: Int?,
        interactive: Bool,
        credentialSource: (any AirTTYCredentialSource)?,
        requestContext: AirTTYConnectionRequestContext
    ) async throws -> AirTTYProbeReport
    func generateKey(
        comment: String,
        savePath: String?,
        overwrite: Bool
    ) async throws -> AirTTYGeneratedKeyPair
    func deployKey(
        _ target: AirTTYConnectionTarget,
        publicKey: String,
        interactive: Bool,
        credentialSource: (any AirTTYCredentialSource)?,
        requestContext: AirTTYConnectionRequestContext
    ) async throws -> AirTTYDeployKeyResult
    /// 按 `sessionID` 查询会话当前工作目录（已删除按 `serverId` 查询，P1-00 §8 Q12）。
    func cwd(sessionID: String) async throws -> String
    func agents() async throws -> [AirTTYAgentSocketCandidate]
}

public extension ConnectionMaintenanceService {
    func test(
        _ target: AirTTYConnectionTarget,
        timeoutSeconds: Int? = nil,
        interactive: Bool = true,
        credentialSource: (any AirTTYCredentialSource)? = nil,
        requestContext: AirTTYConnectionRequestContext
    ) async throws -> AirTTYProbeReport {
        try await test(
            target,
            timeoutSeconds: timeoutSeconds,
            interactive: interactive,
            credentialSource: credentialSource,
            requestContext: requestContext
        )
    }

    func generateKey(
        comment: String,
        savePath: String? = nil
    ) async throws -> AirTTYGeneratedKeyPair {
        try await generateKey(comment: comment, savePath: savePath, overwrite: false)
    }

    func deployKey(
        _ target: AirTTYConnectionTarget,
        publicKey: String,
        interactive: Bool = true,
        credentialSource: (any AirTTYCredentialSource)? = nil,
        requestContext: AirTTYConnectionRequestContext
    ) async throws -> AirTTYDeployKeyResult {
        try await deployKey(
            target,
            publicKey: publicKey,
            interactive: interactive,
            credentialSource: credentialSource,
            requestContext: requestContext
        )
    }
}

// MARK: - Stream Handles (P1-00 §4 & §8 Q5–Q8)

/// 重连期间终端输入队列的反馈。
public enum AirTTYPTYInputEvent: Equatable, Sendable {
    case queued(totalBytes: Int)
    case flushed(bytes: Int)
    case discarded(bytes: Int)
    case queueFull(rejectedBytes: Int)
}

/// 交互式 PTY 会话句柄（P1-00 §4 & §8 Q5）。
public protocol PTYHandle: Sendable {
    var sessionID: String { get }
    /// 客户端每次附着时生成的标识。
    var clientInstanceID: String { get }
    /// 托管持久化 PTY 会话 ID（非持久化会话可为 `nil`）。
    var ptySessionID: String? { get }
    /// 本次 `openPTY` 是否成功续连既有托管会话。
    var resumed: Bool { get }
    /// Lazy raw-byte projection of the handle's L1 buffer; mutually exclusive with ordered event consumption (§2).
    var output: AsyncStream<Data> { get }
    /// P1 direct-caller input queue feedback stream; attachment consumes host `inputDropped` via the ordered stream instead (§2).
    var inputEvents: AsyncStream<AirTTYPTYInputEvent> { get }
    var route: AirTTYRoute { get }
    func write(_ data: Data) async throws
    func resize(_ size: TerminalSize) async throws
    /// 仅断开当前附着并保留远端 PTY 会话，返回最终 `resumeOffset`。
    func detach() async -> UInt64
    /// 等待远端退出并返回退出码。本地 close 或 detach 主动中断等待时返回 `nil`。
    func waitExit() async throws -> Int32?
    func close() async
}

/// 单次命令执行会话句柄（P1-00 §8 Q6–Q8 冻结）。
public protocol ExecHandle: Sendable {
    var sessionID: String { get }
    var stdout: AsyncStream<Data> { get }
    var stderr: AsyncStream<Data> { get }
    var route: AirTTYRoute { get }
    /// Returns the remote exit code or throws a structured error for a stream failure.
    func waitExit() async throws -> Int32
    func close() async
}

/// SFTP 裸双向字节流句柄（P1-00 §7 #10 & §8 Q6–Q8 冻结；`close()` 必须立即唤醒挂起的 `read`）。
public protocol SFTPHandle: Sendable {
    var sessionID: String { get }
    var route: AirTTYRoute { get }
    func read(maxBytes: Int) async throws -> Data
    func write(_ data: Data) async throws
    func close() async
}

/// 主机监控流句柄（P1-00 §8 Q6–Q8 冻结，支持动态切换 `detail` / `basic`）。
public protocol MonitorHandle: Sendable {
    var sessionID: String { get }
    /// Delivers metrics lines, then ends on close or throws the connection error (Q43).
    var lines: AsyncThrowingStream<String, any Error> { get }
    var route: AirTTYRoute { get }
    func setDetailActive(_ active: Bool) async throws
    func close() async
}

// MARK: - Trust & Preferences Sub-Services

/// 主机公钥信任库服务（对应 `/v1/conn/trust`，P1-00 §7 #12 & §8 Q14）。
public protocol TrustService: Sendable {
    func list() async throws -> [AirTTYTrustEntry]
    func accept(host: String, port: Int, publicKey: String, replace: Bool) async throws
    func reset(target: AirTTYConnectionTarget) async throws
    func remove(id: String) async throws
}

/// TUN 绕过偏好设置服务（对应 `/v1/conn/preferences`，P1-00 §3, §7 #4 & §8 Q20）。
public protocol ConnectionPreferencesService: Sendable {
    func get() async throws -> AirTTYConnectionPreferences
    func update(_ preferences: AirTTYConnectionPreferences) async throws
}
