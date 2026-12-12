public struct TerminalScrollState: Equatable, Sendable {
    public let topLine: Int
    public let bottomLine: Int
    public let isUserScrolling: Bool
    public let unseenLinesBelow: Int
    public let scrollbackLimit: Int
}

public enum TerminalScrollRequest: Sendable {
    case lines(Int), pages(Int), toBottom, toLine(Int)
}

/// Absolute buffer rows and zero-based columns. The end column is exclusive.
public struct TerminalSelectionRange: Sendable, Equatable {
    public let startRow: Int
    public let startCol: Int
    public let endRow: Int
    public let endCol: Int

    public init(startRow: Int, startCol: Int, endRow: Int, endCol: Int) {
        self.startRow = startRow
        self.startCol = startCol
        self.endRow = endRow
        self.endCol = endCol
    }
}

public typealias TerminalHighlightRange = TerminalSelectionRange

/// Owned by the terminal. All access, including reads from the parser,
/// requires the viewport lock once a TerminalStateGuard takes ownership.
struct TerminalViewport {
    struct Overlay {
        var selection: TerminalSelectionRange?
        var highlights = TerminalHighlightIndex([])
        var origin = 0
    }

    var normal = Overlay()
    var alternate = Overlay()
    var unseenLinesBelow = 0
}

extension Terminal {
    var scrollState: TerminalScrollState {
        stateOwner?.requireLock()
        // The primary screen's scroll lock survives an alternate-screen visit.
        let inspecting = !isCurrentBufferAlternate && userScrolling
        return TerminalScrollState(
            topLine: buffer.yDisp, bottomLine: buffer.yBase, isUserScrolling: inspecting,
            unseenLinesBelow: inspecting ? viewport.unseenLinesBelow : 0,
            scrollbackLimit: buffer.scrollback ?? 0
        )
    }

    fileprivate var activeOverlay: TerminalViewport.Overlay {
        get { isCurrentBufferAlternate ? viewport.alternate : viewport.normal }
        set {
            if isCurrentBufferAlternate { viewport.alternate = newValue }
            else { viewport.normal = newValue }
        }
    }

    var viewportSelection: TerminalSelectionRange? {
        stateOwner?.requireLock()
        return activeOverlay.selection?.offset(by: -buffer.linesTop)
    }

    func viewportHighlights(intersecting rows: Range<Int>) -> [TerminalHighlightRange] {
        stateOwner?.requireLock()
        let overlay = activeOverlay
        return overlay.highlights.matches(rows, trimmed: buffer.linesTop - overlay.origin)
    }
}

private extension TerminalSelectionRange {
    /// Translate between buffer-local and stable history coordinates. A
    /// selection may survive partial eviction, but never follow a recycled row.
    func offset(by delta: Int) -> Self? {
        let first = startRow.addingReportingOverflow(delta)
        let last = endRow.addingReportingOverflow(delta)
        guard !first.overflow, !last.overflow, last.partialValue >= 0 else { return nil }
        return Self(startRow: max(0, first.partialValue), startCol: first.partialValue < 0 ? 0 : startCol,
                    endRow: last.partialValue, endCol: endCol)
    }
}

/// Balanced interval index built by the search producer outside the lock.
/// Each midpoint stores the maximum end row of its subtree, allowing a
/// viewport query to skip entire groups of offscreen, even overlapping, hits.
struct TerminalHighlightIndex {
    private let sorted: [TerminalHighlightRange]
    private let maxEnd: [Int]

    init(_ ranges: [TerminalHighlightRange]) {
        let sorted = ranges.filter { $0.startRow >= 0 && $0.endRow >= $0.startRow }
            .sorted { ($0.startRow, $0.startCol) < ($1.startRow, $1.startCol) }
        var maxima = Array(repeating: -1, count: sorted.count)
        func index(_ bounds: Range<Int>) -> Int {
            guard !bounds.isEmpty else { return -1 }
            let mid = bounds.lowerBound + bounds.count / 2
            let left = index(bounds.lowerBound..<mid)
            let right = index((mid + 1)..<bounds.upperBound)
            maxima[mid] = max(left, right, sorted[mid].endRow)
            return maxima[mid]
        }
        _ = index(sorted.indices)
        self.sorted = sorted
        maxEnd = maxima
    }

    func matches(_ rows: Range<Int>, trimmed: Int) -> [TerminalHighlightRange] {
        guard !rows.isEmpty else { return [] }
        var result: [TerminalHighlightRange] = []
        let start = rows.lowerBound + trimmed
        let end = rows.upperBound + trimmed
        func collect(_ bounds: Range<Int>) {
            guard !bounds.isEmpty else { return }
            let mid = bounds.lowerBound + bounds.count / 2
            guard maxEnd[mid] >= start && sorted[bounds.lowerBound].startRow < end else { return }
            collect(bounds.lowerBound..<mid)
            let hit = sorted[mid]
            if hit.startRow < end, hit.endRow >= start, let translated = hit.offset(by: -trimmed) {
                result.append(translated)
            }
            collect((mid + 1)..<bounds.upperBound)
        }
        collect(sorted.indices)
        return result
    }
}

extension TerminalStateGuard {
    public var scrollState: TerminalScrollState {
        withViewportLock { $0.scrollState }
    }

    /// Deltas are signed. Positive values move towards newer output. A page
    /// is one full screen. The alternate screen has no scrollback.
    @MainActor @discardableResult
    public func scroll(_ request: TerminalScrollRequest) -> TerminalScrollState {
        withViewportLock { terminal in
            guard !terminal.isCurrentBufferAlternate else { return terminal.scrollState }
            let buffer = terminal.buffer
            let top = buffer.yDisp
            let bottom = buffer.yBase
            func move(_ count: Int, unit: Int) -> Int {
                let product = count.multipliedReportingOverflow(by: unit)
                if product.overflow { return count < 0 ? 0 : bottom }
                return top + min(bottom - top, max(-top, product.partialValue))
            }
            let target: Int
            switch request {
            case .lines(let count): target = move(count, unit: 1)
            case .pages(let count): target = move(count, unit: terminal.rows)
            case .toLine(let line): target = min(bottom, max(0, line))
            case .toBottom: target = bottom
            }
            buffer.yDisp = target
            terminal.userScrolling = target < bottom
            return terminal.scrollState
        }
    }

    /// Coordinates are relative to the current buffer, independent of yDisp.
    /// Selection endpoints are ordered here so reverse drags work as well.
    @MainActor
    public func setSelection(_ range: TerminalSelectionRange?) {
        withViewportLock { terminal in
            terminal.activeOverlay.selection = range.flatMap {
                let last = terminal.buffer.lines.count - 1
                guard last >= 0 else { return nil }
                let a = (max(0, min(last, $0.startRow)), max(0, min(terminal.cols, $0.startCol)))
                let b = (max(0, min(last, $0.endRow)), max(0, min(terminal.cols, $0.endCol)))
                let (start, end) = a <= b ? (a, b) : (b, a)
                return TerminalSelectionRange(startRow: start.0, startCol: start.1,
                                              endRow: end.0, endCol: end.1)
                    .offset(by: terminal.buffer.linesTop)
            }
        }
    }

    /// Called by the parser's search producer between slices. Sort and index
    /// the hits off-lock; publication only swaps two arrays and the row origin.
    public func setSearchHighlights(_ ranges: [TerminalHighlightRange]) {
        var prepared = TerminalHighlightIndex(ranges)
        withViewportLock { terminal in
            swap(&terminal.activeOverlay.highlights, &prepared)
            terminal.activeOverlay.origin = terminal.buffer.linesTop
        }
    }
}
