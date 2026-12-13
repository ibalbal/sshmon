import Foundation

// MARK: - Frozen Protocol Constants (P1-00 §7 & §8 / mesh/conn/wire.go)

/// 连接层二进制/文本流帧与 SSE 常量（与 `mesh/conn/wire.go` 及 `interfaces.go` 一一对应）。
public enum AirTTYConnectionWireConstants {
    public static let execFrameStdout: UInt8 = 1
    public static let execFrameStderr: UInt8 = 2
    public static let execFrameExit: UInt8 = 3
    public static let execFrameRoute: UInt8 = 4
    public static let ptyFrameDetach: UInt8 = 9

    public static let ptyControlTypeRoute = "route"
    public static let ptyControlTypeSession = "session"
    public static let ptyControlTypeReplayBoundary = "replayBoundary"
    public static let ptyControlTypeOutputGeneration = "outputGeneration"
    public static let ptyControlTypeAckShellGeneration = "ackShellGeneration"
    public static let ptyControlTypeCloseDenied = "closeDenied"
    public static let ptyCloseRequestIDMaxBytes = 64
    public static let monitorLinePrefix = "SM2\t"
    public static let monitorKindRoute = "route"
    public static let monitorKindError = "error"

    public static let defaultPromptTimeoutSeconds = 120
    public static let promptSubscriberBuffer = 64
    public static let sseReplayCapacity = 256
    public static let routeRTTRefreshIntervalSeconds = 10

    public static let execDefaultTimeoutSeconds = 60
    public static let execMaxTimeoutSeconds = 600
    public static let maxScriptBytes = 256 * 1024
    public static let ptyOutputBufferChunks = 256
}

// MARK: - Ticket & Stream Wire Types (P1-00 §7 #7/#8/#10 & §8 Q2/Q5–Q8)

/// `POST /v1/conn/ticket` 与 `GET /v1/conn/stream/{kind}?ticket=` 支持的流类型。
/// 端口转发不走 ticket（改走 `/v1/conn/forwards/{status,sync}`）。
public enum AirTTYStreamKind: String, Codable, CaseIterable, Hashable, Sendable, Equatable {
    case pty
    case exec
    case sftp
    case monitor
}

/// PTY 续接附着意图（对应 Go `conn.PTYAttachIntent`，P2-00 §2 条款 5）。
public enum AirTTYPTYAttachIntent: String, Codable, CaseIterable, Hashable, Sendable, Equatable {
    case observe
    case auto
}

/// PTY 持久化会话续连参数（对应 Go `conn.PTYResumeOptions`，P1-00 §8 Q5 / P2-00 §2 条款 5）。
public struct AirTTYPTYResume: Codable, Hashable, Sendable, Equatable {
    public var ptySessionID: String
    public var resumeOffset: UInt64
    public var attachIntent: AirTTYPTYAttachIntent
    public var controlLease: String?

    public init(
        ptySessionID: String,
        resumeOffset: UInt64,
        attachIntent: AirTTYPTYAttachIntent = .observe,
        controlLease: String? = nil
    ) {
        self.ptySessionID = ptySessionID
        self.resumeOffset = resumeOffset
        self.attachIntent = attachIntent
        self.controlLease = controlLease
    }

    private enum CodingKeys: String, CodingKey {
        case ptySessionID = "ptySessionId"
        case resumeOffset
        case attachIntent
        case controlLease
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        ptySessionID = try fields.decode(String.self, forKey: .ptySessionID)
        resumeOffset = try fields.decode(UInt64.self, forKey: .resumeOffset)
        attachIntent = try fields.decode(AirTTYPTYAttachIntent.self, forKey: .attachIntent)
        if let lease = try fields.decodeIfPresent(String.self, forKey: .controlLease) {
            guard !lease.isEmpty, attachIntent == .auto else {
                throw DecodingError.dataCorruptedError(
                    forKey: .controlLease, in: fields,
                    debugDescription: "PTY controlLease requires attachIntent=auto and a non-empty value"
                )
            }
            controlLease = lease
        } else {
            controlLease = nil
        }
    }
}

/// PTY ticket 附加参数（对应 Go `conn.PTYTicketOptions`）。
public struct AirTTYPTYTicketOptions: Codable, Hashable, Sendable, Equatable {
    public var cols: Int
    public var rows: Int
    public var term: String
    public var name: String?
    public var labels: [String: String]?
    public var resume: AirTTYPTYResume?

    public init(
        cols: Int, rows: Int, term: String, name: String? = nil,
        labels: [String: String] = [:], resume: AirTTYPTYResume? = nil
    ) {
        self.cols = cols
        self.rows = rows
        self.term = term
        self.name = name
        self.labels = labels.isEmpty ? nil : labels
        self.resume = resume
    }
}

/// Exec ticket 附加参数（对应 Go `conn.ExecTicketOptions`）。
public struct AirTTYExecTicketOptions: Codable, Hashable, Sendable, Equatable {
    public var command: String
    public var timeoutSeconds: Int?

    public init(command: String, timeoutSeconds: Int? = nil) {
        self.command = command
        self.timeoutSeconds = timeoutSeconds
    }
}

/// 主机监控流启动与 ticket 附加参数（对应 Go `conn.MonitorTicketOptions`，P1-00 §8 Q6–Q8）。
public struct AirTTYMonitorOptions: Codable, Hashable, Sendable, Equatable {
    public var script: String?
    public var basicScript: String?
    public var slowScript: String?
    public var detailInitiallyActive: Bool

    public init(
        script: String? = nil,
        basicScript: String? = nil,
        slowScript: String? = nil,
        detailInitiallyActive: Bool = false
    ) {
        self.script = script
        self.basicScript = basicScript
        self.slowScript = slowScript
        self.detailInitiallyActive = detailInitiallyActive
    }
}

/// `POST /v1/conn/ticket` 请求体（对应 Go `conn.TicketRequest`）。
public struct AirTTYTicketRequest: Codable, Hashable, Sendable, Equatable {
    public var target: AirTTYTarget
    public var kind: AirTTYStreamKind
    public var pty: AirTTYPTYTicketOptions?
    public var exec: AirTTYExecTicketOptions?
    public var monitor: AirTTYMonitorOptions?
    /// 默认 `nil`（服务端按 `true` 处理）；`false` 时禁止触发交互提示并快速失败（P1-00 §8 Q2）。
    public var interactive: Bool?

    public init(
        target: AirTTYTarget,
        kind: AirTTYStreamKind,
        pty: AirTTYPTYTicketOptions? = nil,
        exec: AirTTYExecTicketOptions? = nil,
        monitor: AirTTYMonitorOptions? = nil,
        interactive: Bool? = nil
    ) {
        self.target = target
        self.kind = kind
        self.pty = pty
        self.exec = exec
        self.monitor = monitor
        self.interactive = interactive
    }
}

/// `POST /v1/conn/ticket` 响应体（对应 Go `conn.TicketResponse`）。
public struct AirTTYTicketResponse: Codable, Hashable, Sendable, Equatable {
    public var ticket: String
    public var sessionID: String
    public var expiresAt: Date
    public var plan: AirTTYRoutePlan

    public init(ticket: String, sessionID: String, expiresAt: Date, plan: AirTTYRoutePlan) {
        self.ticket = ticket
        self.sessionID = sessionID
        self.expiresAt = expiresAt
        self.plan = plan
    }

    private enum CodingKeys: String, CodingKey {
        case ticket
        case sessionID = "sessionId"
        case expiresAt, plan
    }
}

/// `GET /v1/conn/stream/{kind}?ticket=` path/query 参数快照（对应 Go `conn.StreamParameters`）。
public struct AirTTYStreamParameters: Codable, Hashable, Sendable, Equatable {
    public var kind: AirTTYStreamKind
    public var ticket: String

    public init(kind: AirTTYStreamKind, ticket: String) {
        self.kind = kind
        self.ticket = ticket
    }
}

/// Exec 退出帧（type=3）JSON payload（对应 Go `conn.ExecExitPayload`）。
public struct AirTTYExecExitPayload: Codable, Hashable, Sendable, Equatable {
    public let exitCode: Int?
    public let error: AirTTYConnError?

    public init(exitCode: Int, error: AirTTYConnError? = nil) {
        self.exitCode = exitCode
        self.error = error
    }

    public init(error: AirTTYConnError) {
        exitCode = nil
        self.error = error
    }

    private enum CodingKeys: String, CodingKey { case exitCode, error }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        exitCode = try fields.decodeIfPresent(Int.self, forKey: .exitCode)
        error = try fields.decodeIfPresent(AirTTYConnError.self, forKey: .error)
        guard exitCode != nil || error != nil else {
            throw DecodingError.dataCorruptedError(
                forKey: .exitCode, in: fields, debugDescription: "Expected an exec exit code or error"
            )
        }
    }
}

/// PTY 控制帧（type=8）路由通知 JSON payload（对应 Go `conn.PTYRouteControlMessage`）。
public struct AirTTYPTYRouteControlMessage: Codable, Hashable, Sendable, Equatable {
    public var type: String
    public var route: AirTTYRoute

    public init(type: String = AirTTYConnectionWireConstants.ptyControlTypeRoute, route: AirTTYRoute) {
        self.type = type
        self.route = route
    }
}

/// PTY 控制帧（type=8）会话元数据 JSON payload（对应 Go `conn.PTYSessionControlMessage`，P1-00 §9 Q21 / P2-00 §2、§8.1）。
public struct AirTTYPTYSessionControlMessage: Codable, Hashable, Sendable, Equatable {
    public var type: String
    public var ptySessionId: String?
    public var resumed: Bool
    public var replayFrom: UInt64
    public var replayUntil: UInt64
    public var shellGeneration: UInt64
    public var control: AirTTYPTYControlState
    public var accessScope: AirTTYAttachAccessScope?

    public init(
        type: String = AirTTYConnectionWireConstants.ptyControlTypeSession,
        ptySessionId: String? = nil,
        resumed: Bool,
        replayFrom: UInt64,
        replayUntil: UInt64,
        shellGeneration: UInt64,
        control: AirTTYPTYControlState,
        accessScope: AirTTYAttachAccessScope? = nil
    ) {
        self.type = type
        self.ptySessionId = ptySessionId
        self.resumed = resumed
        self.replayFrom = replayFrom
        self.replayUntil = replayUntil
        self.shellGeneration = shellGeneration
        self.control = control
        self.accessScope = accessScope
    }
}

/// Monitor 行流（`SM2\t<json>\n`）路由通知 JSON payload（对应 Go `conn.MonitorRouteMessage`）。
public struct AirTTYMonitorRouteMessage: Codable, Hashable, Sendable, Equatable {
    public var kind: String
    public var route: AirTTYRoute

    public init(kind: String = AirTTYConnectionWireConstants.monitorKindRoute, route: AirTTYRoute) {
        self.kind = kind
        self.route = route
    }
}

/// Wire envelope for the error thrown by the monitor stream (Q43).
struct AirTTYMonitorFailure: Codable, Sendable {
    let kind: String
    let error: AirTTYConnError
}

// MARK: - SSE Event Wire Types (P1-00 §7 #11 & §8 Q3/Q5/Q9)

/// `GET /v1/conn/events` 的 SSE `event:` 类型（Q38、Q51）。
public enum AirTTYSSEEventType: String, Codable, CaseIterable, Hashable, Sendable, Equatable {
    case prompt
    case route
    case state
    case promptClosed
    case snapshot
    case snapshotEnd
    case daemonStatus
    case ptySession
    case ptySessionRemoved
}

/// 会话生命周期阶段（对应 Go `conn.SessionState` 5 种冻结枚举值）。
public enum AirTTYSessionPhase: String, Codable, CaseIterable, Hashable, Sendable, Equatable {
    case connecting
    case connected
    case reconnecting
    case failed
    case closed
}

/// 会话生命周期状态快照，由 `ConnectionEventStore` 发布。
public struct AirTTYSessionState: Codable, Hashable, Sendable, Equatable {
    public var phase: AirTTYSessionPhase
    public var error: AirTTYConnError?
    /// `reconnecting` 阶段的重试次数（从 1 开始）。
    public var attempt: Int?
    /// `reconnecting` 阶段距离下次重试的秒数。
    public var retryInSeconds: Int?
    /// `closed` 阶段远端进程退出码（`0` 表示正常结束不重连）。
    public var exitCode: Int?

    public init(
        phase: AirTTYSessionPhase,
        error: AirTTYConnError? = nil,
        attempt: Int? = nil,
        retryInSeconds: Int? = nil,
        exitCode: Int? = nil
    ) {
        self.phase = phase
        self.error = error
        self.attempt = attempt
        self.retryInSeconds = retryInSeconds
        self.exitCode = exitCode
    }

    public static let connecting = AirTTYSessionState(phase: .connecting)
    public static let connected = AirTTYSessionState(phase: .connected)

    public static func reconnecting(
        attempt: Int? = nil,
        retryInSeconds: Int? = nil,
        error: AirTTYConnError? = nil
    ) -> AirTTYSessionState {
        AirTTYSessionState(phase: .reconnecting, error: error, attempt: attempt, retryInSeconds: retryInSeconds)
    }

    public static func failed(error: AirTTYConnError? = nil) -> AirTTYSessionState {
        AirTTYSessionState(phase: .failed, error: error)
    }

    public static func closed(exitCode: Int? = nil, error: AirTTYConnError? = nil) -> AirTTYSessionState {
        AirTTYSessionState(phase: .closed, error: error, exitCode: exitCode)
    }

    private enum CodingKeys: String, CodingKey {
        case phase = "state"
        case error, attempt, retryInSeconds, exitCode
    }
}

/// SSE `event: route` 的 `data` JSON（对应 Go `conn.RouteEvent`）。
public struct AirTTYRouteEvent: Codable, Hashable, Sendable, Equatable {
    public var sessionID: String
    public var route: AirTTYRoute

    public init(sessionID: String, route: AirTTYRoute) {
        self.sessionID = sessionID
        self.route = route
    }

    private enum CodingKeys: String, CodingKey {
        case sessionID = "sessionId"
        case route
    }
}

/// SSE `event: state` 的 `data` JSON（对应 Go `conn.StateEvent`）。
public struct AirTTYStateEvent: Codable, Hashable, Sendable, Equatable {
    public var sessionID: String
    public var state: AirTTYSessionPhase
    public var error: AirTTYConnError?
    public var attempt: Int?
    public var retryInSeconds: Int?
    public var exitCode: Int?

    public init(
        sessionID: String,
        state: AirTTYSessionPhase,
        error: AirTTYConnError? = nil,
        attempt: Int? = nil,
        retryInSeconds: Int? = nil,
        exitCode: Int? = nil
    ) {
        self.sessionID = sessionID
        self.state = state
        self.error = error
        self.attempt = attempt
        self.retryInSeconds = retryInSeconds
        self.exitCode = exitCode
    }

    /// 转换为 `ConnectionEventStore` 使用的会话状态。
    public var sessionState: AirTTYSessionState {
        AirTTYSessionState(
            phase: state,
            error: error,
            attempt: attempt,
            retryInSeconds: retryInSeconds,
            exitCode: exitCode
        )
    }

    private enum CodingKeys: String, CodingKey {
        case sessionID = "sessionId"
        case state, error, attempt, retryInSeconds, exitCode
    }
}

/// 待答提示关闭原因（对应 Go `conn.PromptClosedReason`，P1-00 §8 Q3）。
public enum AirTTYPromptClosedReason: String, Codable, CaseIterable, Hashable, Sendable, Equatable {
    case answered
    case timedOut
    case cancelled
}

/// SSE `event: promptClosed` 的 `data` JSON（对应 Go `conn.PromptClosedEvent`，P1-00 §8 Q3）。
public struct AirTTYPromptClosedEvent: Codable, Hashable, Sendable, Equatable {
    public var promptID: String
    public var sessionID: String
    public var reason: AirTTYPromptClosedReason

    public init(promptID: String, sessionID: String, reason: AirTTYPromptClosedReason) {
        self.promptID = promptID
        self.sessionID = sessionID
        self.reason = reason
    }

    private enum CodingKeys: String, CodingKey {
        case promptID = "promptId"
        case sessionID = "sessionId"
        case reason
    }
}

// MARK: - Trust & Environment Wire Types (P1-00 §7 #12/#13)

/// `POST /v1/conn/trust` 请求体（对应 Go `conn.TrustAcceptRequest`）。
public struct AirTTYTrustAcceptRequest: Codable, Hashable, Sendable, Equatable {
    public var host: String
    public var port: Int
    public var publicKey: String
    public var replace: Bool

    public init(host: String, port: Int, publicKey: String, replace: Bool) {
        self.host = host
        self.port = port
        self.publicKey = publicKey
        self.replace = replace
    }
}

/// `DELETE /v1/conn/trust` 请求体。
public struct AirTTYTrustDeleteRequest: Codable, Hashable, Sendable, Equatable {
    public var target: AirTTYTarget

    public init(target: AirTTYTarget) {
        self.target = target
    }
}

/// `POST /v1/conn/environment` 请求体（对应 Go `conn.EnvironmentRequest`）。
public struct AirTTYEnvironmentRequest: Codable, Hashable, Sendable, Equatable {
    public var event: AirTTYEnvironmentEvent

    public init(event: AirTTYEnvironmentEvent) {
        self.event = event
    }
}
