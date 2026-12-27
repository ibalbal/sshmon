import Foundation

// MARK: - Frozen Error Codes & Stages (P1-00 §8 Q10 / mesh/conn/wire.go)

/// Go `conn.ErrorCode` 的 40 个线缆错误码（含 18 项新增 ACC 错误码与已有 `upgradeRequired`），
/// 以及 Q44/Q45 客户端专用错误码（共 42 项，P1-00 §8 Q10 / ACC-00-interface.md §3.5 / mesh/conn/wire.go）。
public enum AirTTYConnectionErrorCode: String, Codable, CaseIterable, Hashable, Sendable, Equatable {
    case authRequired
    case authFailed
    case hostKeyUnknown
    case hostKeyChanged
    case hostKeyRevoked
    case cancelled
    case timedOut
    case unreachable
    case routeUnavailable
    case upgradeRequired
    case policyDenied
    case maxSessions
    case opensshRequired
    case opensshUnsupported
    case outputLimitExceeded
    case scriptTooLarge
    case sessionNotFound
    case sessionTerminated
    case trustReadOnly
    case invalidRequest
    /// netd 不认识本客户端实例，请求未执行（P2-11 补丁 D）。只由协商器处理：重新握手后重放一次。
    case helloRequired
    case `internal`

    // ACC wire error codes (18 new + existing `upgradeRequired` = 19 frozen ACC codes, §3.5).
    case offline
    case onlineSessionClosed
    case authorizationUnavailable
    case authorizationStale
    case devicePendingApproval
    case deviceRemoved
    case accessDenied
    case accessRevoked
    case grantExpired
    case resourceScopeMismatch
    case confirmationExpired
    case interactionUnavailable
    case accessLimitReached
    case resumeUnavailable
    case impactChanged
    case privacyModeConflict
    case totpRequired
    case twoFactorRequired

    /// App 与连接服务之间的通道中断。服务端不得发送此错误码。
    case daemonUnavailable
    /// App 的本地连接服务通道被拒。服务端不得发送此错误码。
    case daemonRejected

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let code = Self(rawValue: raw), code != .daemonUnavailable, code != .daemonRejected else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid connection error code: \(raw)")
        }
        self = code
    }

    /// 默认重试分类（P1-00 §8 Q10、§10 Q44/Q45 与 ACC-00-interface.md §3.5）。
    /// 19 项 ACC 错误码中仅 `authorizationUnavailable` 为有界可重试，其余 18 项一律 `false`。
    public var isRetryableByDefault: Bool {
        switch self {
        case .authRequired,
             .authFailed,
             .hostKeyUnknown,
             .hostKeyChanged,
             .hostKeyRevoked,
             .invalidRequest,
             .opensshRequired,
             .opensshUnsupported,
             .scriptTooLarge,
             .outputLimitExceeded,
             .sessionNotFound,
             .sessionTerminated,
             .cancelled,
             .trustReadOnly,
             .upgradeRequired,
             .policyDenied,
             .offline,
             .onlineSessionClosed,
             .authorizationStale,
             .devicePendingApproval,
             .deviceRemoved,
             .accessDenied,
             .accessRevoked,
             .grantExpired,
             .resourceScopeMismatch,
             .confirmationExpired,
             .interactionUnavailable,
             .accessLimitReached,
             .resumeUnavailable,
             .impactChanged,
             .privacyModeConflict,
             .totpRequired,
             .twoFactorRequired,
             .daemonRejected:
            return false
        case .timedOut,
             .unreachable,
             .routeUnavailable,
             .maxSessions,
             .helloRequired,
             .internal,
             .authorizationUnavailable,
             .daemonUnavailable:
            return true
        }
    }
}

/// 连接错误发生阶段（对应 Go `conn.ErrorStage`，P1-00 §8 Q10）。
public enum AirTTYConnectionErrorStage: String, Codable, CaseIterable, Hashable, Sendable, Equatable {
    case route
    case tcp
    case handshake
    case hostIdentity
    case auth
    case channel
    case peer
}

public enum AirTTYAuthRequiredReason: String, Codable, CaseIterable, Hashable, Sendable {
    case credentialsRequired
    case configChanged
    case transportUnavailable
}

public enum AirTTYDenyReason: String, Codable, CaseIterable, Hashable, Sendable {
    case notPermitted
    case revoked
    case expired
    case deviceRemoved
    case unidentified

    public init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer().decode(String.self)
        self = Self(rawValue: value) ?? .notPermitted
    }
}

public struct AirTTYDenyDetail: Codable, Hashable, Sendable {
    public var expiresAt: Date?
    public var revokedAt: Date?

    public init(expiresAt: Date? = nil, revokedAt: Date? = nil) {
        self.expiresAt = expiresAt
        self.revokedAt = revokedAt
    }

    private enum CodingKeys: String, CodingKey {
        case expiresAt
        case revokedAt
    }

    public init(from decoder: Decoder) throws {
        _ = try ACCStrictCoding.rejectUnknownKeys(in: decoder, allowed: ["expiresAt", "revokedAt"])
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        expiresAt = try fields.decodeIfPresent(Date.self, forKey: .expiresAt)
        revokedAt = try fields.decodeIfPresent(Date.self, forKey: .revokedAt)
    }
}

public struct AirTTYUpgrade: Codable, Hashable, Sendable {
    public enum Target: String, Codable, CaseIterable, Hashable, Sendable {
        case app, localNetd, peerNetd, server

        public var localizationKey: String { "connection.upgrade.\(rawValue)" }
    }

    public let target: Target
    public let requiredVersion: String
    public let missingCapabilities: [String]?

    public init(target: Target, requiredVersion: String, missingCapabilities: [String]? = nil) {
        self.target = target
        self.requiredVersion = requiredVersion
        self.missingCapabilities = missingCapabilities
    }

    private enum CodingKeys: String, CodingKey {
        case target, requiredVersion, missingCapabilities
    }

    public init(from decoder: Decoder) throws {
        let raw = try ACCStrictCoding.rejectUnknownKeys(
            in: decoder,
            allowed: ["target", "requiredVersion", "missingCapabilities"]
        )
        try ACCStrictCoding.rejectNullKeys(in: raw)
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        target = try fields.decode(Target.self, forKey: .target)
        requiredVersion = try fields.decode(String.self, forKey: .requiredVersion)
        missingCapabilities = try fields.decodeIfPresent([String].self, forKey: .missingCapabilities)
    }
}

/// 连接层结构化错误响应（对应 Go `conn.APIError`，P1-00 §7 #11/#15 & §8 Q10 / ACC-00-interface.md §3.5）。
/// 对 19 项 ACC 错误码，在构造、修改、编码与解码全路径统一维持 `ACCErrorSpec` 的冻结 `retryable` 不变量。
public struct AirTTYConnError: Error, LocalizedError, Codable, Hashable, Sendable, Equatable {
    private var _code: AirTTYConnectionErrorCode
    public var code: AirTTYConnectionErrorCode {
        get { _code }
        set {
            _code = newValue
            if let accSpec = ACCErrorSpec.spec(for: newValue) {
                _retryable = accSpec.retryable
            }
        }
    }
    public var message: String
    private var _retryable: Bool
    public var retryable: Bool {
        get { _retryable }
        set {
            if let accSpec = ACCErrorSpec.spec(for: _code) {
                _retryable = accSpec.retryable
            } else {
                _retryable = newValue
            }
        }
    }
    public var stage: AirTTYConnectionErrorStage?
    public var upgrade: AirTTYUpgrade?
    public var protocolReason: String? {
        _code == .invalidRequest ? wireReason : nil
    }
    private var wireReason: String?
    /// Why an `authRequired` failed (`nil` for other codes or an unknown reason — never guessed from `message`).
    public var authRequiredReason: AirTTYAuthRequiredReason? {
        _code == .authRequired ? wireReason.flatMap(AirTTYAuthRequiredReason.init(rawValue:)) : nil
    }
    public var reason: AirTTYDenyReason? {
        get {
            guard _code != .invalidRequest, _code != .authRequired, let wireReason else { return nil }
            return AirTTYDenyReason(rawValue: wireReason) ?? .notPermitted
        }
        set { wireReason = newValue?.rawValue }
    }
    private var detailPayload: Detail?

    public var detail: AirTTYDenyDetail? {
        get {
            if case .denial(let detail) = detailPayload { return detail }
            return nil
        }
        set {
            if let newValue {
                detailPayload = .denial(newValue)
            } else if case .denial = detailPayload {
                detailPayload = nil
            }
        }
    }

    public var engineReasons: [AirTTYEngineReason] {
        if case .engine(let reasons) = detailPayload { return reasons }
        return []
    }

    public init(
        code: AirTTYConnectionErrorCode,
        message: String,
        retryable: Bool? = nil,
        stage: AirTTYConnectionErrorStage? = nil,
        reason: AirTTYDenyReason? = nil,
        detail: AirTTYDenyDetail? = nil,
        engineReasons: [AirTTYEngineReason] = [],
        upgrade: AirTTYUpgrade? = nil
    ) {
        self._code = code
        self.message = message
        if let accSpec = ACCErrorSpec.spec(for: code) {
            self._retryable = accSpec.retryable
        } else {
            self._retryable = retryable ?? code.isRetryableByDefault
        }
        self.stage = stage
        wireReason = reason?.rawValue
        self.upgrade = upgrade
        detailPayload = engineReasons.isEmpty ? detail.map(Detail.denial) : .engine(engineReasons)
    }

    public static func authRequired(_ reason: AirTTYAuthRequiredReason, message: String) -> AirTTYConnError {
        var error = AirTTYConnError(code: .authRequired, message: message, retryable: false, stage: .auth)
        error.wireReason = reason.rawValue
        return error
    }

    public static func credentialsNotAllowed(
        message: String = "credentials are not allowed for this request"
    ) -> AirTTYConnError {
        var error = AirTTYConnError(
            code: .invalidRequest,
            message: message,
            retryable: false,
            stage: .channel
        )
        error.wireReason = "credentialsNotAllowed"
        return error
    }

    private static let allowedWireKeys: Set<String> = [
        "code", "message", "retryable", "stage", "reason", "upgrade", "detail",
    ]

    public init(from decoder: Decoder) throws {
        _ = try ACCStrictCoding.rejectUnknownKeys(in: decoder, allowed: Self.allowedWireKeys)
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let decodedCode = try fields.decode(AirTTYConnectionErrorCode.self, forKey: .code)
        let decodedMessage = try fields.decode(String.self, forKey: .message)
        let decodedRetryable = try fields.decode(Bool.self, forKey: .retryable)
        let decodedStage = try fields.decodeIfPresent(AirTTYConnectionErrorStage.self, forKey: .stage)
        let decodedReason = try fields.decodeIfPresent(String.self, forKey: .wireReason)
        let decodedDetail = try fields.decodeIfPresent(Detail.self, forKey: .detailPayload)
        let decodedUpgrade = try fields.decodeIfPresent(AirTTYUpgrade.self, forKey: .upgrade)
        if let accSpec = ACCErrorSpec.spec(for: decodedCode), decodedRetryable != accSpec.retryable {
            throw DecodingError.dataCorruptedError(
                forKey: .retryable,
                in: fields,
                debugDescription: "ACC error code \"\(decodedCode.rawValue)\" requires retryable=\(accSpec.retryable)"
            )
        }
        if decodedCode == .upgradeRequired {
            guard let decodedUpgrade, !ACCGoString.isBlank(decodedUpgrade.requiredVersion), !decodedRetryable,
                  decodedStage == .channel || decodedStage == .peer else {
                throw DecodingError.dataCorruptedError(forKey: .upgrade, in: fields, debugDescription: "Invalid upgrade error")
            }
        } else if fields.contains(.upgrade) {
            throw DecodingError.dataCorruptedError(forKey: .upgrade, in: fields, debugDescription: "Unexpected upgrade payload")
        }
        _code = decodedCode
        message = decodedMessage
        _retryable = decodedRetryable
        stage = decodedStage
        wireReason = decodedReason
        detailPayload = decodedDetail
        upgrade = decodedUpgrade
    }

    public func encode(to encoder: Encoder) throws {
        if let accSpec = ACCErrorSpec.spec(for: _code), _retryable != accSpec.retryable {
            throw EncodingError.invalidValue(
                _retryable,
                EncodingError.Context(
                    codingPath: encoder.codingPath,
                    debugDescription: "ACC error code \"\(_code.rawValue)\" requires retryable=\(accSpec.retryable)"
                )
            )
        }
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(_code, forKey: .code)
        try container.encode(message, forKey: .message)
        try container.encode(_retryable, forKey: .retryable)
        try container.encodeIfPresent(stage, forKey: .stage)
        try container.encodeIfPresent(wireReason, forKey: .wireReason)
        try container.encodeIfPresent(upgrade, forKey: .upgrade)
        try container.encodeIfPresent(detailPayload, forKey: .detailPayload)
    }

    public var errorDescription: String? {
        switch _code {
        case .hostKeyUnknown, .hostKeyChanged, .hostKeyRevoked, .authRequired, .authFailed:
            return AirTTYConnectionText.string("error.\(_code.rawValue)")
        default:
            return message
        }
    }

    private enum CodingKeys: String, CodingKey {
        case code
        case message
        case retryable
        case stage
        case wireReason = "reason"
        case upgrade
        case detailPayload = "detail"
    }

    private enum Detail: Codable, Hashable, Sendable {
        case denial(AirTTYDenyDetail)
        case engine([AirTTYEngineReason])

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            do {
                _ = try decoder.unkeyedContainer()
                self = .engine(try container.decode([AirTTYEngineReason].self))
            } catch DecodingError.typeMismatch {
                self = .denial(try container.decode(AirTTYDenyDetail.self))
            }
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case .denial(let detail): try container.encode(detail)
            case .engine(let reasons): try container.encode(reasons)
            }
        }
    }
}

// MARK: - Lifecycle Reconnect Policy

/// 统一重连退避策略（P1-00 §7 #13 & §8 Q9：1/2/4/8/16s 后持续每 16s 重试，稳定 30s 重置）。
public struct AirTTYReconnectPolicy: Codable, Hashable, Sendable, Equatable {
    public static let `default` = AirTTYReconnectPolicy(
        backoffSeconds: [1, 2, 4, 8, 16],
        stableResetSeconds: 30
    )

    public var backoffSeconds: [Int]
    public var stableResetSeconds: Int

    public init(
        backoffSeconds: [Int] = [1, 2, 4, 8, 16],
        stableResetSeconds: Int = 30
    ) {
        self.backoffSeconds = backoffSeconds
        self.stableResetSeconds = stableResetSeconds
    }

    private enum CodingKeys: String, CodingKey {
        case backoffSeconds
        case stableResetSeconds
    }
}

// MARK: - RFC3339 JSON Coding Helpers

/// 连接层契约统一的 JSON 编解码工厂（兼容 Go `time.Time` RFC3339 与 RFC3339Nano）。
public enum AirTTYConnectionJSON {
    public static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let raw = try container.decode(String.self)
            if let date = parseRFC3339(raw) {
                return date
            }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid RFC3339 timestamp: \(raw)"
            )
        }
        return decoder
    }

    public static func makeEncoder(
        includeFractionalSeconds: Bool = false,
        sortedKeys: Bool = false
    ) -> JSONEncoder {
        let encoder = JSONEncoder()
        if sortedKeys {
            encoder.outputFormatting = [.sortedKeys]
        }
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            let formatted = formatRFC3339(date, includeFractionalSeconds: includeFractionalSeconds)
            try container.encode(formatted)
        }
        return encoder
    }

    public static func parseRFC3339(_ raw: String) -> Date? {
        ACCRFC3339Parser.parse(raw)
    }

    public static func formatRFC3339(_ date: Date, includeFractionalSeconds: Bool = false) -> String {
        ACCRFC3339Parser.format(date, includeFractionalSeconds: includeFractionalSeconds)
    }
}
