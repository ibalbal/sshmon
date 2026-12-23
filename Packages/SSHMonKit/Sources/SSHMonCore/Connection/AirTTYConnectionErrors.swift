import Foundation

// MARK: - Frozen Error Codes & Stages (P1-00 §8 Q10 / mesh/conn/wire.go)

/// Go `conn.ErrorCode` 的 22 个错误码，以及 Q44/Q45 客户端专用错误码。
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

    /// 默认重试分类（P1-00 §8 Q10 与 §10 Q44/Q45）。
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
             .daemonRejected:
            return false
        case .timedOut,
             .unreachable,
             .routeUnavailable,
             .maxSessions,
             .helloRequired,
             .internal,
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
}

public struct AirTTYUpgrade: Codable, Hashable, Sendable {
    public enum Target: String, Codable, Sendable {
        case app, localNetd, peerNetd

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
}

/// 连接层结构化错误响应（对应 Go `conn.APIError`，P1-00 §7 #11/#15 & §8 Q10）。
public struct AirTTYConnError: Error, LocalizedError, Codable, Hashable, Sendable, Equatable {
    public var code: AirTTYConnectionErrorCode
    public var message: String
    public var retryable: Bool
    public var stage: AirTTYConnectionErrorStage?
    public var upgrade: AirTTYUpgrade?
    public var protocolReason: String? {
        code == .invalidRequest ? wireReason : nil
    }
    private var wireReason: String?
    /// Why an `authRequired` failed (`nil` for other codes or an unknown reason — never guessed from `message`).
    public var authRequiredReason: AirTTYAuthRequiredReason? {
        code == .authRequired ? wireReason.flatMap(AirTTYAuthRequiredReason.init(rawValue:)) : nil
    }
    public var reason: AirTTYDenyReason? {
        get {
            guard code != .invalidRequest, code != .authRequired, let wireReason else { return nil }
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
        self.code = code
        self.message = message
        self.retryable = retryable ?? code.isRetryableByDefault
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

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        code = try fields.decode(AirTTYConnectionErrorCode.self, forKey: .code)
        message = try fields.decode(String.self, forKey: .message)
        retryable = try fields.decode(Bool.self, forKey: .retryable)
        stage = try fields.decodeIfPresent(AirTTYConnectionErrorStage.self, forKey: .stage)
        wireReason = try fields.decodeIfPresent(String.self, forKey: .wireReason)
        detailPayload = try fields.decodeIfPresent(Detail.self, forKey: .detailPayload)
        upgrade = try fields.decodeIfPresent(AirTTYUpgrade.self, forKey: .upgrade)
        if code == .upgradeRequired {
            guard let upgrade, !upgrade.requiredVersion.isEmpty, !retryable,
                  stage == .channel || stage == .peer else {
                throw DecodingError.dataCorruptedError(forKey: .upgrade, in: fields, debugDescription: "Invalid upgrade error")
            }
        } else if fields.contains(.upgrade) {
            throw DecodingError.dataCorruptedError(forKey: .upgrade, in: fields, debugDescription: "Unexpected upgrade payload")
        }
    }

    public var errorDescription: String? {
        switch code {
        case .hostKeyUnknown, .hostKeyChanged, .hostKeyRevoked, .authRequired, .authFailed:
            return AirTTYConnectionText.string("error.\(code.rawValue)")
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
            if (try? decoder.unkeyedContainer()) != nil {
                self = .engine(try container.decode([AirTTYEngineReason].self))
            } else {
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
        let fractionalStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        if let parsed = try? fractionalStyle.parse(raw) {
            return parsed
        }
        let wholeStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: false)
        if let parsed = try? wholeStyle.parse(raw) {
            return parsed
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let parsed = formatter.date(from: raw) {
            return parsed
        }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: raw)
    }

    public static func formatRFC3339(_ date: Date, includeFractionalSeconds: Bool = false) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.formatOptions = includeFractionalSeconds
            ? [.withInternetDateTime, .withFractionalSeconds]
            : [.withInternetDateTime]
        return formatter.string(from: date)
    }
}
