import Foundation

// MARK: - SSE Event Wire Types (P1-00 §7 #11 & §8 Q3/Q5/Q9)

/// `GET /v1/conn/events` 的 SSE `event:` 类型（Q38、Q51）。
public enum AirTTYSSEEventType: String, Codable, CaseIterable, Hashable, Sendable, Equatable {
    case prompt
    case route
    case state
    case promptClosed
    case authResult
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
