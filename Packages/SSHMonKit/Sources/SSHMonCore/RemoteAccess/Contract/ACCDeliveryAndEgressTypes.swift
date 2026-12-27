import Foundation

// MARK: - P3-04 Bidirectional ApprovalDelivery (`ACC-00-interface.md §5.4`)

/// Binds a P3-04 remote agent approval request to both broker and recipient `OnlineSessionID`s (`§5.4`).
public struct ApprovalDelivery: Codable, Hashable, Equatable, Sendable {
    public var deliveryID: DeliveryID
    public var brokerHostID: LocalHostID
    public var brokerOnlineSessionID: OnlineSessionID
    public var approvalID: String
    public var attemptID: String
    public var actionDigest: SHA256Fingerprint
    public var recipientDeviceID: NodeID
    public var recipientOnlineSessionID: OnlineSessionID
    public var allowedDecisionScope: CanonicalApprovalScope
    public var expiresAt: ACCTimestamp

    public init(
        deliveryID: DeliveryID,
        brokerHostID: LocalHostID,
        brokerOnlineSessionID: OnlineSessionID,
        approvalID: String,
        attemptID: String,
        actionDigest: SHA256Fingerprint,
        recipientDeviceID: NodeID,
        recipientOnlineSessionID: OnlineSessionID,
        allowedDecisionScope: CanonicalApprovalScope,
        expiresAt: ACCTimestamp
    ) {
        self.deliveryID = deliveryID
        self.brokerHostID = brokerHostID
        self.brokerOnlineSessionID = brokerOnlineSessionID
        self.approvalID = approvalID
        self.attemptID = attemptID
        self.actionDigest = actionDigest
        self.recipientDeviceID = recipientDeviceID
        self.recipientOnlineSessionID = recipientOnlineSessionID
        self.allowedDecisionScope = allowedDecisionScope
        self.expiresAt = expiresAt
    }

    public func validate() throws {
        guard !ACCGoString.isBlank(approvalID),
              !ACCGoString.isBlank(attemptID) else {
            throw ACCContractError.invalidValue(
                field: "approvalDelivery",
                reason: "requires non-empty approvalId and attemptId"
            )
        }
        try ACCTimestampValidation.requireNonZero(expiresAt, field: "approvalDelivery.expiresAt")
    }

    /// Reports whether `requested` is permitted without escalating beyond `allowedDecisionScope` (`§5.4`).
    public func allowsDecisionScope(_ requested: CanonicalApprovalScope) -> Bool {
        switch allowedDecisionScope {
        case .once:
            requested == .once
        case .workspace:
            requested == .once || requested == .workspace
        }
    }

    private enum CodingKeys: String, CodingKey {
        case deliveryID = "deliveryId"
        case brokerHostID = "brokerHostId"
        case brokerOnlineSessionID = "brokerOnlineSessionId"
        case approvalID = "approvalId"
        case attemptID = "attemptId"
        case actionDigest
        case recipientDeviceID = "recipientDeviceId"
        case recipientOnlineSessionID = "recipientOnlineSessionId"
        case allowedDecisionScope
        case expiresAt
    }

    private static let allowedKeys: Set<String> = [
        "deliveryId", "brokerHostId", "brokerOnlineSessionId",
        "approvalId", "attemptId", "actionDigest",
        "recipientDeviceId", "recipientOnlineSessionId",
        "allowedDecisionScope", "expiresAt",
    ]

    public init(from decoder: Decoder) throws {
        let raw = try ACCStrictCoding.rejectUnknownKeys(in: decoder, allowed: Self.allowedKeys)
        try ACCStrictCoding.rejectNullKeys(in: raw)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        deliveryID = try container.decode(DeliveryID.self, forKey: .deliveryID)
        brokerHostID = try container.decode(LocalHostID.self, forKey: .brokerHostID)
        brokerOnlineSessionID = try container.decode(OnlineSessionID.self, forKey: .brokerOnlineSessionID)
        approvalID = try container.decode(String.self, forKey: .approvalID)
        attemptID = try container.decode(String.self, forKey: .attemptID)
        actionDigest = try container.decode(SHA256Fingerprint.self, forKey: .actionDigest)
        recipientDeviceID = try container.decode(NodeID.self, forKey: .recipientDeviceID)
        recipientOnlineSessionID = try container.decode(OnlineSessionID.self, forKey: .recipientOnlineSessionID)
        allowedDecisionScope = try container.decode(CanonicalApprovalScope.self, forKey: .allowedDecisionScope)
        expiresAt = try container.decode(ACCTimestamp.self, forKey: .expiresAt)
        try validate()
    }
}

// MARK: - Egress Decision & Connection Scope Key (`§4.3, §5.1`)

/// Classifies every outbound network dial for centralized `HARD-P0-5` egress policy (`§4.3`).
public enum EgressPurpose: String, Codable, CaseIterable, Hashable, Equatable, Sendable {
    case directSSH
    case meshPeer
    case coordination
    case relayUDP
    case relayWSS
    case stun
    case dns
}

/// Specifies how a socket binds relative to TUN/VPN interfaces (`§4.3`).
public enum EgressMode: String, Codable, CaseIterable, Hashable, Equatable, Sendable {
    case bypassStrict
    case bypassBestEffort
    case directOS
}

/// Result returned by `EgressPolicy.ResolveDialPolicy` (`§4.3`).
public struct DialEgressDecision: Codable, Hashable, Equatable, Sendable {
    public var mode: EgressMode
    public var allowPublicDNSFallback: Bool
    public var allowPublicSTUN: Bool
    public var allowCoordinatorSTUN: Bool
    public var canonicalHostKey: String?

    public init(
        mode: EgressMode,
        allowPublicDNSFallback: Bool = false,
        allowPublicSTUN: Bool = false,
        allowCoordinatorSTUN: Bool = true,
        canonicalHostKey: String? = nil
    ) {
        self.mode = mode
        self.allowPublicDNSFallback = allowPublicDNSFallback
        self.allowPublicSTUN = allowPublicSTUN
        self.allowCoordinatorSTUN = allowCoordinatorSTUN
        self.canonicalHostKey = canonicalHostKey
    }

    public func validate(for purpose: EgressPurpose) throws {
        let hostKey = canonicalHostKey ?? ""
        if purpose == .directSSH {
            guard !ACCGoString.isBlank(hostKey) else {
                throw ACCContractError.invalidValue(
                    field: "canonicalHostKey",
                    reason: "directSSH egress decision requires canonicalHostKey"
                )
            }
        } else if !hostKey.isEmpty {
            throw ACCContractError.invalidValue(
                field: "canonicalHostKey",
                reason: "egress purpose \"\(purpose.rawValue)\" must not set canonicalHostKey"
            )
        }
    }

    private enum CodingKeys: String, CodingKey {
        case mode
        case allowPublicDNSFallback = "allowPublicDnsFallback"
        case allowPublicSTUN = "allowPublicStun"
        case allowCoordinatorSTUN = "allowCoordinatorStun"
        case canonicalHostKey
    }

    private static let allowedKeys: Set<String> = [
        "mode", "allowPublicDnsFallback", "allowPublicStun",
        "allowCoordinatorStun", "canonicalHostKey",
    ]

    public init(from decoder: Decoder) throws {
        let raw = try ACCStrictCoding.rejectUnknownKeys(in: decoder, allowed: Self.allowedKeys)
        try ACCStrictCoding.rejectNullKeys(in: raw)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        mode = try container.decode(EgressMode.self, forKey: .mode)
        allowPublicDNSFallback = try container.decode(Bool.self, forKey: .allowPublicDNSFallback)
        allowPublicSTUN = try container.decode(Bool.self, forKey: .allowPublicSTUN)
        allowCoordinatorSTUN = try container.decode(Bool.self, forKey: .allowCoordinatorSTUN)
        canonicalHostKey = try container.decodeIfPresent(String.self, forKey: .canonicalHostKey)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(mode, forKey: .mode)
        try container.encode(allowPublicDNSFallback, forKey: .allowPublicDNSFallback)
        try container.encode(allowPublicSTUN, forKey: .allowPublicSTUN)
        try container.encode(allowCoordinatorSTUN, forKey: .allowCoordinatorSTUN)
        if let canonicalHostKey, !canonicalHostKey.isEmpty {
            try container.encode(canonicalHostKey, forKey: .canonicalHostKey)
        }
    }
}

/// Distinguishes local direct connections from Mesh-dependent ones (`§5.1`).
public enum ConnectionScopeKind: String, Codable, CaseIterable, Hashable, Equatable, Sendable {
    case local
    case mesh
}

/// Pure hashable value type used as a `ConnKey` prefix (`§5.1`).
/// Uses `ImmutableUserID` so scope keys compare and hash exact UTF-8 bytes across accounts.
public struct ConnScopeKey: Codable, Hashable, Equatable, Sendable {
    public var kind: ConnectionScopeKind
    public var localHostID: LocalHostID
    public var serverFingerprint: SHA256Fingerprint?
    public var userID: ImmutableUserID?
    public var onlineSessionID: OnlineSessionID?

    public init(
        kind: ConnectionScopeKind,
        localHostID: LocalHostID,
        serverFingerprint: SHA256Fingerprint? = nil,
        userID: ImmutableUserID? = nil,
        onlineSessionID: OnlineSessionID? = nil
    ) {
        self.kind = kind
        self.localHostID = localHostID
        self.serverFingerprint = serverFingerprint
        self.userID = userID
        self.onlineSessionID = onlineSessionID
    }

    public static func local(localHostID: LocalHostID) -> ConnScopeKey {
        ConnScopeKey(kind: .local, localHostID: localHostID)
    }

    public static func mesh(
        localHostID: LocalHostID,
        principal: MeshPrincipal,
        onlineSessionID: OnlineSessionID
    ) -> ConnScopeKey {
        ConnScopeKey(
            kind: .mesh,
            localHostID: localHostID,
            serverFingerprint: principal.serverFingerprint,
            userID: principal.userID,
            onlineSessionID: onlineSessionID
        )
    }

    public func validate() throws {
        switch kind {
        case .local:
            guard serverFingerprint == nil, userID == nil, onlineSessionID == nil else {
                throw ACCContractError.invalidValue(
                    field: "connScopeKey",
                    reason: "local connScopeKey must not set serverFingerprint, userId, or onlineSessionId"
                )
            }
        case .mesh:
            guard serverFingerprint != nil else {
                throw ACCContractError.invalidValue(field: "connScopeKey.serverFingerprint", reason: "mesh connScopeKey requires valid serverFingerprint")
            }
            guard userID != nil else {
                throw ACCContractError.invalidValue(field: "connScopeKey.userId", reason: "mesh connScopeKey requires valid userId")
            }
            guard onlineSessionID != nil else {
                throw ACCContractError.invalidValue(field: "connScopeKey.onlineSessionId", reason: "mesh connScopeKey requires valid onlineSessionId")
            }
        }
    }

    private enum CodingKeys: String, CodingKey {
        case kind
        case localHostID = "localHostId"
        case serverFingerprint
        case userID = "userId"
        case onlineSessionID = "onlineSessionId"
    }

    private static let allowedKeys: Set<String> = [
        "kind", "localHostId", "serverFingerprint", "userId", "onlineSessionId",
    ]

    public init(from decoder: Decoder) throws {
        let raw = try ACCStrictCoding.rejectUnknownKeys(in: decoder, allowed: Self.allowedKeys)
        try ACCStrictCoding.rejectNullKeys(in: raw)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        kind = try container.decode(ConnectionScopeKind.self, forKey: .kind)
        localHostID = try container.decode(LocalHostID.self, forKey: .localHostID)
        serverFingerprint = try container.decodeIfPresent(SHA256Fingerprint.self, forKey: .serverFingerprint)
        userID = try container.decodeIfPresent(ImmutableUserID.self, forKey: .userID)
        onlineSessionID = try container.decodeIfPresent(OnlineSessionID.self, forKey: .onlineSessionID)
        try validate()
    }
}
