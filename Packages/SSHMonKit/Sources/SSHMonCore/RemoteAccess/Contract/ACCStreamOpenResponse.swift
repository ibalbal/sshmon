import Foundation

// MARK: - ACC 2.0 StreamOpenResponse (`ACC-00-interface.md §3.3, §3.5`)

/// Peer QUIC stream open response supporting ACC 2.0 `hostOnlineSessionId`, `visibleFromOffset`,
/// `accessScope`, and channel-directed peer `upgradeRequired` validation (`target == .peerNetd`).
public struct ACCStreamOpenResponse: Codable, Hashable, Equatable, Sendable {
    public var ok: Bool
    public var upgrade: AirTTYUpgrade?
    public var shellGeneration: UInt64?
    public var error: String?
    public var errorCode: StreamOpenErrorCode?
    public var denyReason: AirTTYDenyReason?
    public var expiresAt: ACCTimestamp?
    public var revokedAt: ACCTimestamp?
    public var routeKind: AirTTYRouteKind?
    public var serverTime: Int64?
    public var resumable: Bool?
    public var resumed: Bool?
    public var backendID: BackendID?
    public var hostOnlineSessionID: OnlineSessionID?
    public var baseOffset: UInt64?
    public var currentOffset: UInt64?
    public var visibleFromOffset: UInt64?
    public var serverReadOffset: UInt64?
    public var attachmentID: UInt64?
    public var role: String?
    public var writeMode: String?
    public var controllerDeviceName: String?
    public var controlLease: String?
    public var accessScope: ACCPTYAccessScope?
    public var ringCapacityBytes: Int?

    public init(
        ok: Bool,
        upgrade: AirTTYUpgrade? = nil,
        shellGeneration: UInt64? = nil,
        error: String? = nil,
        errorCode: StreamOpenErrorCode? = nil,
        denyReason: AirTTYDenyReason? = nil,
        expiresAt: ACCTimestamp? = nil,
        revokedAt: ACCTimestamp? = nil,
        routeKind: AirTTYRouteKind? = nil,
        serverTime: Int64? = nil,
        resumable: Bool? = nil,
        resumed: Bool? = nil,
        backendID: BackendID? = nil,
        hostOnlineSessionID: OnlineSessionID? = nil,
        baseOffset: UInt64? = nil,
        currentOffset: UInt64? = nil,
        visibleFromOffset: UInt64? = nil,
        serverReadOffset: UInt64? = nil,
        attachmentID: UInt64? = nil,
        role: String? = nil,
        writeMode: String? = nil,
        controllerDeviceName: String? = nil,
        controlLease: String? = nil,
        accessScope: ACCPTYAccessScope? = nil,
        ringCapacityBytes: Int? = nil
    ) {
        self.ok = ok
        self.upgrade = upgrade
        self.shellGeneration = shellGeneration
        self.error = error
        self.errorCode = errorCode
        self.denyReason = denyReason
        self.expiresAt = expiresAt
        self.revokedAt = revokedAt
        self.routeKind = routeKind
        self.serverTime = serverTime
        self.resumable = resumable
        self.resumed = resumed
        self.backendID = backendID
        self.hostOnlineSessionID = hostOnlineSessionID
        self.baseOffset = baseOffset
        self.currentOffset = currentOffset
        self.visibleFromOffset = visibleFromOffset
        self.serverReadOffset = serverReadOffset
        self.attachmentID = attachmentID
        self.role = role
        self.writeMode = writeMode
        self.controllerDeviceName = controllerDeviceName
        self.controlLease = controlLease
        self.accessScope = accessScope
        self.ringCapacityBytes = ringCapacityBytes
    }

    public func validate() throws {
        if let expiresAt {
            try ACCTimestampValidation.requireNonZero(expiresAt, field: "streamOpenResponse.expiresAt")
        }
        if let revokedAt {
            try ACCTimestampValidation.requireNonZero(revokedAt, field: "streamOpenResponse.revokedAt")
        }
        if ok {
            guard errorCode == nil, upgrade == nil else {
                throw ACCContractError.invalidValue(field: "streamOpenResponse", reason: "ok response must not carry errorCode or upgrade")
            }
            return
        }
        if errorCode == .upgradeRequired {
            try ACCUpgradeValidation.validate(upgrade, expectedTarget: .peerNetd)
        } else if upgrade != nil {
            throw ACCContractError.invalidValue(field: "upgrade", reason: "upgrade payload is only valid with upgradeRequired errorCode")
        }
    }

    private enum CodingKeys: String, CodingKey {
        case ok, upgrade, shellGeneration, error, errorCode, denyReason, expiresAt, revokedAt
        case routeKind, serverTime, resumable, resumed, baseOffset, currentOffset, visibleFromOffset
        case serverReadOffset, role, writeMode, controllerDeviceName, controlLease, accessScope, ringCapacityBytes
        case backendID = "backendId"
        case hostOnlineSessionID = "hostOnlineSessionId"
        case attachmentID = "attachmentId"
    }

    private static let allowedKeys: Set<String> = [
        "ok", "upgrade", "shellGeneration", "error", "errorCode", "denyReason", "expiresAt", "revokedAt",
        "routeKind", "serverTime", "resumable", "resumed", "backendId", "hostOnlineSessionId",
        "baseOffset", "currentOffset", "visibleFromOffset", "serverReadOffset", "attachmentId",
        "role", "writeMode", "controllerDeviceName", "controlLease", "accessScope", "ringCapacityBytes",
    ]

    public init(from decoder: Decoder) throws {
        let raw = try ACCStrictCoding.rejectUnknownKeys(in: decoder, allowed: Self.allowedKeys)
        try ACCStrictCoding.rejectNullKeys(in: raw)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        ok = try container.decode(Bool.self, forKey: .ok)
        upgrade = try container.decodeIfPresent(AirTTYUpgrade.self, forKey: .upgrade)
        shellGeneration = try container.decodeIfPresent(UInt64.self, forKey: .shellGeneration)
        error = try container.decodeIfPresent(String.self, forKey: .error)
        errorCode = try container.decodeIfPresent(StreamOpenErrorCode.self, forKey: .errorCode)
        denyReason = try container.decodeIfPresent(AirTTYDenyReason.self, forKey: .denyReason)
        expiresAt = try container.decodeIfPresent(ACCTimestamp.self, forKey: .expiresAt)
        revokedAt = try container.decodeIfPresent(ACCTimestamp.self, forKey: .revokedAt)
        routeKind = try container.decodeIfPresent(AirTTYRouteKind.self, forKey: .routeKind)
        serverTime = try container.decodeIfPresent(Int64.self, forKey: .serverTime)
        resumable = try container.decodeIfPresent(Bool.self, forKey: .resumable)
        resumed = try container.decodeIfPresent(Bool.self, forKey: .resumed)
        backendID = try container.decodeIfPresent(BackendID.self, forKey: .backendID)
        hostOnlineSessionID = try container.decodeIfPresent(OnlineSessionID.self, forKey: .hostOnlineSessionID)
        baseOffset = try container.decodeIfPresent(UInt64.self, forKey: .baseOffset)
        currentOffset = try container.decodeIfPresent(UInt64.self, forKey: .currentOffset)
        visibleFromOffset = try container.decodeIfPresent(UInt64.self, forKey: .visibleFromOffset)
        serverReadOffset = try container.decodeIfPresent(UInt64.self, forKey: .serverReadOffset)
        attachmentID = try container.decodeIfPresent(UInt64.self, forKey: .attachmentID)
        role = try container.decodeIfPresent(String.self, forKey: .role)
        writeMode = try container.decodeIfPresent(String.self, forKey: .writeMode)
        controllerDeviceName = try container.decodeIfPresent(String.self, forKey: .controllerDeviceName)
        controlLease = try container.decodeIfPresent(String.self, forKey: .controlLease)
        accessScope = try container.decodeIfPresent(ACCPTYAccessScope.self, forKey: .accessScope)
        ringCapacityBytes = try container.decodeIfPresent(Int.self, forKey: .ringCapacityBytes)
        try validate()
    }
}
