import Foundation
import SSHMonCore

enum SnippetSyncBatchError: LocalizedError {
    case invalidItem(String)
    var errorDescription: String? {
        switch self {
        case .invalidItem(let id): return "Snippet \(id) exceeds the sync item limits."
        }
    }
}

/// Validate before sending anything. Count and encoded-body limits apply to the entire
/// request, including tombstones and JSON escaping (which can multiply content size).
enum SnippetSyncBatching {
    static let maxBodyBytes = 4 * 1_024 * 1_024

    static func requests(items: [SnippetSyncItem], tombstones: [SnippetSyncTombstone],
                         cursor: Int64?) throws -> [SnippetSyncRequest] {
        for item in items {
            guard SnippetSyncEngine.isValidID(item.id), item.contentByteCount <= SnippetSyncEngine.maxContentBytes else {
                throw SnippetSyncBatchError.invalidItem(item.id)
            }
        }
        for tomb in tombstones where !SnippetSyncEngine.isValidID(tomb.id) {
            throw SnippetSyncBatchError.invalidItem(tomb.id)
        }
        let encoder = JSONEncoder()
        var batches: [SnippetSyncRequest] = []
        let empty = SnippetSyncRequest(items: [], tombstones: [], sinceUnixMs: cursor)
        let overhead = try encoder.encode(empty).count
        var batch = empty
        var bodyBytes = overhead
        for index in 0..<(items.count + tombstones.count) {
            let isItem = index < items.count
            let entryBytes = try isItem ? encoder.encode(items[index]).count
                : encoder.encode(tombstones[index - items.count]).count
            let comma = (isItem ? batch.items.isEmpty : batch.tombstones.isEmpty) ? 0 : 1
            let count = batch.items.count + batch.tombstones.count
            if count == SnippetSyncEngine.maxBatchSize || bodyBytes + entryBytes + comma >= maxBodyBytes {
                batches.append(batch)
                batch = empty
                bodyBytes = overhead
            }
            let separator = (isItem ? batch.items.isEmpty : batch.tombstones.isEmpty) ? 0 : 1
            if isItem { batch.items.append(items[index]) }
            else { batch.tombstones.append(tombstones[index - items.count]) }
            bodyBytes += entryBytes + separator
        }
        if !batch.items.isEmpty || !batch.tombstones.isEmpty { batches.append(batch) }
        return batches
    }
}
