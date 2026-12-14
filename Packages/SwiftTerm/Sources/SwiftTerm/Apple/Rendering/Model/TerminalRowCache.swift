import Foundation

/// Row-local search highlight span computed from frame search highlights (including overscan rows).
struct TerminalRowSearchSpan: Equatable, Hashable, Sendable {
    let lowerBound: Int
    let upperBound: Int
    let isCurrent: Bool

    var columnRange: Range<Int> {
        lowerBound..<upperBound
    }
}

/// Strictly decoupled shaping cache key (S7): contains ONLY text identity, column count,
/// layout/font epoch, and logical ligature break columns.
///
/// Selection, search highlights, theme/appearance, palette, accent color, hover, reverse video,
/// accessibility contrast, and image changes NEVER alter this key and NEVER re-invoke `shapeRow`.
struct TerminalRowShapeCacheKey: Equatable, Hashable, Sendable {
    let lineIdentity: UInt64
    let cols: Int
    let layoutRevision: UInt64
    let ligatureBreakColumns: Range<Int>?
}

/// Dynamic visual/color/overlay state applied on top of a cached `TerminalShapedRowTemplate`
/// without invoking CoreText or `shapeRow`.
struct TerminalRowVisualOverlaySignature: Equatable, Hashable, Sendable {
    let appearanceEpoch: UInt64
    let paletteEpoch: UInt64
    let ligatureBreakColumns: Range<Int>?
    let selectionColumns: Range<Int>?
    let searchSpans: [TerminalRowSearchSpan]
    let hoveredLinkColumns: Range<Int>?
    let linkModifierActive: Bool
    let reverseVideo: Bool
    let increasedContrast: Bool
    let reduceTransparency: Bool
    let differentiateWithoutColor: Bool
    let rowImageSignature: UInt64
    let rowLocalClipRect: TerminalGPUClipRect?
}

/// Cached entry stored in `TerminalRowCache`: pairs an immutable shaped template (CoreText +
/// procedural glyph layout) with the most recently materialized `TerminalPreparedRow` for O(1)
/// identity reuse when neither text nor visual overlays changed.
struct TerminalCachedRowEntry {
    let template: TerminalShapedRowTemplate
    var lastVisualSignature: TerminalRowVisualOverlaySignature
    var lastPreparedRow: TerminalPreparedRow
}

/// Strictly capacity-bounded O(1) LRU cache storing immutable shaped row templates and their
/// latest materialized `TerminalPreparedRow`s.
///
/// Guarantees (S7):
/// - Keyed strictly by `TerminalRowShapeCacheKey` (text + layout/font + logical ligature break).
/// - O(1) lookup, MRU promotion, insertion, and LRU eviction.
/// - Zero retain cycles: `weak var prev` + explicit iterative unlinking in `deinit`, eviction, and `removeAll`.
/// - Never stores raw `MTLTexture`, `MTLBuffer`, or absolute atlas UVs.
final class TerminalRowCache {
    private final class Node {
        let key: TerminalRowShapeCacheKey
        var entry: TerminalCachedRowEntry
        weak var prev: Node?
        var next: Node?

        init(key: TerminalRowShapeCacheKey, entry: TerminalCachedRowEntry) {
            self.key = key
            self.entry = entry
        }
    }

    let maxEntries: Int
    private var map: [TerminalRowShapeCacheKey: Node] = [:]
    private var head: Node?
    private var tail: Node?

    private(set) var hits: UInt64 = 0
    private(set) var misses: UInt64 = 0
    private(set) var evictions: UInt64 = 0

    init(maxEntries: Int = 512) {
        self.maxEntries = max(1, maxEntries)
        self.map.reserveCapacity(min(self.maxEntries, 1024))
    }

    deinit {
        removeAll()
    }

    var count: Int {
        map.count
    }

    func lookup(_ key: TerminalRowShapeCacheKey) -> TerminalCachedRowEntry? {
        guard let node = map[key] else {
            misses &+= 1
            return nil
        }
        hits &+= 1
        moveToHead(node)
        return node.entry
    }

    /// Updates the memoized materialized row on an existing shaped cache hit without touching `hits`/`misses`.
    func updateMaterializedRow(
        _ row: TerminalPreparedRow,
        visualSignature: TerminalRowVisualOverlaySignature,
        for key: TerminalRowShapeCacheKey
    ) {
        guard let node = map[key] else { return }
        node.entry.lastVisualSignature = visualSignature
        node.entry.lastPreparedRow = row
    }

    func insert(_ entry: TerminalCachedRowEntry, for key: TerminalRowShapeCacheKey) {
        if let existing = map[key] {
            existing.entry = entry
            moveToHead(existing)
            return
        }

        let node = Node(key: key, entry: entry)
        map[key] = node
        insertAtHead(node)

        while map.count > maxEntries, let evicted = tail {
            removeTail()
            map.removeValue(forKey: evicted.key)
            evictions &+= 1
        }
    }

    func removeAll() {
        var cursor = head
        while let current = cursor {
            let next = current.next
            current.prev = nil
            current.next = nil
            cursor = next
        }
        head = nil
        tail = nil
        map.removeAll(keepingCapacity: true)
    }

    // MARK: - Doubly-Linked List Operations (O(1))

    private func insertAtHead(_ node: Node) {
        node.prev = nil
        node.next = head
        head?.prev = node
        head = node
        if tail == nil {
            tail = node
        }
    }

    private func moveToHead(_ node: Node) {
        guard head !== node else { return }
        let prev = node.prev
        let next = node.next
        prev?.next = next
        next?.prev = prev
        if tail === node {
            tail = prev
        }
        node.prev = nil
        node.next = head
        head?.prev = node
        head = node
    }

    private func removeTail() {
        guard let oldTail = tail else { return }
        let prev = oldTail.prev
        prev?.next = nil
        oldTail.prev = nil
        oldTail.next = nil
        tail = prev
        if head === oldTail {
            head = nil
        }
    }
}
