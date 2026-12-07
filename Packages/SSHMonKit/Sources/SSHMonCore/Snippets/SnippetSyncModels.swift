import CryptoKit
import Foundation

/// Wire representation of a live terminal snippet exchanged with `/api/v1/snippets`
/// and `/api/v1/snippets/sync`. Matches the Go server contract byte-for-byte.
public struct SnippetSyncItem: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String
    public var title: String
    public var commandTemplate: String
    public var category: String
    public var tags: [String]
    public var autoExecute: Bool
    public var serverScopeIds: [String]
    public var isBuiltIn: Bool
    public var version: Int64
    public var createdAtUnixMs: Int64
    public var updatedAtUnixMs: Int64

    public init(
        id: String,
        title: String,
        commandTemplate: String,
        category: String = "常用运维",
        tags: [String] = [],
        autoExecute: Bool = true,
        serverScopeIds: [String] = [],
        isBuiltIn: Bool = false,
        version: Int64 = 1,
        createdAtUnixMs: Int64,
        updatedAtUnixMs: Int64
    ) {
        self.id = id
        self.title = title
        self.commandTemplate = commandTemplate
        self.category = category
        self.tags = tags
        self.autoExecute = autoExecute
        self.serverScopeIds = serverScopeIds
        self.isBuiltIn = isBuiltIn
        self.version = max(0, version)
        self.createdAtUnixMs = createdAtUnixMs
        self.updatedAtUnixMs = updatedAtUnixMs
    }

    public init(from snippet: TerminalSnippet, version: Int64 = 1) {
        self.init(
            id: snippet.id.uuidString.lowercased(),
            title: snippet.title,
            commandTemplate: snippet.commandTemplate,
            category: snippet.category,
            tags: snippet.tags,
            autoExecute: snippet.autoExecute,
            serverScopeIds: snippet.serverScopeIDs.map { $0.uuidString.lowercased() },
            isBuiltIn: snippet.isBuiltIn,
            version: version,
            createdAtUnixMs: Self.unixMilliseconds(from: snippet.createdAt),
            updatedAtUnixMs: Self.unixMilliseconds(from: snippet.updatedAt)
        )
    }

    /// Converts back into a `TerminalSnippet` if `id` is a valid UUID string.
    public func toTerminalSnippet() -> TerminalSnippet? {
        guard let uuid = UUID(uuidString: id) else { return nil }
        return TerminalSnippet(
            id: uuid,
            title: title,
            commandTemplate: commandTemplate,
            category: category,
            tags: tags,
            autoExecute: autoExecute,
            serverScopeIDs: serverScopeIds.compactMap(UUID.init(uuidString:)),
            isBuiltIn: isBuiltIn,
            createdAt: Date(timeIntervalSince1970: TimeInterval(createdAtUnixMs) / 1000.0),
            updatedAt: Date(timeIntervalSince1970: TimeInterval(updatedAtUnixMs) / 1000.0)
        )
    }

    /// Approximate UTF-8 payload byte count checked against `SnippetSyncEngine.maxContentBytes`.
    public var contentByteCount: Int {
        title.utf8.count
            + commandTemplate.utf8.count
            + category.utf8.count
            + tags.reduce(0) { $0 + $1.utf8.count }
            + serverScopeIds.reduce(0) { $0 + $1.utf8.count }
    }

    /// Deterministic lowercase hex SHA-256 tiebreak matching the Go server byte-for-byte:
    /// `id\0title\0commandTemplate\0category\0sortedTags(\x1f)\0autoExecute(0|1)\0sortedScopes(\x1f)\0isBuiltIn(0|1)\0createdAtUnixMs`.
    public func canonicalSHA256() -> String {
        let sortedTags = tags.sorted(by: SnippetSyncEngine.utf8LessThan)
        let sortedScopes = serverScopeIds.sorted(by: SnippetSyncEngine.utf8LessThan)
        let canonical = [
            id,
            title,
            commandTemplate,
            category,
            sortedTags.joined(separator: "\u{001F}"),
            autoExecute ? "1" : "0",
            sortedScopes.joined(separator: "\u{001F}"),
            isBuiltIn ? "1" : "0",
            String(createdAtUnixMs)
        ].joined(separator: "\u{0000}")
        let digest = SHA256.hash(data: Data(canonical.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, commandTemplate, category, tags, autoExecute
        case serverScopeIds, isBuiltIn, version, createdAtUnixMs, updatedAtUnixMs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        commandTemplate = try c.decode(String.self, forKey: .commandTemplate)
        category = try c.decode(String.self, forKey: .category)
        tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        autoExecute = try c.decode(Bool.self, forKey: .autoExecute)
        serverScopeIds = try c.decodeIfPresent([String].self, forKey: .serverScopeIds) ?? []
        isBuiltIn = try c.decode(Bool.self, forKey: .isBuiltIn)
        version = max(0, try c.decode(Int64.self, forKey: .version))
        createdAtUnixMs = try c.decode(Int64.self, forKey: .createdAtUnixMs)
        updatedAtUnixMs = try c.decode(Int64.self, forKey: .updatedAtUnixMs)
    }

    private static func unixMilliseconds(from date: Date) -> Int64 {
        let seconds = date.timeIntervalSince1970
        return seconds.isFinite ? Int64((seconds * 1000.0).rounded()) : 0
    }
}

/// Deletion tombstone for cross-device snippet sync; wins over live items with equal timestamp.
public struct SnippetSyncTombstone: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String
    public var version: Int64
    public var deletedAtUnixMs: Int64

    public init(id: String, version: Int64 = 1, deletedAtUnixMs: Int64) {
        self.id = id
        self.version = max(0, version)
        self.deletedAtUnixMs = deletedAtUnixMs
    }

    private enum CodingKeys: String, CodingKey { case id, version, deletedAtUnixMs }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        version = max(0, try c.decode(Int64.self, forKey: .version))
        deletedAtUnixMs = try c.decode(Int64.self, forKey: .deletedAtUnixMs)
    }
}

/// Request payload for `PUT /api/v1/snippets/sync`.
public struct SnippetSyncRequest: Codable, Equatable, Sendable {
    public var items: [SnippetSyncItem]
    public var tombstones: [SnippetSyncTombstone]
    public var sinceUnixMs: Int64?

    public init(
        items: [SnippetSyncItem],
        tombstones: [SnippetSyncTombstone],
        sinceUnixMs: Int64? = nil
    ) {
        self.items = items
        self.tombstones = tombstones
        self.sinceUnixMs = sinceUnixMs
    }
}

/// Response payload for `GET /api/v1/snippets` and `PUT /api/v1/snippets/sync`.
public struct SnippetSyncResponse: Codable, Equatable, Sendable {
    public var items: [SnippetSyncItem]
    public var tombstones: [SnippetSyncTombstone]
    public var serverTimeUnixMs: Int64
    public var acceptedCount: Int?
    public var conflictCount: Int?

    public init(
        items: [SnippetSyncItem],
        tombstones: [SnippetSyncTombstone],
        serverTimeUnixMs: Int64,
        acceptedCount: Int? = nil,
        conflictCount: Int? = nil
    ) {
        self.items = items
        self.tombstones = tombstones
        self.serverTimeUnixMs = serverTimeUnixMs
        self.acceptedCount = acceptedCount
        self.conflictCount = conflictCount
    }

    private enum CodingKeys: String, CodingKey {
        case items, tombstones, serverTimeUnixMs, acceptedCount, conflictCount
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        items = try c.decodeIfPresent([SnippetSyncItem].self, forKey: .items) ?? []
        tombstones = try c.decodeIfPresent([SnippetSyncTombstone].self, forKey: .tombstones) ?? []
        serverTimeUnixMs = try c.decode(Int64.self, forKey: .serverTimeUnixMs)
        acceptedCount = try c.decodeIfPresent(Int.self, forKey: .acceptedCount)
        conflictCount = try c.decodeIfPresent(Int.self, forKey: .conflictCount)
    }
}

/// Deterministic output produced by `SnippetSyncEngine.merge`.
public struct SnippetSyncMergeResult: Equatable, Sendable {
    public let items: [SnippetSyncItem]
    public let tombstones: [SnippetSyncTombstone]
    public let conflictCount: Int
    public let prunedTombstoneCount: Int

    public init(
        items: [SnippetSyncItem],
        tombstones: [SnippetSyncTombstone],
        conflictCount: Int,
        prunedTombstoneCount: Int
    ) {
        self.items = items
        self.tombstones = tombstones
        self.conflictCount = conflictCount
        self.prunedTombstoneCount = prunedTombstoneCount
    }
}
