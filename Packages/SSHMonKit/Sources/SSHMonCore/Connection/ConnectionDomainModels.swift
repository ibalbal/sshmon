import Foundation

// MARK: - Prompt & Environment Models (P1-00 §2, §3, §7 #9 & §8 Q3)

/// 认证与主机信任交互提示类型（对应 Go `sshcore.PromptItem.Kind`，含 §8 Q3 新增 `challenge`）。
public enum AirTTYPromptKind: String, Codable, CaseIterable, Hashable, Sendable, Equatable {
    case hostKeyUnknown
    case hostKeyChanged
    case password
    case passphrase
    case oneTimeCode
    case challenge
    case externalSign
}

/// `challenge`（keyboard-interactive）提示中的单个问题（对应 Go `sshcore.PromptQuestion`）。
public struct AirTTYPromptQuestion: Codable, Hashable, Sendable, Equatable {
    public var text: String
    public var echo: Bool

    public init(text: String, echo: Bool = false) {
        self.text = text
        self.echo = echo
    }
}

/// 服务端推送的交互式认证/签名提示（对应 Go `sshcore.PromptItem`，必带 `sessionId`）。
public struct AirTTYPrompt: Codable, Hashable, Sendable, Equatable, Identifiable {
    public var promptID: String
    public var sessionID: String
    public var kind: AirTTYPromptKind
    public var host: String
    public var port: Int
    public var username: String
    public var keyRef: String?
    public var algorithm: String
    public var fingerprint: String
    public var title: String
    public var instruction: String
    public var promptText: String
    public var echo: Bool
    public var serverID: String?
    /// `nil` 表示目标主机；非空 `n` 表示 `jumpChain` 下标。
    public var jumpHop: Int?
    /// OpenSSH `authorized_keys` 文本编码的公钥（主机密钥提示时填写）。
    public var publicKey: String?
    /// 仅 `hostKeyChanged` 填写：旧主机公钥算法。
    public var previousAlgorithm: String?
    /// 仅 `hostKeyChanged` 填写：旧主机公钥指纹。
    public var previousFingerprint: String?
    /// 仅 `challenge` 填写：多问题 keyboard-interactive 列表。
    public var questions: [AirTTYPromptQuestion]?
    /// 仅 `externalSign` 填写：结构化 RFC 4252 §7 签名请求（P2-11-interface B.9-2）。
    public var signRequest: AirTTYExternalSignRequest?

    public var id: String { promptID }

    /// OpenSSH askpass uses a questionless challenge to notify the user that a
    /// security device is waiting. SSHCore only emits challenges with questions.
    public var requiresAnswer: Bool { kind != .challenge || questions?.isEmpty == false }


    public init(
        promptID: String,
        sessionID: String,
        kind: AirTTYPromptKind,
        host: String,
        port: Int,
        username: String,
        keyRef: String? = nil,
        algorithm: String = "",
        fingerprint: String = "",
        title: String,
        instruction: String = "",
        promptText: String = "",
        echo: Bool = false,
        serverID: String? = nil,
        jumpHop: Int? = nil,
        publicKey: String? = nil,
        previousAlgorithm: String? = nil,
        previousFingerprint: String? = nil,
        questions: [AirTTYPromptQuestion]? = nil,
        signRequest: AirTTYExternalSignRequest? = nil
    ) {
        self.promptID = promptID
        self.sessionID = sessionID
        self.kind = kind
        self.host = host
        self.port = port
        self.username = username
        self.keyRef = keyRef
        self.algorithm = algorithm
        self.fingerprint = fingerprint
        self.title = title
        self.instruction = instruction
        self.promptText = promptText
        self.echo = echo
        self.serverID = serverID
        self.jumpHop = jumpHop
        self.publicKey = publicKey
        self.previousAlgorithm = previousAlgorithm
        self.previousFingerprint = previousFingerprint
        self.questions = questions
        self.signRequest = signRequest
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        promptID = try c.decode(String.self, forKey: .promptID)
        sessionID = try c.decode(String.self, forKey: .sessionID)
        let decodedKind = try c.decode(AirTTYPromptKind.self, forKey: .kind)
        kind = decodedKind
        host = try c.decode(String.self, forKey: .host)
        port = try c.decode(Int.self, forKey: .port)
        username = try c.decode(String.self, forKey: .username)
        keyRef = try c.decodeIfPresent(String.self, forKey: .keyRef)
        algorithm = try c.decode(String.self, forKey: .algorithm)
        fingerprint = try c.decode(String.self, forKey: .fingerprint)
        title = try c.decode(String.self, forKey: .title)
        instruction = try c.decode(String.self, forKey: .instruction)
        echo = try c.decode(Bool.self, forKey: .echo)
        serverID = try c.decodeIfPresent(String.self, forKey: .serverID)
        jumpHop = try c.decodeIfPresent(Int.self, forKey: .jumpHop)
        publicKey = try c.decodeIfPresent(String.self, forKey: .publicKey)
        previousAlgorithm = try c.decodeIfPresent(String.self, forKey: .previousAlgorithm)
        previousFingerprint = try c.decodeIfPresent(String.self, forKey: .previousFingerprint)
        questions = try c.decodeIfPresent([AirTTYPromptQuestion].self, forKey: .questions)

        if decodedKind == .externalSign {
            if c.contains(.promptText) {
                throw DecodingError.dataCorruptedError(
                    forKey: .promptText,
                    in: c,
                    debugDescription: "externalSign prompt must not include promptText"
                )
            }
            let decodedSignReq = try c.decode(AirTTYExternalSignRequest.self, forKey: .signRequest)
            guard decodedSignReq.isValid else {
                throw DecodingError.dataCorruptedError(
                    forKey: .signRequest,
                    in: c,
                    debugDescription: "externalSign signRequest requires all 6 non-empty fields and valid base64 sessionIdentifier"
                )
            }
            promptText = ""
            signRequest = decodedSignReq
        } else {
            if c.contains(.signRequest) {
                throw DecodingError.dataCorruptedError(
                    forKey: .signRequest,
                    in: c,
                    debugDescription: "non-externalSign prompt must not include signRequest"
                )
            }
            promptText = try c.decode(String.self, forKey: .promptText)
            signRequest = nil
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(promptID, forKey: .promptID)
        try c.encode(sessionID, forKey: .sessionID)
        try c.encode(kind, forKey: .kind)
        try c.encode(host, forKey: .host)
        try c.encode(port, forKey: .port)
        try c.encode(username, forKey: .username)
        try c.encodeIfPresent(keyRef, forKey: .keyRef)
        try c.encode(algorithm, forKey: .algorithm)
        try c.encode(fingerprint, forKey: .fingerprint)
        try c.encode(title, forKey: .title)
        try c.encode(instruction, forKey: .instruction)
        if kind == .externalSign {
            guard let signRequest, signRequest.isValid else {
                throw EncodingError.invalidValue(
                    signRequest as Any,
                    EncodingError.Context(
                        codingPath: c.codingPath + [CodingKeys.signRequest],
                        debugDescription: "externalSign prompt requires a valid signRequest"
                    )
                )
            }
            try c.encode(echo, forKey: .echo)
            try c.encodeIfPresent(serverID, forKey: .serverID)
            try c.encodeIfPresent(jumpHop, forKey: .jumpHop)
            try c.encodeIfPresent(publicKey, forKey: .publicKey)
            try c.encodeIfPresent(previousAlgorithm, forKey: .previousAlgorithm)
            try c.encodeIfPresent(previousFingerprint, forKey: .previousFingerprint)
            try c.encodeIfPresent(questions, forKey: .questions)
            try c.encode(signRequest, forKey: .signRequest)
        } else {
            try c.encode(promptText, forKey: .promptText)
            try c.encode(echo, forKey: .echo)
            try c.encodeIfPresent(serverID, forKey: .serverID)
            try c.encodeIfPresent(jumpHop, forKey: .jumpHop)
            try c.encodeIfPresent(publicKey, forKey: .publicKey)
            try c.encodeIfPresent(previousAlgorithm, forKey: .previousAlgorithm)
            try c.encodeIfPresent(previousFingerprint, forKey: .previousFingerprint)
            try c.encodeIfPresent(questions, forKey: .questions)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case promptID = "promptId"
        case sessionID = "sessionId"
        case kind, host, port, username, keyRef
        case algorithm, fingerprint, title, instruction, promptText, echo
        case serverID = "serverId"
        case jumpHop, publicKey, previousAlgorithm, previousFingerprint, questions, signRequest
    }
}

/// 提示拒绝/取消原因（P1-00 §8 Q3：`""` 省略表示为 `nil`，取消为 `.cancelled`）。
public enum AirTTYPromptAnswerReason: String, Codable, CaseIterable, Hashable, Sendable, Equatable {
    case cancelled
}

/// 客户端对 `AirTTYPrompt` 的应答（对应 Go `conn.PromptRespondRequest` / `sshcore.PromptResponse`）。
/// 按 P1-00 §7 #9，HTTP 路径中的 `id` 为准，body 内 `promptId` 可省略。
public struct AirTTYPromptAnswer: Codable, Hashable, Sendable, Equatable {
    public var promptID: String?
    public var accepted: Bool
    public var secret: String?
    public var remember: Bool?
    /// `challenge` 提示的逐题回答列表（与 `questions` 一一对应）。
    public var answers: [String]?
    /// `accepted == false` 时的原因（省略或 `.cancelled`）。
    public var reason: AirTTYPromptAnswerReason?

    public init(
        promptID: String? = nil,
        accepted: Bool,
        secret: String? = nil,
        remember: Bool? = nil,
        answers: [String]? = nil,
        reason: AirTTYPromptAnswerReason? = nil
    ) {
        self.promptID = promptID
        self.accepted = accepted
        self.secret = secret
        self.remember = remember
        self.answers = answers
        self.reason = reason
    }

    private enum CodingKeys: String, CodingKey {
        case promptID = "promptId"
        case accepted, secret, remember, answers, reason
    }
}

/// 系统电源与网络环境变化事件（对应 `POST /v1/conn/environment`）。
public enum AirTTYEnvironmentEvent: String, Codable, CaseIterable, Hashable, Sendable, Equatable {
    case wake
    case sleep
    case networkChanged
}

// MARK: - Terminal Size, Forwards, Trust & Preferences

/// 终端字符网格尺寸。
public struct TerminalSize: Codable, Hashable, Sendable, Equatable {
    public var cols: Int
    public var rows: Int

    public init(cols: Int, rows: Int) {
        self.cols = cols
        self.rows = rows
    }
}

/// 端口转发规则类型（对应 `sshcore.ForwardKind*`）。
public enum AirTTYForwardKind: String, Codable, CaseIterable, Hashable, Sendable, Equatable {
    case local
    case remote
    case dynamicSOCKS5
    case localUnix
    case remoteUnix
}

/// 端口转发运行状态（对应 `sshcore.ForwardState*`）。
public enum AirTTYForwardState: String, Codable, CaseIterable, Hashable, Sendable, Equatable {
    case active
    case reconnecting
    case stopped
    case authRequired
    case error
}

/// 端口转发规格（对应 Go `sshcore.PortForwardRule`）。
public struct ForwardSpec: Codable, Hashable, Sendable, Equatable, Identifiable {
    public var id: String
    public var enabled: Bool
    public var label: String
    public var kind: AirTTYForwardKind
    public var bindHost: String
    public var bindPort: Int
    public var targetHost: String
    public var targetPort: Int
    public var bindSocketPath: String?
    public var targetSocketPath: String?

    public init(
        id: String,
        enabled: Bool = true,
        label: String = "",
        kind: AirTTYForwardKind,
        bindHost: String = "127.0.0.1",
        bindPort: Int = 0,
        targetHost: String = "",
        targetPort: Int = 0,
        bindSocketPath: String? = nil,
        targetSocketPath: String? = nil
    ) {
        self.id = id
        self.enabled = enabled
        self.label = label
        self.kind = kind
        self.bindHost = bindHost
        self.bindPort = bindPort
        self.targetHost = targetHost
        self.targetPort = targetPort
        self.bindSocketPath = bindSocketPath
        self.targetSocketPath = targetSocketPath
    }
}

extension ForwardSpec {
    public init(rule: SSHPortForwardRule) {
        let kind: AirTTYForwardKind = switch rule.kind {
        case .local: .local
        case .remote: .remote
        case .dynamicSOCKS5: .dynamicSOCKS5
        case .localUnix: .localUnix
        case .remoteUnix: .remoteUnix
        }
        self.init(
            id: rule.id.uuidString, enabled: rule.enabled, label: rule.label, kind: kind,
            bindHost: rule.bindHost, bindPort: rule.bindPort, targetHost: rule.targetHost, targetPort: rule.targetPort,
            bindSocketPath: rule.bindSocketPath.isEmpty ? nil : rule.bindSocketPath,
            targetSocketPath: rule.targetSocketPath.isEmpty ? nil : rule.targetSocketPath
        )
    }
}

/// 单条端口转发实时状态（对应 Go `sshcore.PortForwardStatus`）。
public struct AirTTYForwardStatus: Codable, Hashable, Sendable, Equatable {
    public var ruleID: String
    public var state: AirTTYForwardState
    public var boundAddress: String
    public var activeConnections: Int
    public var error: String

    public init(
        ruleID: String,
        state: AirTTYForwardState,
        boundAddress: String = "",
        activeConnections: Int = 0,
        error: String = ""
    ) {
        self.ruleID = ruleID
        self.state = state
        self.boundAddress = boundAddress
        self.activeConnections = activeConnections
        self.error = error
    }

    private enum CodingKeys: String, CodingKey {
        case ruleID = "ruleId"
        case state, boundAddress, activeConnections, error
    }
}

/// 主机密钥校验结果（P1-00 §7 #12：新增 `revoked`）。
public enum AirTTYTrustResult: String, Codable, CaseIterable, Hashable, Sendable, Equatable {
    case known
    case unknown
    case changed
    case revoked
}

/// 主机信任条目来源（`user` 来自 `~/.ssh/known_hosts`，只读不可 Reset）。
public enum AirTTYTrustSource: String, Codable, CaseIterable, Hashable, Sendable, Equatable {
    case app
    case user
}

/// 主机公钥信任库条目（对应 `GET /v1/conn/trust`，P1-00 §7 #12 & §8 Q14）。
/// `hashed` 对应 Go `json:"hashed,omitempty"`：为 `false` 时省略编码，解码缺省为 `false`。
public struct AirTTYTrustEntry: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var host: String
    public var port: Int
    public var algorithm: String
    public var fingerprintSHA256: String
    public var publicKey: String
    public var source: AirTTYTrustSource
    public var addedAt: Date
    /// 跳板链或 Mesh 对端作用域说明（仅展示用，P1-00 §8 Q14）。
    public var scope: String?
    /// 是否为 OpenSSH 哈希主机名条目（只列出、不可删，此时 `host` 为 `"(hashed)"`）。
    public var hashed: Bool

    public init(
        id: String,
        host: String,
        port: Int,
        algorithm: String,
        fingerprintSHA256: String,
        publicKey: String,
        source: AirTTYTrustSource,
        addedAt: Date,
        scope: String? = nil,
        hashed: Bool = false
    ) {
        self.id = id
        self.host = host
        self.port = port
        self.algorithm = algorithm
        self.fingerprintSHA256 = fingerprintSHA256
        self.publicKey = publicKey
        self.source = source
        self.addedAt = addedAt
        self.scope = scope
        self.hashed = hashed
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.host = try c.decode(String.self, forKey: .host)
        self.port = try c.decode(Int.self, forKey: .port)
        self.algorithm = try c.decode(String.self, forKey: .algorithm)
        self.fingerprintSHA256 = try c.decode(String.self, forKey: .fingerprintSHA256)
        self.publicKey = try c.decode(String.self, forKey: .publicKey)
        self.source = try c.decode(AirTTYTrustSource.self, forKey: .source)
        self.addedAt = try c.decode(Date.self, forKey: .addedAt)
        self.scope = try c.decodeIfPresent(String.self, forKey: .scope)
        self.hashed = c.contains(.hashed) ? try c.decode(Bool.self, forKey: .hashed) : false
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(host, forKey: .host)
        try c.encode(port, forKey: .port)
        try c.encode(algorithm, forKey: .algorithm)
        try c.encode(fingerprintSHA256, forKey: .fingerprintSHA256)
        try c.encode(publicKey, forKey: .publicKey)
        try c.encode(source, forKey: .source)
        try c.encode(addedAt, forKey: .addedAt)
        try c.encodeIfPresent(scope, forKey: .scope)
        if hashed { try c.encode(true, forKey: .hashed) }
    }

    private enum CodingKeys: String, CodingKey {
        case id, host, port, algorithm, fingerprintSHA256, publicKey, source, addedAt, scope, hashed
    }
}

/// TUN 绕过全局与单主机覆盖偏好（对应 `/v1/conn/preferences`，P1-00 §8 Q20）。
public struct AirTTYConnectionPreferences: Codable, Hashable, Sendable, Equatable {
    public var bypassTUN: Bool
    public var perHost: [String: AirTTYBypassOverride]
    /// 当前平台是否支持 TUN 绕过（响应只读字段，`PUT` 时服务端忽略；iOS 为 `false`）。
    public var bypassTUNSupported: Bool

    public init(
        bypassTUN: Bool = false,
        perHost: [String: AirTTYBypassOverride] = [:],
        bypassTUNSupported: Bool = false
    ) {
        self.bypassTUN = bypassTUN
        self.perHost = perHost
        self.bypassTUNSupported = bypassTUNSupported
    }
}
