import Foundation

/// Collaborative access mode applied to a shared session (`GET/PUT /api/v1/shares/{id}/collab`).
public enum ShareCollabMode: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case readonlySpectate = "readonly_spectate"
    case collabApprove = "collab_approve"
}

/// Validation errors raised by `ShareCollabPolicy.validated()`.
public enum ShareCollabPolicyError: Error, LocalizedError, Equatable, Hashable, Sendable {
    case emptyShareId
    case tierCApprovalForbidden

    public var errorDescription: String? {
        switch self {
        case .emptyShareId:
            return "Share ID must not be empty."
        case .tierCApprovalForbidden:
            return "Tier C approval cannot be delegated to collaborative share sessions (invariant N8)."
        }
    }
}

/// Fail-closed collaborative policy for a shared terminal/agent session.
/// Per invariant N8, `effectiveAllowsTierC` is strictly `false` at all times, and
/// `readonlySpectate` disables PTY input and all approval tiers.
public struct ShareCollabPolicy: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var shareId: String
    public var mode: ShareCollabMode
    public var allowApprovalTierA: Bool
    public var allowApprovalTierB: Bool
    public var allowApprovalTierC: Bool
    public var updatedAtUnixMs: Int64

    public var id: String { shareId }

    /// Fail-closed: neither `readonly_spectate` nor `collab_approve` delegates raw PTY input.
    public var effectiveAllowsPTYInput: Bool { false }
    public var effectiveAllowsTierA: Bool { mode == .collabApprove && allowApprovalTierA }
    public var effectiveAllowsTierB: Bool { mode == .collabApprove && allowApprovalTierB }
    /// Non-overridable security invariant N8: Tier C always requires the owner's Ed25519 approval.
    public var effectiveAllowsTierC: Bool { false }

    public init(
        shareId: String,
        mode: ShareCollabMode = .readonlySpectate,
        allowApprovalTierA: Bool = false,
        allowApprovalTierB: Bool = false,
        allowApprovalTierC: Bool = false,
        updatedAtUnixMs: Int64 = 0
    ) {
        self.shareId = shareId
        self.mode = mode
        let isCollab = mode == .collabApprove
        self.allowApprovalTierA = isCollab && allowApprovalTierA
        self.allowApprovalTierB = isCollab && allowApprovalTierB
        _ = allowApprovalTierC
        self.allowApprovalTierC = false
        self.updatedAtUnixMs = updatedAtUnixMs
    }

    /// Rejects empty `shareId` or post-init attempts to set `allowApprovalTierC = true`,
    /// and forces Tier A/B off when `mode == .readonlySpectate`.
    public func validated() throws -> ShareCollabPolicy {
        guard !shareId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ShareCollabPolicyError.emptyShareId
        }
        guard !allowApprovalTierC else {
            throw ShareCollabPolicyError.tierCApprovalForbidden
        }
        return ShareCollabPolicy(
            shareId: shareId,
            mode: mode,
            allowApprovalTierA: mode == .collabApprove && allowApprovalTierA,
            allowApprovalTierB: mode == .collabApprove && allowApprovalTierB,
            allowApprovalTierC: false,
            updatedAtUnixMs: updatedAtUnixMs
        )
    }

    private enum CodingKeys: String, CodingKey {
        case shareId, mode, allowApprovalTierA, allowApprovalTierB, allowApprovalTierC, updatedAtUnixMs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedId = try c.decode(String.self, forKey: .shareId)
        let decodedMode = try c.decodeIfPresent(ShareCollabMode.self, forKey: .mode) ?? .readonlySpectate
        let tierA = try c.decodeIfPresent(Bool.self, forKey: .allowApprovalTierA) ?? false
        let tierB = try c.decodeIfPresent(Bool.self, forKey: .allowApprovalTierB) ?? false
        let updated = try c.decodeIfPresent(Int64.self, forKey: .updatedAtUnixMs) ?? 0
        self.init(
            shareId: decodedId,
            mode: decodedMode,
            allowApprovalTierA: tierA,
            allowApprovalTierB: tierB,
            allowApprovalTierC: false,
            updatedAtUnixMs: updated
        )
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(shareId, forKey: .shareId)
        try c.encode(mode, forKey: .mode)
        try c.encode(effectiveAllowsTierA, forKey: .allowApprovalTierA)
        try c.encode(effectiveAllowsTierB, forKey: .allowApprovalTierB)
        try c.encode(false, forKey: .allowApprovalTierC)
        try c.encode(updatedAtUnixMs, forKey: .updatedAtUnixMs)
    }
}

/// Multi-region relay endpoint descriptor returned by `GET /api/v1/relays/recommended`.
public struct RelayRegionInfo: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String
    public var regionCode: String
    public var displayName: String
    public var endpointUrl: String
    public var udpRelayHost: String
    public var udpRelayPort: Int
    public var weight: Int
    public var healthy: Bool
    public var activeSessions: Int
    public var rttMsHint: Int
    public var updatedAtUnixMs: Int64

    public init(
        id: String,
        regionCode: String,
        displayName: String = "",
        endpointUrl: String = "",
        udpRelayHost: String = "",
        udpRelayPort: Int = 0,
        weight: Int = 100,
        healthy: Bool = true,
        activeSessions: Int = 0,
        rttMsHint: Int = 0,
        updatedAtUnixMs: Int64 = 0
    ) {
        self.id = id
        self.regionCode = regionCode
        self.displayName = displayName
        self.endpointUrl = endpointUrl
        self.udpRelayHost = udpRelayHost
        self.udpRelayPort = udpRelayPort
        self.weight = weight
        self.healthy = healthy
        self.activeSessions = max(0, activeSessions)
        self.rttMsHint = max(0, rttMsHint)
        self.updatedAtUnixMs = updatedAtUnixMs
    }

    /// Deterministic ordering matching server `GET /api/v1/relays/recommended`:
    /// `healthy DESC`, `weight DESC`, `rttMsHint ASC`, `regionCode ASC` (then `id ASC`).
    public static func sortRecommended(_ regions: [RelayRegionInfo]) -> [RelayRegionInfo] {
        regions.sorted { lhs, rhs in
            if lhs.healthy != rhs.healthy { return lhs.healthy && !rhs.healthy }
            if lhs.weight != rhs.weight { return lhs.weight > rhs.weight }
            if lhs.rttMsHint != rhs.rttMsHint { return lhs.rttMsHint < rhs.rttMsHint }
            if lhs.regionCode != rhs.regionCode { return lhs.regionCode < rhs.regionCode }
            return lhs.id < rhs.id
        }
    }

    private enum CodingKeys: String, CodingKey {
        case id, regionCode, displayName, endpointUrl, udpRelayHost, udpRelayPort
        case weight, healthy, activeSessions, rttMsHint, updatedAtUnixMs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        regionCode = try c.decode(String.self, forKey: .regionCode)
        displayName = try c.decodeIfPresent(String.self, forKey: .displayName) ?? ""
        endpointUrl = try c.decodeIfPresent(String.self, forKey: .endpointUrl) ?? ""
        udpRelayHost = try c.decodeIfPresent(String.self, forKey: .udpRelayHost) ?? ""
        udpRelayPort = try c.decodeIfPresent(Int.self, forKey: .udpRelayPort) ?? 0
        weight = try c.decodeIfPresent(Int.self, forKey: .weight) ?? 0
        healthy = try c.decodeIfPresent(Bool.self, forKey: .healthy) ?? false
        activeSessions = max(0, try c.decodeIfPresent(Int.self, forKey: .activeSessions) ?? 0)
        rttMsHint = max(0, try c.decodeIfPresent(Int.self, forKey: .rttMsHint) ?? 0)
        updatedAtUnixMs = try c.decodeIfPresent(Int64.self, forKey: .updatedAtUnixMs) ?? 0
    }
}

/// Supported bi-directional read-only triage webhook connector providers.
public enum ConnectorProvider: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case slack = "slack"
    case linear = "linear"
}

/// Non-secret connector configuration status returned by `GET /api/v1/teams/{id}/connectors`.
public struct ConnectorStatus: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var provider: ConnectorProvider
    public var configured: Bool
    public var teamId: String
    public var lastEventAtUnixMs: Int64
    public var lastStatus: String

    public var id: String { "\(teamId):\(provider.rawValue)" }

    public init(
        provider: ConnectorProvider,
        configured: Bool = false,
        teamId: String = "",
        lastEventAtUnixMs: Int64 = 0,
        lastStatus: String = ""
    ) {
        self.provider = provider
        self.configured = configured
        self.teamId = teamId
        self.lastEventAtUnixMs = lastEventAtUnixMs
        self.lastStatus = lastStatus
    }

    private enum CodingKeys: String, CodingKey {
        case provider, configured, teamId, lastEventAtUnixMs, lastStatus
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        provider = try c.decode(ConnectorProvider.self, forKey: .provider)
        configured = try c.decodeIfPresent(Bool.self, forKey: .configured) ?? false
        teamId = try c.decodeIfPresent(String.self, forKey: .teamId) ?? ""
        lastEventAtUnixMs = try c.decodeIfPresent(Int64.self, forKey: .lastEventAtUnixMs) ?? 0
        lastStatus = try c.decodeIfPresent(String.self, forKey: .lastStatus) ?? ""
    }
}
