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
        var highlights = TerminalHighlightIndex([], version: 0)
        var currentHighlight: TerminalHighlightRange?
        var origin = 0
        var search: ManagedSearchState?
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

    var activeOverlay: TerminalViewport.Overlay {
        get { isCurrentBufferAlternate ? viewport.alternate : viewport.normal }
        set {
            if isCurrentBufferAlternate { viewport.alternate = newValue }
            else { viewport.normal = newValue }
        }
    }

    var inactiveOverlay: TerminalViewport.Overlay {
        get { isCurrentBufferAlternate ? viewport.normal : viewport.alternate }
        set {
            if isCurrentBufferAlternate { viewport.normal = newValue }
            else { viewport.alternate = newValue }
        }
    }

    var viewportSelection: TerminalSelectionRange? {
        stateOwner?.requireLock()
        return activeOverlay.selection?.offset(by: -buffer.linesTop)
    }

    /// Unified in-lock invalidation after normal-buffer history trimming (e.g. dynamic scrollback shrink).
    /// Preserves surviving selections and search hits without rebuilding highlight indices.
    func invalidateNormalOverlaysAfterHistoryTrimLocked() {
        stateOwner?.requireLock()
        let linesTop = normalBuffer.linesTop
        let validUpper = linesTop + normalBuffer.lines.count
        if let selection = viewport.normal.selection,
           selection.startRow < linesTop || selection.endRow >= validUpper {
            viewport.normal.selection = nil
        }
        invalidateNormalSearchAfterHistoryTrimLocked()
    }

    func viewportHighlights(intersecting rows: Range<Int>) -> [TerminalHighlightRange] {
        stateOwner?.requireLock()
        let overlay = activeOverlay
        guard let search = overlay.search else {
            return overlay.highlights.matches(rows, trimmed: buffer.linesTop - overlay.origin)
        }
        guard let trimDelta = validatedManagedSearchTrimDeltaLocked(overlay, search: search) else {
            return []
        }
        return overlay.highlights.matches(rows, trimmed: trimDelta)
    }

    func viewportCurrentHighlight(intersecting rows: Range<Int>) -> TerminalHighlightRange? {
        stateOwner?.requireLock()
        guard !rows.isEmpty else { return nil }
        let overlay = activeOverlay
        if let search = overlay.search {
            guard validatedManagedSearchTrimDeltaLocked(overlay, search: search) != nil else {
                return nil
            }
        }
        guard let translated = overlay.currentHighlight?.offset(by: -buffer.linesTop) else {
            return nil
        }
        guard translated.startRow < rows.upperBound && translated.endRow >= rows.lowerBound else {
            return nil
        }
        return translated
    }
}

extension TerminalSelectionRange {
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
struct TerminalHighlightIndex: Sendable {
    let version: UInt64
    private let sorted: [TerminalHighlightRange]
    private let maxEnd: [Int]

    var isEmpty: Bool { sorted.isEmpty }
    var count: Int { sorted.count }
    var minStartRow: Int? { sorted.first?.startRow }
    var maxEndRow: Int? { sorted.isEmpty ? nil : maxEnd[sorted.count / 2] }

    subscript(index: Int) -> TerminalHighlightRange {
        sorted[index]
    }

    init(_ ranges: [TerminalHighlightRange], version: UInt64 = 0) {
        self.version = version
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
        scroll(request, onLock: {}, onUnlock: {})
    }

    /// Benchmark/diagnostic overload separating lock wait (`onLock`), lock hold (`onUnlock`), and post-lock work.
    @MainActor @discardableResult
    func scroll(
        _ request: TerminalScrollRequest,
        onLock: () -> Void,
        onUnlock: () -> Void
    ) -> TerminalScrollState {
        withViewportMutation(onLock: onLock, onUnlock: onUnlock) { terminal in
            applyScrollLocked(request, terminal: terminal)
        }
    }

    /// Coordinates are relative to the current buffer, independent of yDisp.
    /// Selection endpoints are ordered here so reverse drags work as well.
    @MainActor
    public func setSelection(_ range: TerminalSelectionRange?) {
        withViewportMutation { terminal in
            let nextSelection = range.flatMap { r -> TerminalSelectionRange? in
                let last = terminal.buffer.lines.count - 1
                guard last >= 0 else { return nil }
                let a = (max(0, min(last, r.startRow)), max(0, min(terminal.cols, r.startCol)))
                let b = (max(0, min(last, r.endRow)), max(0, min(terminal.cols, r.endCol)))
                let (start, end) = a <= b ? (a, b) : (b, a)
                return TerminalSelectionRange(
                    startRow: start.0, startCol: start.1,
                    endRow: end.0, endCol: end.1
                ).offset(by: terminal.buffer.linesTop)
            }
            let changed = terminal.activeOverlay.selection != nextSelection
            if changed {
                terminal.activeOverlay.selection = nextSelection
            }
            return ((), changed)
        }
    }

    /// Applies a history-anchored selection from a `TerminalPresentedSnapshot`, validating BOTH
    /// endpoints' `bufferGeneration`, trim status, and reflow mapping independently.
    ///
    /// Guarantees (S2):
    /// - NEVER overwrites or ignores the original mouse-down anchor's `bufferGeneration`.
    /// - NEVER clamps a trimmed anchor or endpoint to row 0 and returns `.applied` — if either
    ///   endpoint (including the original mouse-down anchor) was trimmed, explicitly returns `.rejectedTrimmed`.
    /// - Across width reflow, deterministically maps logical-line + cell-offset anchors or rejects
    ///   explicitly when stale/unmappable.
    @discardableResult
    public func applyAnchoredSelection(
        _ request: TerminalAnchoredSelectionRequest
    ) -> TerminalAnchoredSelectionOutcome {
        withViewportMutation { terminal in
            guard request.bufferGeneration == terminal.bufferGeneration,
                  request.endBufferGeneration == terminal.bufferGeneration else {
                return (.rejectedBufferChanged, false)
            }
            let lastRow = terminal.buffer.lines.count - 1
            guard lastRow >= 0 else {
                return (.rejectedTrimmed, false)
            }
            let linesTop = terminal.buffer.linesTop
            let currentReflowGen = terminal.reflowGeneration

            func resolveHistoryRow(_ historyRow: Int, trimBaseline: Int) -> TerminalAnchoredSelectionReflowMapper.EndpointLookup {
                guard linesTop >= trimBaseline else {
                    return .rejectedBufferChanged
                }
                let diff = historyRow.subtractingReportingOverflow(linesTop)
                guard !diff.overflow else {
                    return .rejectedTrimmed
                }
                let row = diff.partialValue
                guard row >= 0 && row <= lastRow else {
                    return .rejectedTrimmed
                }
                return .mapped(row: row, col: 0)
            }

            let applied: TerminalSelectionRange
            if request.startReflowGeneration == currentReflowGen
                && request.endReflowGeneration == currentReflowGen {
                // Validate start, end, AND original mouse-down anchor independently without clamping.
                switch resolveHistoryRow(request.anchorHistoryRow, trimBaseline: request.historyTrimBaseline) {
                case .mapped:
                    break
                case .rejectedTrimmed:
                    return (.rejectedTrimmed, false)
                case .rejectedBufferChanged:
                    return (.rejectedBufferChanged, false)
                }

                let startMappedRow: Int
                switch resolveHistoryRow(request.startHistoryRow, trimBaseline: request.historyTrimBaseline) {
                case .mapped(let r, _): startMappedRow = r
                case .rejectedTrimmed: return (.rejectedTrimmed, false)
                case .rejectedBufferChanged: return (.rejectedBufferChanged, false)
                }

                let endMappedRow: Int
                switch resolveHistoryRow(request.endHistoryRow, trimBaseline: request.endHistoryTrimBaseline) {
                case .mapped(let r, _): endMappedRow = r
                case .rejectedTrimmed: return (.rejectedTrimmed, false)
                case .rejectedBufferChanged: return (.rejectedBufferChanged, false)
                }

                let a = (startMappedRow, max(0, min(terminal.cols, request.startCol)))
                let b = (endMappedRow, max(0, min(terminal.cols, request.endCol)))
                let (first, second) = a <= b ? (a, b) : (b, a)
                applied = TerminalSelectionRange(
                    startRow: first.0,
                    startCol: first.1,
                    endRow: second.0,
                    endCol: second.1
                )
            } else if request.startReflowGeneration == request.endReflowGeneration {
                // Both endpoints came from the same pre-reflow generation; start is inclusive, end is exclusive.
                let startRes = TerminalAnchoredSelectionReflowMapper.mapLogicalAnchorLocked(
                    logicalLineID: request.startLogicalLineID,
                    logicalCellOffset: request.startLogicalCellOffset,
                    isExclusiveEnd: false,
                    terminal: terminal
                )
                let endRes = TerminalAnchoredSelectionReflowMapper.mapLogicalAnchorLocked(
                    logicalLineID: request.endLogicalLineID,
                    logicalCellOffset: request.endLogicalCellOffset,
                    isExclusiveEnd: true,
                    terminal: terminal
                )
                switch (startRes, endRes) {
                case (.mapped(let sr, let sc), .mapped(let er, let ec)):
                    let a = (sr, sc)
                    let b = (er, ec)
                    let (first, second) = a <= b ? (a, b) : (b, a)
                    applied = TerminalSelectionRange(
                        startRow: first.0, startCol: first.1,
                        endRow: second.0, endCol: second.1
                    )
                case (.rejectedTrimmed, _), (_, .rejectedTrimmed):
                    return (.rejectedTrimmed, false)
                default:
                    return (.rejectedBufferChanged, false)
                }
            } else {
                // Cross-reflow drag: anchor and extent were captured on different reflow generations.
                enum CrossReflowEndpoint {
                    case mapped(start: (Int, Int), end: (Int, Int))
                    case rejected(TerminalAnchoredSelectionOutcome)
                }
                func mapEndpoint(
                    reflowGen: UInt64,
                    historyRow: Int,
                    col: Int,
                    span: Int,
                    trimBaseline: Int,
                    logicalID: UInt64?,
                    logicalOffset: Int?
                ) -> CrossReflowEndpoint {
                    if reflowGen == currentReflowGen {
                        switch resolveHistoryRow(historyRow, trimBaseline: trimBaseline) {
                        case .mapped(let r, _):
                            let sCol = max(0, min(terminal.cols, col))
                            let eCol = max(sCol, min(terminal.cols, col + max(1, span)))
                            return .mapped(start: (r, sCol), end: (r, eCol))
                        case .rejectedTrimmed:
                            return .rejected(.rejectedTrimmed)
                        case .rejectedBufferChanged:
                            return .rejected(.rejectedBufferChanged)
                        }
                    }
                    let startLookup = TerminalAnchoredSelectionReflowMapper.mapLogicalAnchorLocked(
                        logicalLineID: logicalID,
                        logicalCellOffset: logicalOffset,
                        isExclusiveEnd: false,
                        terminal: terminal
                    )
                    let endLookup = TerminalAnchoredSelectionReflowMapper.mapLogicalAnchorLocked(
                        logicalLineID: logicalID,
                        logicalCellOffset: logicalOffset.map { $0 + max(1, span) },
                        isExclusiveEnd: true,
                        terminal: terminal
                    )
                    switch (startLookup, endLookup) {
                    case (.mapped(let sr, let sc), .mapped(let er, let ec)):
                        return .mapped(start: (sr, sc), end: (er, ec))
                    case (.rejectedTrimmed, _), (_, .rejectedTrimmed):
                        return .rejected(.rejectedTrimmed)
                    default:
                        return .rejected(.rejectedBufferChanged)
                    }
                }

                let anchorResult = mapEndpoint(
                    reflowGen: request.startReflowGeneration,
                    historyRow: request.startHistoryRow,
                    col: request.startCol,
                    span: request.startColumnSpan,
                    trimBaseline: request.historyTrimBaseline,
                    logicalID: request.startLogicalLineID,
                    logicalOffset: request.startLogicalCellOffset
                )
                let extentResult = mapEndpoint(
                    reflowGen: request.endReflowGeneration,
                    historyRow: request.endHistoryRow,
                    col: request.endCol,
                    span: request.endColumnSpan,
                    trimBaseline: request.endHistoryTrimBaseline,
                    logicalID: request.endLogicalLineID,
                    logicalOffset: request.endLogicalCellOffset
                )
                switch (anchorResult, extentResult) {
                case (.mapped(let aStart, let aEnd), .mapped(let bStart, let bEnd)):
                    if aStart <= bStart {
                        applied = TerminalSelectionRange(
                            startRow: aStart.0, startCol: aStart.1,
                            endRow: bEnd.0, endCol: bEnd.1
                        )
                    } else {
                        applied = TerminalSelectionRange(
                            startRow: bStart.0, startCol: bStart.1,
                            endRow: aEnd.0, endCol: aEnd.1
                        )
                    }
                case (.rejected(.rejectedTrimmed), _), (_, .rejected(.rejectedTrimmed)):
                    return (.rejectedTrimmed, false)
                case (.rejected(let err), _):
                    return (err, false)
                case (_, .rejected(let err)):
                    return (err, false)
                }
            }

            let stored = applied.offset(by: linesTop)
            let changed = terminal.activeOverlay.selection != stored
            if changed {
                terminal.activeOverlay.selection = stored
            }
            return (.applied(applied), changed)
        }
    }

    /// Called by the parser's search producer between slices. Sort and index
    /// the hits off-lock; publication swaps the index and optional current hit.
    /// Switching `current` with unchanged `ranges` reuses the existing `TerminalHighlightIndex`.
    public func setSearchHighlights(
        _ ranges: [TerminalHighlightRange],
        current: TerminalHighlightRange? = nil
    ) {
        let resolved = resolveSearchHighlightIndex(ranges)
        var prepared = resolved.index
        var retiredAnchors: [TerminalSearchRowAnchor] = []
        withViewportMutation { terminal in
            if let existingSearch = terminal.activeOverlay.search {
                retiredAnchors = existingSearch.rowAnchors
                terminal.activeOverlay.search = nil
            }
            let changed = applySearchHighlightsLocked(
                prepared: &prepared,
                reused: resolved.reused,
                origin: terminal.buffer.linesTop,
                current: current,
                terminal: terminal,
                forceHighlightChange: false
            )
            return ((), changed)
        }
        // Any replaced index or anchors deallocate here, outside the lock.
        withExtendedLifetime(prepared) {}
        withExtendedLifetime(retiredAnchors) {}
    }

    /// Updates ONLY the active/current search match without rebuilding `TerminalHighlightIndex`.
    public func setCurrentSearchHighlight(_ current: TerminalHighlightRange?) {
        withViewportMutation { terminal in
            let changed = applyCurrentSearchHighlightLocked(current, terminal: terminal)
            return ((), changed)
        }
    }

    // MARK: - Shared In-Lock Viewport Primitives

    func applyScrollLocked(
        _ request: TerminalScrollRequest,
        terminal: Terminal
    ) -> (result: TerminalScrollState, changed: Bool) {
        guard !terminal.isCurrentBufferAlternate else {
            return (terminal.scrollState, false)
        }
        let buffer = terminal.buffer
        let top = buffer.yDisp
        let bottom = buffer.yBase
        let wasUserScrolling = terminal.userScrolling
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
        let nextUserScrolling = target < bottom
        let changed = (target != top) || (nextUserScrolling != wasUserScrolling)
        if changed {
            buffer.yDisp = target
            terminal.userScrolling = nextUserScrolling
        }
        return (terminal.scrollState, changed)
    }

    func applySearchHighlightsLocked(
        prepared: inout TerminalHighlightIndex,
        reused: Bool,
        origin: Int,
        current: TerminalHighlightRange?,
        terminal: Terminal,
        forceHighlightChange: Bool
    ) -> Bool {
        let existing = terminal.activeOverlay.highlights
        let highlightsUnchanged: Bool
        if forceHighlightChange {
            highlightsUnchanged = false
        } else if reused && existing.version == prepared.version {
            highlightsUnchanged = existing.isEmpty || terminal.activeOverlay.origin == origin
        } else if existing.isEmpty && prepared.isEmpty {
            highlightsUnchanged = true
        } else {
            highlightsUnchanged = false
        }

        if !highlightsUnchanged {
            swap(&terminal.activeOverlay.highlights, &prepared)
            terminal.activeOverlay.origin = origin
        }
        let currentChanged = applyCurrentSearchHighlightLocked(current, terminal: terminal)
        return !highlightsUnchanged || currentChanged
    }

    func applyCurrentSearchHighlightLocked(
        _ current: TerminalHighlightRange?,
        terminal: Terminal
    ) -> Bool {
        let nextCurrent = current.flatMap { r -> TerminalHighlightRange? in
            guard r.startRow >= 0, r.endRow >= r.startRow else { return nil }
            return r.offset(by: terminal.buffer.linesTop)
        }
        let changed = terminal.activeOverlay.currentHighlight != nextCurrent
        if changed {
            terminal.activeOverlay.currentHighlight = nextCurrent
        }
        return changed
    }
}
