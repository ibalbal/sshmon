import Foundation

/// Role-based access control levels for AirTTY teams (`mesh/server/team_models.go`).
/// Ordered strictly by ascending privilege rank (`viewer < approver < operator < admin < owner`).
public enum TeamRole: String, Codable, CaseIterable, Comparable, Equatable, Hashable, Sendable {
    case viewer = "viewer"
    case approver = "approver"
    case `operator` = "operator"
    case admin = "admin"
    case owner = "owner"

    public var privilegeRank: Int {
        switch self {
        case .viewer: return 1
        case .approver: return 2
        case .operator: return 3
        case .admin: return 4
        case .owner: return 5
        }
    }

    public static func < (lhs: TeamRole, rhs: TeamRole) -> Bool {
        lhs.privilegeRank < rhs.privilegeRank
    }

    public var canManageMembers: Bool { self == .owner || self == .admin }
    public var canExportAudit: Bool { self == .owner || self == .admin }
    public var canManageConnectors: Bool { self == .owner || self == .admin }
    public var canOperateSessions: Bool { self >= .operator }
    public var canApproveGates: Bool { self == .owner || self == .admin || self == .approver }

    /// Returns whether this actor role may grant `role` when adding a team member.
    public func canGrant(_ role: TeamRole) -> Bool {
        switch self {
        case .owner: return true
        case .admin: return role < .admin
        case .operator, .approver, .viewer: return false
        }
    }

    /// Fail-closed RBAC check for changing a member's role:
    /// `owner` may adjust any role (server/transaction still blocks demoting the sole `owner`);
    /// `admin` cannot touch `owner` or peer `admin` members, nor assign `owner`/`admin`.
    public func canModify(target: TeamRole, newRole: TeamRole) -> Bool {
        switch self {
        case .owner:
            return true
        case .admin:
            return target < .admin && newRole < .admin
        case .operator, .approver, .viewer:
            return false
        }
    }

    /// Team-state-aware role change check that also blocks demoting the sole `owner`.
    public func canModify(target: TeamRole, newRole: TeamRole, ownerCount: Int) -> Bool {
        guard canModify(target: target, newRole: newRole) else { return false }
        if target == .owner && newRole != .owner && ownerCount <= 1 {
            return false
        }
        return true
    }

    /// Returns whether this actor role may remove a member with `target` role.
    public func canRemove(target: TeamRole, ownerCount: Int) -> Bool {
        switch self {
        case .owner:
            return !(target == .owner && ownerCount <= 1)
        case .admin:
            return target < .admin
        case .operator, .approver, .viewer:
            return false
        }
    }
}

/// Summary descriptor for an AirTTY team returned by `GET /api/v1/teams`.
public struct TeamSummary: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var slug: String
    public var myRole: TeamRole
    public var memberCount: Int
    public var createdAtUnixMs: Int64

    public init(
        id: String,
        name: String,
        slug: String,
        myRole: TeamRole,
        memberCount: Int = 1,
        createdAtUnixMs: Int64 = 0
    ) {
        self.id = id
        self.name = name
        self.slug = slug
        self.myRole = myRole
        self.memberCount = max(0, memberCount)
        self.createdAtUnixMs = createdAtUnixMs
    }

    /// Validates team slug strictly against `^[a-z0-9][a-z0-9-]{1,47}$` (ASCII, 2..48 bytes).
    public static func isValidSlug(_ raw: String) -> Bool {
        let bytes = Array(raw.utf8)
        guard (2...48).contains(bytes.count), isLowerAlphaNum(bytes[0]) else { return false }
        return bytes.dropFirst().allSatisfy { isLowerAlphaNum($0) || $0 == 0x2D }
    }

    /// Validates display name length (`1...80` trimmed Unicode scalars, matching Go `utf8.RuneCountInString`).
    public static func isValidName(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...80).contains(trimmed.unicodeScalars.count) else { return false }
        return !StructuredTranscriptSanitizer.containsForbiddenControlScalars(trimmed, allowNewlines: false)
    }

    private static func isLowerAlphaNum(_ b: UInt8) -> Bool {
        (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39)
    }
}

/// Member record returned by `GET /api/v1/teams/{id}/members`.
public struct TeamMemberRecord: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String
    public var teamId: String
    public var userId: String
    public var username: String
    public var role: TeamRole
    public var addedByUserId: String
    public var createdAtUnixMs: Int64

    public init(
        id: String,
        teamId: String,
        userId: String,
        username: String,
        role: TeamRole,
        addedByUserId: String = "",
        createdAtUnixMs: Int64 = 0
    ) {
        self.id = id
        self.teamId = teamId
        self.userId = userId
        self.username = username
        self.role = role
        self.addedByUserId = addedByUserId
        self.createdAtUnixMs = createdAtUnixMs
    }

    private enum CodingKeys: String, CodingKey {
        case id, teamId, userId, username, role, addedByUserId, createdAtUnixMs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        teamId = try c.decode(String.self, forKey: .teamId)
        userId = try c.decode(String.self, forKey: .userId)
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
        role = try c.decode(TeamRole.self, forKey: .role)
        addedByUserId = try c.decodeIfPresent(String.self, forKey: .addedByUserId) ?? ""
        createdAtUnixMs = try c.decodeIfPresent(Int64.self, forKey: .createdAtUnixMs) ?? 0
    }
}

/// Single tamper-evident SHA-256 hash-chained team audit log entry.
public struct TeamAuditEntry: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var seq: Int64
    public var id: String
    public var teamId: String
    public var actorUserId: String
    public var actorUsername: String
    public var action: String
    public var targetType: String
    public var targetId: String
    public var summaryRedacted: String
    public var prevHash: String
    public var entryHash: String
    public var createdAtUnixMs: Int64

    public init(
        seq: Int64,
        id: String,
        teamId: String,
        actorUserId: String = "",
        actorUsername: String = "",
        action: String,
        targetType: String = "",
        targetId: String = "",
        summaryRedacted: String = "",
        prevHash: String,
        entryHash: String,
        createdAtUnixMs: Int64
    ) {
        self.seq = seq
        self.id = id
        self.teamId = teamId
        self.actorUserId = actorUserId
        self.actorUsername = actorUsername
        self.action = action
        self.targetType = targetType
        self.targetId = targetId
        self.summaryRedacted = summaryRedacted
        self.prevHash = prevHash
        self.entryHash = entryHash
        self.createdAtUnixMs = createdAtUnixMs
    }

    private enum CodingKeys: String, CodingKey {
        case seq, id, teamId, actorUserId, actorUsername, action
        case targetType, targetId, summaryRedacted, prevHash, entryHash, createdAtUnixMs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        seq = try c.decode(Int64.self, forKey: .seq)
        id = try c.decode(String.self, forKey: .id)
        teamId = try c.decode(String.self, forKey: .teamId)
        actorUserId = try c.decodeIfPresent(String.self, forKey: .actorUserId) ?? ""
        actorUsername = try c.decodeIfPresent(String.self, forKey: .actorUsername) ?? ""
        action = try c.decode(String.self, forKey: .action)
        targetType = try c.decodeIfPresent(String.self, forKey: .targetType) ?? ""
        targetId = try c.decodeIfPresent(String.self, forKey: .targetId) ?? ""
        summaryRedacted = try c.decodeIfPresent(String.self, forKey: .summaryRedacted) ?? ""
        prevHash = try c.decodeIfPresent(String.self, forKey: .prevHash) ?? ""
        entryHash = try c.decodeIfPresent(String.self, forKey: .entryHash) ?? ""
        createdAtUnixMs = try c.decodeIfPresent(Int64.self, forKey: .createdAtUnixMs) ?? 0
    }
}

/// Integrity verification summary returned by `GET /api/v1/teams/{id}/audit/verify`
/// or produced locally by `AuditChainLocalVerifier`.
public struct AuditChainVerification: Codable, Equatable, Hashable, Sendable {
    public var teamId: String
    public var valid: Bool
    public var checkedCount: Int
    public var headSeq: Int64
    public var headHash: String
    public var firstBrokenSeq: Int64
    public var error: String?

    public init(
        teamId: String,
        valid: Bool,
        checkedCount: Int,
        headSeq: Int64,
        headHash: String,
        firstBrokenSeq: Int64 = 0,
        error: String? = nil
    ) {
        self.teamId = teamId
        self.valid = valid
        self.checkedCount = max(0, checkedCount)
        self.headSeq = max(0, headSeq)
        self.headHash = headHash
        self.firstBrokenSeq = max(0, firstBrokenSeq)
        let trimmedErr = error?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.error = (trimmedErr?.isEmpty == false) ? trimmedErr : nil
    }

    private enum CodingKeys: String, CodingKey {
        case teamId, valid, checkedCount, headSeq, headHash, firstBrokenSeq, error
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        teamId = try c.decode(String.self, forKey: .teamId)
        valid = try c.decode(Bool.self, forKey: .valid)
        checkedCount = max(0, try c.decodeIfPresent(Int.self, forKey: .checkedCount) ?? 0)
        headSeq = max(0, try c.decodeIfPresent(Int64.self, forKey: .headSeq) ?? 0)
        headHash = try c.decodeIfPresent(String.self, forKey: .headHash) ?? ""
        firstBrokenSeq = max(0, try c.decodeIfPresent(Int64.self, forKey: .firstBrokenSeq) ?? 0)
        let rawError = try c.decodeIfPresent(String.self, forKey: .error)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        error = (rawError?.isEmpty == false) ? rawError : nil
    }
}

// MARK: - Server Wire Response Wrappers

public struct TeamsResponse: Codable, Equatable, Hashable, Sendable {
    public var teams: [TeamSummary]
    public init(teams: [TeamSummary] = []) { self.teams = teams }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        teams = try c.decodeIfPresent([TeamSummary].self, forKey: .teams) ?? []
    }
}

public struct TeamMembersResponse: Codable, Equatable, Hashable, Sendable {
    public var members: [TeamMemberRecord]
    public init(members: [TeamMemberRecord] = []) { self.members = members }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        members = try c.decodeIfPresent([TeamMemberRecord].self, forKey: .members) ?? []
    }
}

public struct TeamAuditResponse: Codable, Equatable, Hashable, Sendable {
    public var entries: [TeamAuditEntry]
    public var nextBeforeSeq: Int64
    public init(entries: [TeamAuditEntry] = [], nextBeforeSeq: Int64 = 0) {
        self.entries = entries
        self.nextBeforeSeq = max(0, nextBeforeSeq)
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        entries = try c.decodeIfPresent([TeamAuditEntry].self, forKey: .entries) ?? []
        nextBeforeSeq = max(0, try c.decodeIfPresent(Int64.self, forKey: .nextBeforeSeq) ?? 0)
    }
}

public struct RelayRegionsResponse: Codable, Equatable, Hashable, Sendable {
    public var relays: [RelayRegionInfo]
    public init(relays: [RelayRegionInfo] = []) { self.relays = relays }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        relays = try c.decodeIfPresent([RelayRegionInfo].self, forKey: .relays) ?? []
    }
}

public struct TeamConnectorsResponse: Codable, Equatable, Hashable, Sendable {
    public var connectors: [ConnectorStatus]
    public init(connectors: [ConnectorStatus] = []) { self.connectors = connectors }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        connectors = try c.decodeIfPresent([ConnectorStatus].self, forKey: .connectors) ?? []
    }
}
