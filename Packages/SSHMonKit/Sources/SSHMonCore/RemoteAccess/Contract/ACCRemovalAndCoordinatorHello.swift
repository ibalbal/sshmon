import CryptoKit
import Foundation

// MARK: - Versioned Device Removal Pre-Check & Confirmation (`ACC-00-interface.md §2.8 #5`)

/// Exact user-confirmed impact set hashed into `RemovalPlan.planVersion` (`§2.8 #5`).
public struct RemovalPlanVersionInput: Equatable, Hashable, Sendable {
    public var deviceState: DeviceIdentityState
    public var invalidatedShareIDs: [ShareID]
    public var activeRecipientIDs: [String]
    public var knownActiveAccessIDs: [AccessID]
    public var affectedActiveSessionIDs: [String]
    public var unknownRealtimeFlag: Bool

    public init(
        deviceState: DeviceIdentityState,
        invalidatedShareIDs: [ShareID],
        activeRecipientIDs: [String],
        knownActiveAccessIDs: [AccessID],
        affectedActiveSessionIDs: [String],
        unknownRealtimeFlag: Bool
    ) {
        self.deviceState = deviceState
        self.invalidatedShareIDs = invalidatedShareIDs
        self.activeRecipientIDs = activeRecipientIDs
        self.knownActiveAccessIDs = knownActiveAccessIDs
        self.affectedActiveSessionIDs = affectedActiveSessionIDs
        self.unknownRealtimeFlag = unknownRealtimeFlag
    }

    /// Deterministically computes `sha256:<hex64>` matching Go `proto.ComputeRemovalPlanVersion` byte-for-byte.
    public func computePlanVersion() throws -> SHA256Fingerprint {
        let sortedShares = try sortUniqueNonEmpty(invalidatedShareIDs.map(\.rawValue), field: "invalidatedShareIds")
        let sortedRecipients = try sortUniqueNonEmpty(activeRecipientIDs, field: "activeRecipientIds")
        let sortedAccesses = try sortUniqueNonEmpty(knownActiveAccessIDs.map(\.rawValue), field: "knownActiveAccessIds")
        let sortedSessions = try sortUniqueNonEmpty(affectedActiveSessionIDs, field: "affectedActiveSessionIds")
        let json = "{"
            + "\"deviceState\":\(ACCCanonicalEncoding.encodeGoJSONString(deviceState.rawValue)),"
            + "\"sortedInvalidatedShareIds\":\(ACCCanonicalEncoding.encodeGoJSONStringArray(sortedShares)),"
            + "\"sortedActiveRecipientIds\":\(ACCCanonicalEncoding.encodeGoJSONStringArray(sortedRecipients)),"
            + "\"sortedKnownActiveAccessIds\":\(ACCCanonicalEncoding.encodeGoJSONStringArray(sortedAccesses)),"
            + "\"sortedAffectedActiveSessionIds\":\(ACCCanonicalEncoding.encodeGoJSONStringArray(sortedSessions)),"
            + "\"unknownRealtimeFlag\":\(unknownRealtimeFlag ? "true" : "false")}"
        let digest = SHA256.hash(data: Data("airtty-removal-plan-v1:\(json)".utf8))
        return SHA256Fingerprint.fromDigest(digest)
    }

    private func sortUniqueNonEmpty(_ items: [String], field: String) throws -> [String] {
        var seen: Set<[UInt8]> = []
        var result: [String] = []
        for item in items {
            guard !ACCGoString.isBlank(item) else {
                throw ACCContractError.invalidValue(field: field, reason: "must not contain empty entries")
            }
            if seen.insert(Array(item.utf8)).inserted {
                result.append(item)
            }
        }
        return result.sorted { lhs, rhs in
            lhs.utf8.lexicographicallyPrecedes(rhs.utf8)
        }
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.deviceState == rhs.deviceState
            && lhs.invalidatedShareIDs == rhs.invalidatedShareIDs
            && utf8StringArraysEqual(lhs.activeRecipientIDs, rhs.activeRecipientIDs)
            && lhs.knownActiveAccessIDs == rhs.knownActiveAccessIDs
            && utf8StringArraysEqual(lhs.affectedActiveSessionIDs, rhs.affectedActiveSessionIDs)
            && lhs.unknownRealtimeFlag == rhs.unknownRealtimeFlag
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(deviceState)
        hasher.combine(invalidatedShareIDs)
        hashUTF8StringArray(activeRecipientIDs, into: &hasher)
        hasher.combine(knownActiveAccessIDs)
        hashUTF8StringArray(affectedActiveSessionIDs, into: &hasher)
        hasher.combine(unknownRealtimeFlag)
    }

    private static func utf8StringArraysEqual(_ lhs: [String], _ rhs: [String]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for (a, b) in zip(lhs, rhs) where !a.utf8.elementsEqual(b.utf8) {
            return false
        }
        return true
    }

    private func hashUTF8StringArray(_ values: [String], into hasher: inout Hasher) {
        hasher.combine(values.count)
        for value in values {
            var copy = value
            copy.withUTF8 { buffer in
                hasher.combine(bytes: UnsafeRawBufferPointer(buffer))
            }
            hasher.combine(value.utf8.count)
        }
    }
}

/// Returned by `POST /api/v1/nodes/{nodeId}/removal-plan` (`§2.8 #5`).
public struct RemovalPlan: Codable, Hashable, Equatable, Sendable {
    public var planVersion: String
    public var nodeID: NodeID
    public var publicKeyFingerprint: SHA256Fingerprint
    public var invalidatedShares: [ShareID]
    public var activeRecipientCount: Int
    public var activeAccessCount: Int
    public var affectedActiveSessions: [String]
    public var retainedLocalWorkNote: String
    public var unknownRealtimeFlag: Bool

    public init(
        planVersion: String,
        nodeID: NodeID,
        publicKeyFingerprint: SHA256Fingerprint,
        invalidatedShares: [ShareID],
        activeRecipientCount: Int,
        activeAccessCount: Int,
        affectedActiveSessions: [String],
        retainedLocalWorkNote: String,
        unknownRealtimeFlag: Bool
    ) {
        self.planVersion = planVersion
        self.nodeID = nodeID
        self.publicKeyFingerprint = publicKeyFingerprint
        self.invalidatedShares = invalidatedShares
        self.activeRecipientCount = activeRecipientCount
        self.activeAccessCount = activeAccessCount
        self.affectedActiveSessions = affectedActiveSessions
        self.retainedLocalWorkNote = retainedLocalWorkNote
        self.unknownRealtimeFlag = unknownRealtimeFlag
    }

    public func validate() throws {
        guard !ACCGoString.isBlank(planVersion) else {
            throw ACCContractError.invalidValue(field: "removalPlan.planVersion", reason: "is required")
        }
        guard activeRecipientCount >= 0, activeAccessCount >= 0 else {
            throw ACCContractError.invalidValue(field: "removalPlan.counts", reason: "must be >= 0")
        }
        for (index, sessionID) in affectedActiveSessions.enumerated() {
            guard !ACCGoString.isBlank(sessionID) else {
                throw ACCContractError.invalidValue(
                    field: "removalPlan.affectedActiveSessions[\(index)]",
                    reason: "must be non-empty"
                )
            }
        }
    }

    private enum CodingKeys: String, CodingKey {
        case planVersion
        case nodeID = "nodeId"
        case publicKeyFingerprint
        case invalidatedShares
        case activeRecipientCount
        case activeAccessCount
        case affectedActiveSessions
        case retainedLocalWorkNote
        case unknownRealtimeFlag
    }

    private static let allowedKeys: Set<String> = [
        "planVersion", "nodeId", "publicKeyFingerprint", "invalidatedShares",
        "activeRecipientCount", "activeAccessCount", "affectedActiveSessions",
        "retainedLocalWorkNote", "unknownRealtimeFlag",
    ]

    public init(from decoder: Decoder) throws {
        _ = try ACCStrictCoding.rejectUnknownKeys(in: decoder, allowed: Self.allowedKeys)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        planVersion = try container.decode(String.self, forKey: .planVersion)
        nodeID = try container.decode(NodeID.self, forKey: .nodeID)
        publicKeyFingerprint = try container.decode(SHA256Fingerprint.self, forKey: .publicKeyFingerprint)
        invalidatedShares = try container.decode([ShareID].self, forKey: .invalidatedShares)
        activeRecipientCount = try container.decode(Int.self, forKey: .activeRecipientCount)
        activeAccessCount = try container.decode(Int.self, forKey: .activeAccessCount)
        affectedActiveSessions = try container.decode([String].self, forKey: .affectedActiveSessions)
        retainedLocalWorkNote = try container.decode(String.self, forKey: .retainedLocalWorkNote)
        unknownRealtimeFlag = try container.decode(Bool.self, forKey: .unknownRealtimeFlag)
        try validate()
    }
}

/// Request body sent to `DELETE /api/v1/nodes/{nodeId}` (`§2.8 #5`).
public struct RemovalConfirmRequest: Codable, Hashable, Equatable, Sendable {
    public var planVersion: String
    public var acknowledgeUnknownRealtime: Bool

    public init(planVersion: String, acknowledgeUnknownRealtime: Bool) {
        self.planVersion = planVersion
        self.acknowledgeUnknownRealtime = acknowledgeUnknownRealtime
    }

    public func validate(against plan: RemovalPlan) throws {
        try plan.validate()
        guard !ACCGoString.isBlank(planVersion),
              planVersion.utf8.elementsEqual(plan.planVersion.utf8) else {
            throw ACCContractError.removalImpactChanged
        }
        if plan.unknownRealtimeFlag && !acknowledgeUnknownRealtime {
            throw ACCContractError.unknownRealtimeUnacknowledged
        }
    }

    private enum CodingKeys: String, CodingKey {
        case planVersion
        case acknowledgeUnknownRealtime
    }

    public init(from decoder: Decoder) throws {
        _ = try ACCStrictCoding.rejectUnknownKeys(
            in: decoder,
            allowed: ["planVersion", "acknowledgeUnknownRealtime"]
        )
        let container = try decoder.container(keyedBy: CodingKeys.self)
        planVersion = try container.decode(String.self, forKey: .planVersion)
        acknowledgeUnknownRealtime = try container.decode(Bool.self, forKey: .acknowledgeUnknownRealtime)
    }
}

/// Terminal outcome of a confirmed device removal (`§1.5, §2.8 #5`).
public struct RemovalResult: Codable, Hashable, Equatable, Sendable {
    public var nodeID: NodeID
    public var publicKeyFingerprint: SHA256Fingerprint
    public var state: DeviceIdentityState
    public var invalidatedShares: [ShareID]
    public var removedAt: ACCTimestamp

    public init(
        nodeID: NodeID,
        publicKeyFingerprint: SHA256Fingerprint,
        state: DeviceIdentityState = .removed,
        invalidatedShares: [ShareID] = [],
        removedAt: ACCTimestamp
    ) {
        self.nodeID = nodeID
        self.publicKeyFingerprint = publicKeyFingerprint
        self.state = state
        self.invalidatedShares = invalidatedShares
        self.removedAt = removedAt
    }

    public func validate() throws {
        guard state == .removed else {
            throw ACCContractError.invalidValue(
                field: "removalResult.state",
                reason: "device removal result must carry terminal state \"removed\""
            )
        }
        try ACCTimestampValidation.requireNonZero(removedAt, field: "removalResult.removedAt")
    }

    private enum CodingKeys: String, CodingKey {
        case nodeID = "nodeId"
        case publicKeyFingerprint
        case state
        case invalidatedShares
        case removedAt
    }

    private static let allowedKeys: Set<String> = [
        "nodeId", "publicKeyFingerprint", "state", "invalidatedShares", "removedAt",
    ]

    public init(from decoder: Decoder) throws {
        _ = try ACCStrictCoding.rejectUnknownKeys(in: decoder, allowed: Self.allowedKeys)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        nodeID = try container.decode(NodeID.self, forKey: .nodeID)
        publicKeyFingerprint = try container.decode(SHA256Fingerprint.self, forKey: .publicKeyFingerprint)
        state = try container.decode(DeviceIdentityState.self, forKey: .state)
        invalidatedShares = try container.decode([ShareID].self, forKey: .invalidatedShares)
        removedAt = try container.decode(ACCTimestamp.self, forKey: .removedAt)
        try validate()
    }
}

// MARK: - CoordinatorHello (`GET /api/v1/hello`, §3.1)

/// Side-effect-free response of `GET /api/v1/hello` (`§3.1`).
public struct CoordinatorHello: Codable, Hashable, Equatable, Sendable {
    public var coordinatorProtocolVersion: String
    public var minClientProtocolVersion: String
    public var capabilities: [String]
    public var serverPublicKeyFingerprint: SHA256Fingerprint

    public init(
        coordinatorProtocolVersion: String,
        minClientProtocolVersion: String,
        capabilities: [String],
        serverPublicKeyFingerprint: SHA256Fingerprint
    ) {
        self.coordinatorProtocolVersion = coordinatorProtocolVersion
        self.minClientProtocolVersion = minClientProtocolVersion
        self.capabilities = capabilities
        self.serverPublicKeyFingerprint = serverPublicKeyFingerprint
    }

    public func validate() throws {
        try ACCProtocolVersion.validate(
            current: coordinatorProtocolVersion,
            minimum: minClientProtocolVersion,
            field: "coordinatorHello.protocolVersion"
        )
    }

    private enum CodingKeys: String, CodingKey {
        case coordinatorProtocolVersion
        case minClientProtocolVersion
        case capabilities
        case serverPublicKeyFingerprint
    }

    private static let allowedKeys: Set<String> = [
        "coordinatorProtocolVersion", "minClientProtocolVersion",
        "capabilities", "serverPublicKeyFingerprint",
    ]

    public init(from decoder: Decoder) throws {
        _ = try ACCStrictCoding.rejectUnknownKeys(in: decoder, allowed: Self.allowedKeys)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        coordinatorProtocolVersion = try container.decode(String.self, forKey: .coordinatorProtocolVersion)
        minClientProtocolVersion = try container.decode(String.self, forKey: .minClientProtocolVersion)
        capabilities = try container.decode([String].self, forKey: .capabilities)
        serverPublicKeyFingerprint = try container.decode(SHA256Fingerprint.self, forKey: .serverPublicKeyFingerprint)
        try validate()
    }
}
