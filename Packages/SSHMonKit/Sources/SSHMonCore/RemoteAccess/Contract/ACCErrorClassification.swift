import Foundation

// MARK: - 19 ACC Error Classification Table (`ACC-00-interface.md §3.5`)

/// Wire channel name matching `acc/error-codes.matrix.json`.
public enum ACCErrorChannelName: String, Codable, CaseIterable, Hashable, Equatable, Sendable {
    case local
    case peer
    case coord
}

/// Bitmask classifying which transport channels may emit an ACC error code (`§3.5`).
public struct ACCErrorChannel: OptionSet, Hashable, Sendable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    public static let local = ACCErrorChannel(rawValue: 1 << 0)
    public static let peer = ACCErrorChannel(rawValue: 1 << 1)
    public static let coord = ACCErrorChannel(rawValue: 1 << 2)

    public var wireNames: [ACCErrorChannelName] {
        var names: [ACCErrorChannelName] = []
        if contains(.local) { names.append(.local) }
        if contains(.peer) { names.append(.peer) }
        if contains(.coord) { names.append(.coord) }
        return names
    }

    public init(wireNames: [ACCErrorChannelName]) throws {
        guard !wireNames.isEmpty else {
            throw ACCContractError.invalidValue(field: "channels", reason: "must not be empty")
        }
        var mask: ACCErrorChannel = []
        var seen: Set<ACCErrorChannelName> = []
        for name in wireNames {
            guard seen.insert(name).inserted else {
                throw ACCContractError.invalidValue(field: "channels", reason: "duplicate channel \"\(name.rawValue)\"")
            }
            switch name {
            case .local: mask.insert(.local)
            case .peer: mask.insert(.peer)
            case .coord: mask.insert(.coord)
            }
        }
        self = mask
    }
}

/// Freezes the wire code, HTTP status, retryability, and allowed channels for one ACC error (`§3.5`).
public struct ACCErrorSpec: Codable, Hashable, Equatable, Sendable {
    public let code: AirTTYConnectionErrorCode
    public let retryable: Bool
    public let httpStatus: Int
    public let channels: ACCErrorChannel

    public init(
        code: AirTTYConnectionErrorCode,
        httpStatus: Int,
        retryable: Bool,
        channels: ACCErrorChannel
    ) {
        self.code = code
        self.httpStatus = httpStatus
        self.retryable = retryable
        self.channels = channels
    }

    /// Frozen 19-entry ACC error classification table (18 new + `upgradeRequired`, `§3.5`).
    public static let allSpecs: [ACCErrorSpec] = [
        ACCErrorSpec(code: .offline, httpStatus: 503, retryable: false, channels: [.local, .peer]),
        ACCErrorSpec(code: .onlineSessionClosed, httpStatus: 409, retryable: false, channels: [.local, .peer, .coord]),
        ACCErrorSpec(code: .authorizationUnavailable, httpStatus: 503, retryable: true, channels: [.local, .peer, .coord]),
        ACCErrorSpec(code: .authorizationStale, httpStatus: 409, retryable: false, channels: [.local, .peer]),
        ACCErrorSpec(code: .devicePendingApproval, httpStatus: 403, retryable: false, channels: [.local, .coord]),
        ACCErrorSpec(code: .deviceRemoved, httpStatus: 403, retryable: false, channels: [.local, .coord]),
        ACCErrorSpec(code: .accessDenied, httpStatus: 403, retryable: false, channels: [.local, .peer]),
        ACCErrorSpec(code: .accessRevoked, httpStatus: 403, retryable: false, channels: [.local, .peer]),
        ACCErrorSpec(code: .grantExpired, httpStatus: 403, retryable: false, channels: [.peer, .coord]),
        ACCErrorSpec(code: .resourceScopeMismatch, httpStatus: 403, retryable: false, channels: [.peer]),
        ACCErrorSpec(code: .confirmationExpired, httpStatus: 408, retryable: false, channels: [.local, .peer]),
        ACCErrorSpec(code: .interactionUnavailable, httpStatus: 503, retryable: false, channels: [.local, .peer]),
        ACCErrorSpec(code: .accessLimitReached, httpStatus: 429, retryable: false, channels: [.peer]),
        ACCErrorSpec(code: .resumeUnavailable, httpStatus: 410, retryable: false, channels: [.peer]),
        ACCErrorSpec(code: .impactChanged, httpStatus: 409, retryable: false, channels: [.local, .coord]),
        ACCErrorSpec(code: .privacyModeConflict, httpStatus: 409, retryable: false, channels: [.local, .peer, .coord]),
        ACCErrorSpec(code: .totpRequired, httpStatus: 401, retryable: false, channels: [.local, .coord]),
        ACCErrorSpec(code: .twoFactorRequired, httpStatus: 409, retryable: false, channels: [.local, .coord]),
        ACCErrorSpec(code: .upgradeRequired, httpStatus: 412, retryable: false, channels: [.local, .peer, .coord]),
    ]

    private static let specsByCode: [AirTTYConnectionErrorCode: ACCErrorSpec] = Dictionary(
        uniqueKeysWithValues: allSpecs.map { ($0.code, $0) }
    )

    public static func spec(for code: AirTTYConnectionErrorCode) -> ACCErrorSpec? {
        specsByCode[code]
    }

    private enum CodingKeys: String, CodingKey {
        case code
        case retryable
        case httpStatus
        case channels
    }

    public init(from decoder: Decoder) throws {
        _ = try ACCStrictCoding.rejectUnknownKeys(
            in: decoder,
            allowed: ["code", "retryable", "httpStatus", "channels"]
        )
        let container = try decoder.container(keyedBy: CodingKeys.self)
        code = try container.decode(AirTTYConnectionErrorCode.self, forKey: .code)
        retryable = try container.decode(Bool.self, forKey: .retryable)
        httpStatus = try container.decode(Int.self, forKey: .httpStatus)
        let channelNames = try container.decode([ACCErrorChannelName].self, forKey: .channels)
        channels = try ACCErrorChannel(wireNames: channelNames)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(code, forKey: .code)
        try container.encode(retryable, forKey: .retryable)
        try container.encode(httpStatus, forKey: .httpStatus)
        try container.encode(channels.wireNames, forKey: .channels)
    }
}

// MARK: - Channel-Directed Upgrade Payload Validation (`§3.1, §3.5 #19`)

public enum ACCUpgradeValidation {
    /// Enforces a non-nil `AirTTYUpgrade` with non-empty `requiredVersion` and optional channel-directed `expectedTarget`.
    /// Coordinator responses MUST specify `target == .app`; peer host responses MUST specify `target == .peerNetd`.
    public static func validate(
        _ upgrade: AirTTYUpgrade?,
        expectedTarget: AirTTYUpgrade.Target? = nil
    ) throws {
        guard let upgrade else {
            throw ACCContractError.invalidValue(field: "upgrade", reason: "upgradeRequired error requires upgrade payload")
        }
        guard !ACCGoString.isBlank(upgrade.requiredVersion) else {
            throw ACCContractError.invalidValue(field: "upgrade.requiredVersion", reason: "must be non-empty")
        }
        if let expectedTarget, upgrade.target != expectedTarget {
            throw ACCContractError.invalidValue(
                field: "upgrade.target",
                reason: "target \"\(upgrade.target.rawValue)\" is invalid for this channel, want \"\(expectedTarget.rawValue)\""
            )
        }
    }
}

// MARK: - Coordinator Error Envelope (`§3.5`)

/// Restricts coordination server errors to the frozen 10 Coord-channel ACC codes plus 4 generic codes (`§3.5`).
public enum CoordinatorErrorCode: String, Codable, CaseIterable, Hashable, Equatable, Sendable {
    case onlineSessionClosed
    case authorizationUnavailable
    case devicePendingApproval
    case deviceRemoved
    case grantExpired
    case impactChanged
    case privacyModeConflict
    case totpRequired
    case twoFactorRequired
    case upgradeRequired

    case invalidRequest
    case authRequired
    case authFailed
    case `internal`

    public var connectionErrorCode: AirTTYConnectionErrorCode {
        switch self {
        case .onlineSessionClosed: .onlineSessionClosed
        case .authorizationUnavailable: .authorizationUnavailable
        case .devicePendingApproval: .devicePendingApproval
        case .deviceRemoved: .deviceRemoved
        case .grantExpired: .grantExpired
        case .impactChanged: .impactChanged
        case .privacyModeConflict: .privacyModeConflict
        case .totpRequired: .totpRequired
        case .twoFactorRequired: .twoFactorRequired
        case .upgradeRequired: .upgradeRequired
        case .invalidRequest: .invalidRequest
        case .authRequired: .authRequired
        case .authFailed: .authFailed
        case .internal: .internal
        }
    }
}

/// Structured error envelope returned by the coordination server (`§3.5`).
public struct CoordinatorErrorResponse: Error, LocalizedError, Codable, Hashable, Equatable, Sendable {
    public var code: CoordinatorErrorCode
    public var reason: String?
    public var message: String
    public var upgrade: AirTTYUpgrade?

    public init(
        code: CoordinatorErrorCode,
        reason: String? = nil,
        message: String,
        upgrade: AirTTYUpgrade? = nil
    ) {
        self.code = code
        self.reason = reason
        self.message = message
        self.upgrade = upgrade
    }

    public var errorDescription: String? { message }

    public func validate() throws {
        guard !ACCGoString.isBlank(message) else {
            throw ACCContractError.invalidValue(field: "coordinatorError.message", reason: "requires non-empty message")
        }
        if code == .upgradeRequired {
            try ACCUpgradeValidation.validate(upgrade, expectedTarget: .app)
        } else if upgrade != nil {
            throw ACCContractError.invalidValue(
                field: "coordinatorError.upgrade",
                reason: "upgrade payload is only valid with code upgradeRequired"
            )
        }
    }

    private enum CodingKeys: String, CodingKey {
        case code
        case reason
        case message
        case upgrade
    }

    public init(from decoder: Decoder) throws {
        let raw = try ACCStrictCoding.rejectUnknownKeys(in: decoder, allowed: ["code", "reason", "message", "upgrade"])
        try ACCStrictCoding.rejectNullKeys(in: raw)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        code = try container.decode(CoordinatorErrorCode.self, forKey: .code)
        reason = try container.decodeIfPresent(String.self, forKey: .reason)
        message = try container.decode(String.self, forKey: .message)
        upgrade = try container.decodeIfPresent(AirTTYUpgrade.self, forKey: .upgrade)
        try validate()
    }
}

// MARK: - Structured `totpRequired` Auth Routing Discriminator (`§3.5 #17, §5.3`)

/// Structured authentication error routing derived strictly from frozen wire codes (`§3.5, §5.3`).
/// Replaces substring matching (`isTOTPChallengeError`) so `MeshDaemonController` never inspects `message` text.
public enum ACCAuthErrorDisposition: Hashable, Equatable, Sendable {
    /// `totpRequired`: sole structured trigger allowed to open or retain a TOTP / recovery-code modal.
    case requireTOTPChallenge
    /// `devicePendingApproval`: project into account approval status; never trigger TOTP modal.
    case devicePendingApproval
    /// `deviceRemoved`: commit irreversible local device identity cleanup.
    case deviceRemoved
    /// `twoFactorRequired`: require enabling 2FA before high-sensitivity security changes (D13).
    case requireTwoFactorSetup
    /// `upgradeRequired`: surface channel-directed upgrade guidance.
    case upgradeRequired(AirTTYUpgrade?)
    /// `authorizationUnavailable`: bounded retryable coordination outage.
    case authorizationUnavailable
    /// Non-TOTP error: display inline error and never open/retain TOTP modal.
    case other(AirTTYConnectionErrorCode)

    public var opensTOTPChallenge: Bool {
        self == .requireTOTPChallenge
    }
}

public extension AirTTYConnError {
    /// Structured discriminator replacing substring matching (`§3.5 #17, §5.3`).
    var isTOTPRequired: Bool {
        code == .totpRequired
    }

    var accAuthDisposition: ACCAuthErrorDisposition {
        switch code {
        case .totpRequired:
            .requireTOTPChallenge
        case .devicePendingApproval:
            .devicePendingApproval
        case .deviceRemoved:
            .deviceRemoved
        case .twoFactorRequired:
            .requireTwoFactorSetup
        case .upgradeRequired:
            .upgradeRequired(upgrade)
        case .authorizationUnavailable:
            .authorizationUnavailable
        default:
            .other(code)
        }
    }
}

public extension CoordinatorErrorResponse {
    /// Structured discriminator replacing substring matching (`§3.5 #17, §5.3`).
    var isTOTPRequired: Bool {
        code == .totpRequired
    }

    var accAuthDisposition: ACCAuthErrorDisposition {
        switch code {
        case .totpRequired:
            .requireTOTPChallenge
        case .devicePendingApproval:
            .devicePendingApproval
        case .deviceRemoved:
            .deviceRemoved
        case .twoFactorRequired:
            .requireTwoFactorSetup
        case .upgradeRequired:
            .upgradeRequired(upgrade)
        case .authorizationUnavailable:
            .authorizationUnavailable
        case .onlineSessionClosed, .grantExpired, .impactChanged, .privacyModeConflict,
             .invalidRequest, .authRequired, .authFailed, .internal:
            .other(code.connectionErrorCode)
        }
    }
}
