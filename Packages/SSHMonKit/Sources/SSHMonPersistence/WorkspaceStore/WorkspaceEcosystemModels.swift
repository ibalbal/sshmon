import Foundation

/// Persisted row inside `transcript_snapshots` (schema v4).
/// Stores bounded, pre-redacted AirTTY Agent Protocol v1 structured transcript entries.
public struct WorkspaceTranscriptSnapshotRecord: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var sessionID: String
    public var seq: Int64
    public var nodeID: String
    public var adapterID: String
    public var kind: String
    public var title: String
    public var bodyRedacted: String
    public var toolName: String?
    public var status: String
    public var occurredAtUnixMs: Int64

    public var id: String { "\(sessionID)#\(seq)" }

    public init(
        sessionID: String,
        seq: Int64,
        nodeID: String = "",
        adapterID: String = "",
        kind: String,
        title: String = "",
        bodyRedacted: String = "",
        toolName: String? = nil,
        status: String = "",
        occurredAtUnixMs: Int64 = 0
    ) {
        self.sessionID = sessionID
        self.seq = seq
        self.nodeID = nodeID
        self.adapterID = adapterID
        self.kind = kind
        self.title = title
        self.bodyRedacted = bodyRedacted
        let trimmedTool = toolName?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.toolName = (trimmedTool?.isEmpty == false) ? trimmedTool : nil
        self.status = status
        self.occurredAtUnixMs = occurredAtUnixMs
    }
}

/// Persisted row inside `audit_cache` (schema v4).
/// Caches SHA-256 hash-chained team governance audit entries for offline inspection and verification.
public struct WorkspaceAuditCacheRecord: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var teamID: String
    public var seq: Int64
    public var entryID: String
    public var actorUserID: String
    public var actorUsername: String
    public var action: String
    public var targetType: String
    public var targetID: String
    public var summaryRedacted: String
    public var prevHash: String
    public var entryHash: String
    public var createdAtUnixMs: Int64

    public var id: String { "\(teamID)#\(seq)" }

    public init(
        teamID: String,
        seq: Int64,
        entryID: String,
        actorUserID: String = "",
        actorUsername: String = "",
        action: String,
        targetType: String = "",
        targetID: String = "",
        summaryRedacted: String = "",
        prevHash: String,
        entryHash: String,
        createdAtUnixMs: Int64 = 0
    ) {
        self.teamID = teamID
        self.seq = seq
        self.entryID = entryID
        self.actorUserID = actorUserID
        self.actorUsername = actorUsername
        self.action = action
        self.targetType = targetType
        self.targetID = targetID
        self.summaryRedacted = summaryRedacted
        self.prevHash = prevHash
        self.entryHash = entryHash
        self.createdAtUnixMs = createdAtUnixMs
    }
}
