import Foundation
import SSHMonCore
import SSHMonShared

/// One count and encoded-byte budget shared by live items and tombstones.
enum MobileSnippetSyncBatcher {
    static let maxRequestBytes = 4 * 1024 * 1024

    static func validate(_ item: SnippetSyncItem) throws {
        guard SnippetSyncEngine.isValidID(item.id), item.version >= 0,
              !item.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !item.commandTemplate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              item.contentByteCount <= SnippetSyncEngine.maxContentBytes else {
            throw MobileAPIError.invalidResponse
        }
    }

    static func requests(items: [SnippetSyncItem], tombstones: [SnippetSyncTombstone], cursor: Int64?) throws -> [SnippetSyncRequest] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var requests: [SnippetSyncRequest] = []
        var current = SnippetSyncRequest(items: [], tombstones: [], sinceUnixMs: cursor)
        let overhead = try encoder.encode(current).count
        var bytes = overhead
        func flushIfNeeded(_ nextBytes: Int) {
            let count = current.items.count + current.tombstones.count
            if count >= SnippetSyncEngine.maxBatchSize || bytes + nextBytes + 1 > maxRequestBytes {
                requests.append(current)
                current = SnippetSyncRequest(items: [], tombstones: [], sinceUnixMs: cursor)
                bytes = overhead
            }
            // Conservatively charge one comma even for the first element of each array.
            bytes += nextBytes + 1
        }
        for item in items {
            try validate(item)
            let size = try encoder.encode(item).count
            guard size + overhead + 1 <= maxRequestBytes else { throw MobileAPIError.invalidResponse }
            flushIfNeeded(size)
            current.items.append(item)
        }
        for tomb in tombstones {
            guard SnippetSyncEngine.isValidID(tomb.id), tomb.version >= 0 else { throw MobileAPIError.invalidResponse }
            let size = try encoder.encode(tomb).count
            flushIfNeeded(size)
            current.tombstones.append(tomb)
        }
        if !current.items.isEmpty || !current.tombstones.isEmpty || requests.isEmpty { requests.append(current) }
        return requests
    }
}
