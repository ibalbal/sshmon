import Foundation

/// Side of a diff line persisted in `WorkspaceStore` `diff_comments` (schema v2).
public enum WorkspaceDiffCommentSide: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case old
    case new
}

/// Status of a diff review comment persisted in `WorkspaceStore` `diff_comments` (schema v2).
public enum WorkspaceDiffCommentStatus: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case open
    case sentToAgent = "sent_to_agent"
    case resolved
}

/// Reply serialized inside `diff_comments.replies_json` (matches `DiffReviewReply` wire JSON).
public struct WorkspaceDiffCommentReply: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String
    public var author: String
    public var body: String
    public var createdAtUnixMs: Int64

    public init(
        id: String = UUID().uuidString.lowercased(),
        author: String,
        body: String,
        createdAtUnixMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) {
        self.id = id
        self.author = author
        self.body = body
        self.createdAtUnixMs = createdAtUnixMs
    }
}

/// Persisted row inside `diff_comments` (schema v2).
public struct WorkspaceDiffCommentRecord: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String
    public var workspaceID: String
    public var filePath: String
    public var side: WorkspaceDiffCommentSide
    public var startLine: Int
    public var endLine: Int
    public var anchorText: String
    public var body: String
    public var status: WorkspaceDiffCommentStatus
    public var replies: [WorkspaceDiffCommentReply]
    public var createdAtMs: Int64
    public var updatedAtMs: Int64

    public init(
        id: String = UUID().uuidString.lowercased(),
        workspaceID: String,
        filePath: String,
        side: WorkspaceDiffCommentSide = .new,
        startLine: Int,
        endLine: Int? = nil,
        anchorText: String = "",
        body: String,
        status: WorkspaceDiffCommentStatus = .open,
        replies: [WorkspaceDiffCommentReply] = [],
        createdAtMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        updatedAtMs: Int64? = nil
    ) {
        let lo = max(0, startLine)
        let hi = max(lo, endLine ?? lo)
        self.id = id
        self.workspaceID = workspaceID
        self.filePath = filePath
        self.side = side
        self.startLine = lo
        self.endLine = hi
        self.anchorText = anchorText
        self.body = body
        self.status = status
        self.replies = replies
        self.createdAtMs = createdAtMs
        self.updatedAtMs = updatedAtMs ?? createdAtMs
    }
}

/// Persisted row inside `trusted_configs` (schema v2) recording approved `airtty.yaml` SHA-256 hashes.
public struct WorkspaceTrustedConfigRecord: Codable, Equatable, Hashable, Sendable {
    public var repoKey: String
    public var configSHA256: String
    public var trustedAtMs: Int64
    public var summary: String

    public init(
        repoKey: String,
        configSHA256: String,
        trustedAtMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        summary: String = ""
    ) {
        self.repoKey = repoKey
        self.configSHA256 = configSHA256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.trustedAtMs = trustedAtMs
        self.summary = summary
    }
}
