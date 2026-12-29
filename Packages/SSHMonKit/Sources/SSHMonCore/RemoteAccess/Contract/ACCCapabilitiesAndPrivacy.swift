import Foundation

// MARK: - Frozen Capabilities & Policy (`ACC-00-interface.md §2.2`)

/// Frozen 9 wire capability IDs across the 8 product capability groups (`§2.2`).
public enum RemoteCapability: String, Codable, CaseIterable, Hashable, Comparable, Sendable {
    case metricsLive = "metrics.live"
    case terminalObserve = "terminal.observe"
    case terminalOperate = "terminal.operate"
    case terminalManage = "terminal.manage"
    case filesSFTP = "files.sftp"
    case hostSSH = "host.ssh"
    case portForward = "port.forward"
    case lanAccess = "lan.access"
    case agentApprove = "agent.approve"

    public static func < (lhs: RemoteCapability, rhs: RemoteCapability) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    /// `metrics.live` is strictly `allow | deny` and must never trigger confirmation dialogs (`§2.2`).
    public var allowsAsk: Bool {
        self != .metricsLive
    }

    /// Single-session share permits only `terminal.observe` and `terminal.operate` (`§2.2, D9`).
    public var allowedInSingleSessionShare: Bool {
        self == .terminalObserve || self == .terminalOperate
    }

    /// Frozen first-account local policy default (`§2.2`).
    public var defaultFirstAccountDecision: CapabilityDecision {
        switch self {
        case .metricsLive, .hostSSH, .lanAccess:
            .deny
        case .terminalObserve, .terminalOperate, .terminalManage, .filesSFTP, .portForward, .agentApprove:
            .ask
        }
    }

    /// Expands capability implications per `§2.2`:
    /// `terminal.operate` implies `terminal.observe`; `terminal.manage` does NOT imply `terminal.operate`.
    public static func expand(_ requested: [RemoteCapability]) throws -> [RemoteCapability] {
        guard !requested.isEmpty else {
            throw ACCContractError.invalidValue(field: "capabilities", reason: "at least one capability is required")
        }
        var expanded: Set<RemoteCapability> = []
        expanded.reserveCapacity(requested.count + 1)
        for cap in requested {
            expanded.insert(cap)
            if cap == .terminalOperate {
                expanded.insert(.terminalObserve)
            }
        }
        return expanded.sorted()
    }
}

/// Per-account local capability policy decision (`allow | ask | deny`, `§2.2`).
public enum CapabilityDecision: String, Codable, CaseIterable, Hashable, Equatable, Sendable {
    case allow
    case ask
    case deny

    /// Enforces that `metrics.live` cannot use `.ask` (`§2.2`).
    public func validate(for capability: RemoteCapability) throws {
        if self == .ask && !capability.allowsAsk {
            throw ACCContractError.invalidValue(
                field: "capabilityDecision",
                reason: "capability \"\(capability.rawValue)\" does not allow policy mode \"ask\""
            )
        }
    }
}

/// Per-account local capability policy table and `DENY > ASK > ALLOW` intersection evaluator (`§2.2`).
public struct CapabilityPolicy: Codable, Hashable, Equatable, Sendable {
    public var decisions: [RemoteCapability: CapabilityDecision]

    public static let firstAccountDefault = CapabilityPolicy(
        decisions: Dictionary(
            uniqueKeysWithValues: RemoteCapability.allCases.map { ($0, $0.defaultFirstAccountDecision) }
        )
    )

    public init(decisions: [RemoteCapability: CapabilityDecision]) {
        self.decisions = decisions
    }

    /// Fail-closed lookup: unconfigured capabilities default to `.deny`.
    public func decision(for capability: RemoteCapability) -> CapabilityDecision {
        decisions[capability] ?? .deny
    }

    public func validate() throws {
        for (capability, decision) in decisions {
            try decision.validate(for: capability)
        }
    }

    /// Evaluates the frozen `§2.2` 3-step intersection rule (`DENY > ASK > ALLOW`) after dependency expansion.
    public func evaluate(
        requested: [RemoteCapability],
        requireConfirmEachTime: Bool = false,
        alwaysAllowed: Set<RemoteCapability> = []
    ) throws -> CapabilityDecision {
        try validate()
        let expanded = try RemoteCapability.expand(requested)
        var requiresAsk = false
        for cap in expanded {
            let local = decision(for: cap)
            if local == .deny {
                return .deny
            }
            if requireConfirmEachTime {
                guard cap.allowsAsk else { return .deny }
                requiresAsk = true
            } else if local == .ask && !alwaysAllowed.contains(cap) {
                requiresAsk = true
            }
        }
        return requiresAsk ? .ask : .allow
    }
}

// MARK: - Privacy Mode, Relay Wake, Share Recipient & Scope Key (`§2.6, §2.8 #4, §4.1`)

/// Controls candidate address disclosure and direct vs relay-only transport (`§4.1`).
public enum PrivacyMode: String, Codable, CaseIterable, Hashable, Equatable, Sendable {
    case standard
    case relayOnly
}

/// Request payload for `PUT /api/v1/nodes/{nodeId}/privacy-mode` (`§4.1`).
public struct PrivacyModeUpdateRequest: Codable, Hashable, Equatable, Sendable {
    public var privacyMode: PrivacyMode
    public var privacyRevision: UInt64

    public init(privacyMode: PrivacyMode, privacyRevision: UInt64) {
        self.privacyMode = privacyMode
        self.privacyRevision = privacyRevision
    }

    public func validate() throws {
        guard privacyRevision > 0 else {
            throw ACCContractError.invalidValue(field: "privacyRevision", reason: "must be > 0")
        }
    }

    public init(from decoder: Decoder) throws {
        _ = try ACCStrictCoding.rejectUnknownKeys(in: decoder, allowed: ["privacyMode", "privacyRevision"])
        let container = try decoder.container(keyedBy: CodingKeys.self)
        privacyMode = try container.decode(PrivacyMode.self, forKey: .privacyMode)
        privacyRevision = try container.decode(UInt64.self, forKey: .privacyRevision)
        try validate()
    }
}

/// Address-free `relay_wake` signaling payload (`§4.1`).
public struct RelayWakeSignal: Codable, Hashable, Equatable, Sendable {
    public var targetNodeID: NodeID
    public var onlineSessionID: OnlineSessionID

    public init(targetNodeID: NodeID, onlineSessionID: OnlineSessionID) {
        self.targetNodeID = targetNodeID
        self.onlineSessionID = onlineSessionID
    }

    private enum CodingKeys: String, CodingKey {
        case targetNodeID = "targetNodeId"
        case onlineSessionID = "onlineSessionId"
    }

    public init(from decoder: Decoder) throws {
        _ = try ACCStrictCoding.rejectUnknownKeys(in: decoder, allowed: ["targetNodeId", "onlineSessionId"])
        let container = try decoder.container(keyedBy: CodingKeys.self)
        targetNodeID = try container.decode(NodeID.self, forKey: .targetNodeID)
        onlineSessionID = try container.decode(OnlineSessionID.self, forKey: .onlineSessionID)
    }
}

/// Four-state share recipient lifecycle (`§2.8 #4`).
public enum ShareRecipientState: String, Codable, CaseIterable, Hashable, Equatable, Sendable {
    case active
    case left
    case revoked
    case shareRevoked
}

/// Identifies one non-expandable capability + resource slice inside an `Access` (`§2.6`).
public struct AccessScopeKey: Codable, Hashable, Equatable, Sendable {
    public var capability: RemoteCapability
    public var resourceHash: String

    public init(capability: RemoteCapability, resourceHash: String) {
        self.capability = capability
        self.resourceHash = resourceHash
    }
}

// MARK: - Transport Negotiation & Diagnostics (`PEER_HELLO` / `PING_DIAG`, §2.3)

/// Minimal `PEER_HELLO` response payload carrying negotiated protocol handshake and host instance ID (`§2.3`).
public struct PeerHello: Codable, Hashable, Equatable, Sendable {
    public var `protocol`: AirTTYProtocolHandshake
    public var instanceID: String

    public init(protocol: AirTTYProtocolHandshake, instanceID: String) {
        self.`protocol` = `protocol`
        self.instanceID = instanceID
    }

    public func validate() throws {
        try ACCProtocolVersion.validate(
            current: `protocol`.protocolVersion,
            minimum: `protocol`.minProtocolVersion,
            field: "peerHello.protocol"
        )
        guard !ACCGoString.isBlank(instanceID) else {
            throw ACCContractError.invalidValue(field: "peerHello.instanceId", reason: "is required")
        }
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(`protocol`.protocolVersion)
        hasher.combine(`protocol`.minProtocolVersion)
        hasher.combine(`protocol`.clientKind)
        hasher.combine(`protocol`.clientVersion)
        hasher.combine(`protocol`.capabilities)
        hasher.combine(instanceID)
    }

    private enum CodingKeys: String, CodingKey {
        case `protocol`
        case instanceID = "instanceId"
    }

    public init(from decoder: Decoder) throws {
        _ = try ACCStrictCoding.rejectUnknownKeys(in: decoder, allowed: ["protocol", "instanceId"])
        let container = try decoder.container(keyedBy: CodingKeys.self)
        `protocol` = try container.decode(AirTTYProtocolHandshake.self, forKey: .protocol)
        instanceID = try container.decode(String.self, forKey: .instanceID)
        try validate()
    }
}

/// Minimal `PING_DIAG` round-trip probe carrying zero business metadata (`§2.3`).
public struct PingDiag: Codable, Hashable, Equatable, Sendable {
    public var clientTime: Int64
    public var serverTime: Int64?

    public init(clientTime: Int64, serverTime: Int64? = nil) {
        self.clientTime = clientTime
        self.serverTime = serverTime
    }

    public init(from decoder: Decoder) throws {
        _ = try ACCStrictCoding.rejectUnknownKeys(in: decoder, allowed: ["clientTime", "serverTime"])
        let container = try decoder.container(keyedBy: CodingKeys.self)
        clientTime = try container.decode(Int64.self, forKey: .clientTime)
        serverTime = try container.decodeIfPresent(Int64.self, forKey: .serverTime)
    }
}
