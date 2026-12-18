import Foundation

// MARK: - Migrated `/v1/conn/*` Operational Route Wire Types (P1-00 §7 #7/#13 & §8 Q2/Q4/Q12/Q13)

/// `GET /v1/conn/forwards/status?serverId=` query 参数快照。
public struct AirTTYForwardsStatusQuery: Codable, Hashable, Sendable, Equatable {
    public var serverID: String?

    public init(serverID: String? = nil) {
        self.serverID = serverID
    }

    private enum CodingKeys: String, CodingKey {
        case serverID = "serverId"
    }
}

/// `GET /v1/conn/forwards/status` 响应体。
public struct AirTTYForwardsStatusResponse: Codable, Hashable, Sendable, Equatable {
    public var ok: Bool
    public var serverID: String
    public var statuses: [AirTTYForwardStatus]

    public init(ok: Bool, serverID: String, statuses: [AirTTYForwardStatus]) {
        self.ok = ok
        self.serverID = serverID
        self.statuses = statuses
    }

    private enum CodingKeys: String, CodingKey {
        case ok
        case serverID = "serverId"
        case statuses
    }
}

/// `POST /v1/conn/forwards/sync` 请求体。
public struct AirTTYForwardsSyncRequest: Codable, Hashable, Sendable, Equatable {
    public var serverID: String
    public var target: AirTTYConnectionTarget?
    public var rules: [ForwardSpec]
    public var sessionID: String?
    public var interactive: Bool?
    public var requestID: String?
    public var quickConnectActionID: String?

    public init(
        serverID: String,
        target: AirTTYConnectionTarget? = nil,
        rules: [ForwardSpec],
        sessionID: String? = nil,
        interactive: Bool? = nil,
        requestID: String? = nil,
        quickConnectActionID: String? = nil
    ) {
        self.serverID = serverID
        self.target = target
        self.rules = rules
        self.sessionID = sessionID
        self.interactive = interactive
        self.requestID = requestID
        self.quickConnectActionID = quickConnectActionID
    }

    private enum CodingKeys: String, CodingKey {
        case serverID = "serverId"
        case target, rules
        case sessionID = "sessionId"
        case interactive
        case requestID = "requestId"
        case quickConnectActionID = "quickConnectActionId"
    }
}

/// `POST /v1/conn/forwards/sync` 响应体。
public struct AirTTYForwardsSyncResponse: Codable, Hashable, Sendable, Equatable {
    public var ok: Bool
    public var serverID: String
    public var statuses: [AirTTYForwardStatus]
    public var error: String

    public init(
        ok: Bool, serverID: String, statuses: [AirTTYForwardStatus], error: String = ""
    ) {
        self.ok = ok
        self.serverID = serverID
        self.statuses = statuses
        self.error = error
    }

    private enum CodingKeys: String, CodingKey {
        case ok
        case serverID = "serverId"
        case statuses, error
    }
}

/// `POST /v1/conn/sessions/{sessionId}/close` 响应体。
public struct AirTTYSessionCloseResponse: Codable, Hashable, Sendable, Equatable {
    public var ok: Bool
    public var closed: Bool

    public init(ok: Bool, closed: Bool) {
        self.ok = ok
        self.closed = closed
    }
}

/// `POST /v1/conn/servers/{serverId}/evict` 响应体（对应 Go `conn.EvictResponse`，P1-00 §8 Q13）。
public struct AirTTYEvictResponse: Codable, Hashable, Sendable, Equatable {
    public var ok: Bool
    public var serverID: String
    public var evicted: Int

    public init(ok: Bool, serverID: String, evicted: Int) {
        self.ok = ok
        self.serverID = serverID
        self.evicted = evicted
    }

    private enum CodingKeys: String, CodingKey {
        case ok
        case serverID = "serverId"
        case evicted
    }
}

/// `POST /v1/conn/test` 请求体。
public struct AirTTYTestRequest: Codable, Hashable, Sendable, Equatable {
    public var target: AirTTYConnectionTarget
    public var sessionID: String?
    public var timeoutSeconds: Int?
    public var interactive: Bool?
    public var requestID: String?
    public var quickConnectActionID: String?

    public init(
        target: AirTTYConnectionTarget,
        sessionID: String? = nil,
        timeoutSeconds: Int? = nil,
        interactive: Bool? = nil,
        requestID: String? = nil,
        quickConnectActionID: String? = nil
    ) {
        self.target = target
        self.sessionID = sessionID
        self.timeoutSeconds = timeoutSeconds
        self.interactive = interactive
        self.requestID = requestID
        self.quickConnectActionID = quickConnectActionID
    }

    private enum CodingKeys: String, CodingKey {
        case target
        case sessionID = "sessionId"
        case timeoutSeconds, interactive
        case requestID = "requestId"
        case quickConnectActionID = "quickConnectActionId"
    }
}

/// 连接探测单阶段明细（对应 Go `sshcore.ProbeStage`）。
public struct AirTTYProbeStage: Codable, Hashable, Sendable, Equatable {
    public var name: String
    public var label: String
    public var status: String
    public var durationMs: Int64
    public var detail: String

    public init(name: String, label: String, status: String, durationMs: Int64, detail: String) {
        self.name = name
        self.label = label
        self.status = status
        self.durationMs = durationMs
        self.detail = detail
    }
}

/// `POST /v1/conn/test` 响应体（对应 Go `conn.TestResponse`）。
public struct AirTTYProbeReport: Codable, Hashable, Sendable, Equatable {
    public var ok: Bool
    public var tcpConnectMs: Int64
    public var jumpConnectMs: Int64
    public var sshHandshakeMs: Int64
    public var totalMs: Int64
    public var serverVersion: String
    public var hostKeyAlgorithm: String
    public var hostKeyFingerprint: String
    public var availableAuthMethods: [String]
    public var authenticated: Bool
    public var remoteSystemSummary: String
    public var failedStage: String
    public var error: String
    public var stages: [AirTTYProbeStage]
    public var engine: AirTTYEngine?
    public var engineReasons: [AirTTYEngineReason]
    public var route: AirTTYRoute?

    public init(
        ok: Bool,
        tcpConnectMs: Int64,
        jumpConnectMs: Int64,
        sshHandshakeMs: Int64,
        totalMs: Int64,
        serverVersion: String,
        hostKeyAlgorithm: String,
        hostKeyFingerprint: String,
        availableAuthMethods: [String],
        authenticated: Bool,
        remoteSystemSummary: String,
        failedStage: String,
        error: String,
        stages: [AirTTYProbeStage],
        engine: AirTTYEngine? = nil,
        engineReasons: [AirTTYEngineReason] = [],
        route: AirTTYRoute? = nil
    ) {
        self.ok = ok
        self.tcpConnectMs = tcpConnectMs
        self.jumpConnectMs = jumpConnectMs
        self.sshHandshakeMs = sshHandshakeMs
        self.totalMs = totalMs
        self.serverVersion = serverVersion
        self.hostKeyAlgorithm = hostKeyAlgorithm
        self.hostKeyFingerprint = hostKeyFingerprint
        self.availableAuthMethods = availableAuthMethods
        self.authenticated = authenticated
        self.remoteSystemSummary = remoteSystemSummary
        self.failedStage = failedStage
        self.error = error
        self.stages = stages
        self.engine = engine
        self.engineReasons = engineReasons
        self.route = route
    }
}

/// `POST /v1/conn/keygen` 请求体。
public struct AirTTYKeygenRequest: Codable, Hashable, Sendable, Equatable {
    public var comment: String
    public var savePath: String?
    public var overwrite: Bool?

    public init(comment: String, savePath: String? = nil, overwrite: Bool? = nil) {
        self.comment = comment
        self.savePath = savePath
        self.overwrite = overwrite
    }
}

/// `POST /v1/conn/keygen` 响应体（对应 Go `sshcore.GeneratedKeyPair`）。
public struct AirTTYGeneratedKeyPair: Codable, Hashable, Sendable, Equatable {
    public var publicKey: String
    public var privateKeyPEM: String
    public var privateKeyPath: String
    public var publicKeyPath: String
    public var fingerprint: String
    public var comment: String

    public init(
        publicKey: String,
        privateKeyPEM: String,
        privateKeyPath: String,
        publicKeyPath: String,
        fingerprint: String,
        comment: String
    ) {
        self.publicKey = publicKey
        self.privateKeyPEM = privateKeyPEM
        self.privateKeyPath = privateKeyPath
        self.publicKeyPath = publicKeyPath
        self.fingerprint = fingerprint
        self.comment = comment
    }
}

/// `POST /v1/conn/deploy-key` 请求体。
public struct AirTTYDeployKeyRequest: Codable, Hashable, Sendable, Equatable {
    public var target: AirTTYConnectionTarget
    public var publicKey: String
    public var sessionID: String?
    public var interactive: Bool?
    public var requestID: String?
    public var quickConnectActionID: String?

    public init(
        target: AirTTYConnectionTarget,
        publicKey: String,
        sessionID: String? = nil,
        interactive: Bool? = nil,
        requestID: String? = nil,
        quickConnectActionID: String? = nil
    ) {
        self.target = target
        self.publicKey = publicKey
        self.sessionID = sessionID
        self.interactive = interactive
        self.requestID = requestID
        self.quickConnectActionID = quickConnectActionID
    }

    private enum CodingKeys: String, CodingKey {
        case target, publicKey
        case sessionID = "sessionId"
        case interactive
        case requestID = "requestId"
        case quickConnectActionID = "quickConnectActionId"
    }
}

/// `POST /v1/conn/deploy-key` 响应体（对应 Go `sshcore.DeployKeyResult`）。
public struct AirTTYDeployKeyResult: Codable, Hashable, Sendable, Equatable {
    public var ok: Bool
    public var alreadyInstalled: Bool
    public var fingerprint: String
    public var message: String

    public init(
        ok: Bool, alreadyInstalled: Bool, fingerprint: String, message: String
    ) {
        self.ok = ok
        self.alreadyInstalled = alreadyInstalled
        self.fingerprint = fingerprint
        self.message = message
    }
}

/// `POST /v1/conn/cwd` 请求体（P1-00 §8 Q12：改为按 `sessionId`，删除 `serverId`）。
public struct AirTTYCWDRequest: Codable, Hashable, Sendable, Equatable {
    public var sessionID: String

    public init(sessionID: String) {
        self.sessionID = sessionID
    }

    private enum CodingKeys: String, CodingKey {
        case sessionID = "sessionId"
    }
}

/// `POST /v1/conn/cwd` 响应体（P1-00 §8 Q12：改为按 `sessionId`，删除 `serverId`）。
public struct AirTTYCWDResponse: Codable, Hashable, Sendable, Equatable {
    public var ok: Bool
    public var sessionID: String
    public var cwd: String
    public var error: String

    public init(ok: Bool, sessionID: String, cwd: String, error: String = "") {
        self.ok = ok
        self.sessionID = sessionID
        self.cwd = cwd
        self.error = error
    }

    private enum CodingKeys: String, CodingKey {
        case ok
        case sessionID = "sessionId"
        case cwd, error
    }
}

/// 已发现的 SSH Agent socket 候选（对应 Go `sshcore.AgentSocketCandidate`）。
public struct AirTTYAgentSocketCandidate: Codable, Hashable, Sendable, Equatable {
    public var kind: String
    public var path: String

    public init(kind: String, path: String) {
        self.kind = kind
        self.path = path
    }
}

/// `GET /v1/conn/agents` 响应体。
public struct AirTTYAgentsResponse: Codable, Hashable, Sendable, Equatable {
    public var ok: Bool
    public var agents: [AirTTYAgentSocketCandidate]

    public init(ok: Bool, agents: [AirTTYAgentSocketCandidate]) {
        self.ok = ok
        self.agents = agents
    }
}
