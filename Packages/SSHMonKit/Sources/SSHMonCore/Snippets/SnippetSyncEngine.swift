import Foundation

/// Pure, commutative, associative, idempotent LWW merge engine for cross-device snippets.
/// Tombstones win on equal timestamps (`deletedAtUnixMs >= updatedAtUnixMs`) to prevent
/// zombie resurrection; equal live timestamps break ties by higher `version` then canonical SHA-256.
public enum SnippetSyncEngine {
    public static let defaultTombstoneRetentionMs: Int64 = 90 * 24 * 60 * 60 * 1000
    public static let maxBatchSize = 500
    public static let maxTotalItemsPerUser = 2_000
    public static let maxContentBytes = 32_768
    public static let maxIDBytes = 128

    private enum Slot: Equatable {
        case live(SnippetSyncItem)
        case tombstone(SnippetSyncTombstone)
    }

    public static func isValidID(_ id: String) -> Bool {
        guard !id.isEmpty, id.utf8.count <= maxIDBytes else { return false }
        return id.unicodeScalars.allSatisfy { s in
            let v = s.value
            return v > 0x20 && v != 0x7F && !(0x80...0x9F).contains(v)
                && !CharacterSet.whitespacesAndNewlines.contains(s)
        }
    }

    public static func merge(
        local: [SnippetSyncItem],
        localTombstones: [SnippetSyncTombstone],
        remote: [SnippetSyncItem],
        remoteTombstones: [SnippetSyncTombstone],
        nowUnixMs: Int64? = nil,
        tombstoneRetentionMs: Int64 = defaultTombstoneRetentionMs
    ) -> SnippetSyncMergeResult {
        let localMap = collapse(items: local, tombstones: localTombstones)
        let remoteMap = collapse(items: remote, tombstones: remoteTombstones)

        var allIDs = Set<String>(minimumCapacity: localMap.count + remoteMap.count)
        allIDs.formUnion(localMap.keys)
        allIDs.formUnion(remoteMap.keys)

        var mergedItems: [SnippetSyncItem] = []
        var mergedTombstones: [SnippetSyncTombstone] = []
        var conflicts = 0
        var pruned = 0
        let retention = max(0, tombstoneRetentionMs)

        for id in allIDs {
            let winner: Slot
            switch (localMap[id], remoteMap[id]) {
            case let (l?, r?):
                if l != r { conflicts += 1 }
                winner = resolve(l, r)
            case let (l?, nil):
                winner = l
            case let (nil, r?):
                winner = r
            case (nil, nil):
                continue
            }

            switch winner {
            case .live(let item):
                mergedItems.append(item)
            case .tombstone(let tomb):
                if let nowUnixMs, isTombstoneExpired(tomb, nowUnixMs: nowUnixMs, retentionMs: retention) {
                    pruned += 1
                } else {
                    mergedTombstones.append(tomb)
                }
            }
        }

        mergedItems.sort { lhs, rhs in
            if lhs.updatedAtUnixMs != rhs.updatedAtUnixMs {
                return lhs.updatedAtUnixMs > rhs.updatedAtUnixMs
            }
            return utf8LessThan(lhs.id, rhs.id)
        }
        mergedTombstones.sort { lhs, rhs in
            if lhs.deletedAtUnixMs != rhs.deletedAtUnixMs {
                return lhs.deletedAtUnixMs > rhs.deletedAtUnixMs
            }
            return utf8LessThan(lhs.id, rhs.id)
        }

        return SnippetSyncMergeResult(
            items: mergedItems,
            tombstones: mergedTombstones,
            conflictCount: conflicts,
            prunedTombstoneCount: pruned
        )
    }

    public static func pruneTombstones(
        _ tombstones: [SnippetSyncTombstone],
        nowUnixMs: Int64,
        retentionMs: Int64 = defaultTombstoneRetentionMs
    ) -> [SnippetSyncTombstone] {
        let limit = max(0, retentionMs)
        return tombstones.filter { !isTombstoneExpired($0, nowUnixMs: nowUnixMs, retentionMs: limit) }
    }

    private static func isTombstoneExpired(
        _ tombstone: SnippetSyncTombstone,
        nowUnixMs: Int64,
        retentionMs: Int64
    ) -> Bool {
        guard nowUnixMs > tombstone.deletedAtUnixMs else { return false }
        let (age, overflow) = nowUnixMs.subtractingReportingOverflow(tombstone.deletedAtUnixMs)
        return overflow || age > retentionMs
    }

    /// Preserves exact compatibility with legacy `TerminalSnippetStore` UserDefaults JSON.
    public static func decodeLegacySnippets(from data: Data) throws -> [TerminalSnippet] {
        try JSONDecoder().decode([TerminalSnippet].self, from: data)
    }

    public static func encodeLegacySnippets(_ snippets: [TerminalSnippet]) throws -> Data {
        try JSONEncoder().encode(snippets)
    }

    static func utf8LessThan(_ lhs: String, _ rhs: String) -> Bool {
        lhs.utf8.lexicographicallyPrecedes(rhs.utf8)
    }

    private static func collapse(
        items: [SnippetSyncItem],
        tombstones: [SnippetSyncTombstone]
    ) -> [String: Slot] {
        var map: [String: Slot] = [:]
        map.reserveCapacity(items.count + tombstones.count)
        for item in items where isValidID(item.id) {
            let candidate = Slot.live(item)
            map[item.id] = map[item.id].map { resolve($0, candidate) } ?? candidate
        }
        for tomb in tombstones where isValidID(tomb.id) {
            let candidate = Slot.tombstone(tomb)
            map[tomb.id] = map[tomb.id].map { resolve($0, candidate) } ?? candidate
        }
        return map
    }

    private static func resolve(_ a: Slot, _ b: Slot) -> Slot {
        switch (a, b) {
        case let (.live(la), .live(lb)):
            return liveWins(lb, over: la) ? .live(lb) : .live(la)
        case let (.tombstone(ta), .tombstone(tb)):
            return tombstoneWins(tb, over: ta) ? .tombstone(tb) : .tombstone(ta)
        case let (.live(live), .tombstone(tomb)), let (.tombstone(tomb), .live(live)):
            // Tombstone wins on equal timestamp to prevent zombie resurrection.
            return tomb.deletedAtUnixMs >= live.updatedAtUnixMs ? .tombstone(tomb) : .live(live)
        }
    }

    private static func liveWins(_ candidate: SnippetSyncItem, over current: SnippetSyncItem) -> Bool {
        if candidate.updatedAtUnixMs != current.updatedAtUnixMs {
            return candidate.updatedAtUnixMs > current.updatedAtUnixMs
        }
        if candidate.version != current.version {
            return candidate.version > current.version
        }
        return utf8LessThan(current.canonicalSHA256(), candidate.canonicalSHA256())
    }

    private static func tombstoneWins(_ candidate: SnippetSyncTombstone, over current: SnippetSyncTombstone) -> Bool {
        if candidate.deletedAtUnixMs != current.deletedAtUnixMs {
            return candidate.deletedAtUnixMs > current.deletedAtUnixMs
        }
        return candidate.version > current.version
    }
}
