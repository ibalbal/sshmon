import Foundation
import os

/// Zero-based viewport coordinates. A hidden or off-screen cursor is nil.
public struct TerminalFrameCursor: Equatable, Hashable, Sendable {
    public var col: Int
    public var row: Int

    public init(col: Int, row: Int) {
        self.col = col
        self.row = row
    }
}

public struct TerminalFrameModes: Equatable, Hashable, Sendable {
    public var altScreen: Bool
    public var reverseVideo: Bool
    public var cursorStyle: CursorStyle
    public var cursorBlink: Bool

    public init(
        altScreen: Bool,
        reverseVideo: Bool,
        cursorStyle: CursorStyle,
        cursorBlink: Bool
    ) {
        self.altScreen = altScreen
        self.reverseVideo = reverseVideo
        self.cursorStyle = cursorStyle
        self.cursorBlink = cursorBlink
    }
}

struct KittyPlaceholderRef: Equatable, Hashable, Sendable {
    let imageID: UInt32
    let placementID: UInt32
}

/// Value snapshot. The renderer never has to dereference a live BufferLine,
/// consult the engine's grapheme table, or resolve a recycled OSC 8 token.
public struct TerminalFrameLine: Sendable {
    public var identity: UInt64
    /// Stable paragraph identifier preserved across soft-wraps and width reflows.
    public var logicalLineID: UInt64
    /// Starting cell offset of this row within its logical paragraph (`0` for non-wrapped lines).
    public var logicalCellOffset: Int
    public var cells: [CharData]
    public var graphemes: [Int: String] = [:]
    public var hyperlinks: [Int: String] = [:]
    public var isWrapped: Bool
    public var semanticMark: TerminalSemanticMark?
    public var renderMode: BufferLine.RenderLineMode

    let sourceID: UInt64
    /// Cached Kitty Unicode placeholder `(imageID, placementID)` references on this line
    /// so `copyFrame` resolves virtual placements in O(visible) without rescanning cells.
    let kittyPlaceholderRefs: [KittyPlaceholderRef]

    /// Deterministic value initializer for fixed-frame tests and independent RowModel verification.
    public init(
        identity: UInt64,
        cells: [CharData],
        graphemes: [Int: String] = [:],
        hyperlinks: [Int: String] = [:],
        isWrapped: Bool = false,
        semanticMark: TerminalSemanticMark? = nil,
        renderMode: BufferLine.RenderLineMode = .single,
        logicalLineID: UInt64 = 0,
        logicalCellOffset: Int = 0
    ) {
        self.identity = identity
        self.logicalLineID = logicalLineID
        self.logicalCellOffset = logicalCellOffset
        self.cells = cells
        self.graphemes = graphemes
        self.hyperlinks = hyperlinks
        self.isWrapped = isWrapped
        self.semanticMark = semanticMark
        self.renderMode = renderMode
        self.sourceID = identity
        self.kittyPlaceholderRefs = []
    }

    init(
        sourceID: UInt64,
        identity: UInt64,
        logicalLineID: UInt64,
        logicalCellOffset: Int,
        cells: [CharData],
        isWrapped: Bool,
        semanticMark: TerminalSemanticMark?,
        renderMode: BufferLine.RenderLineMode,
        kittyPlaceholderRefs: [KittyPlaceholderRef]
    ) {
        self.sourceID = sourceID
        self.identity = identity
        self.logicalLineID = logicalLineID
        self.logicalCellOffset = logicalCellOffset
        self.cells = cells
        self.isWrapped = isWrapped
        self.semanticMark = semanticMark
        self.renderMode = renderMode
        self.kittyPlaceholderRefs = kittyPlaceholderRefs
    }

    fileprivate func matches(_ line: BufferLine?, cols: Int) -> Bool {
        guard let line else { return sourceID == 0 && cells.count == cols }
        return identity == line.contentGeneration
    }
}

/// Private to one render thread. Reuse this value across calls. Treat the
/// public fields as read-only between calls to preserve the incremental cache.
public struct TerminalRenderFrame: Sendable {
    public private(set) var renderGeneration: UInt64 = 0
    public private(set) var isAccessRevoked = false
    private(set) var renderTicket: TerminalRenderAccessTicket?

    fileprivate mutating func beginRead(_ ticket: TerminalRenderAccessTicket) {
        if renderTicket?.owner !== ticket.owner || renderGeneration != ticket.generation {
            self = TerminalRenderFrame()
            renderTicket = ticket
            renderGeneration = ticket.generation
        }
    }

    fileprivate mutating func invalidate(_ snapshot: TerminalRenderAccess.Snapshot) -> Bool {
        self = TerminalRenderFrame()
        renderGeneration = snapshot.generation
        isAccessRevoked = snapshot.mode == .revoked
        return true
    }

    public var cols = 0
    public var rows = 0
    public var lines: [TerminalFrameLine] = []
    public var firstLineAbsoluteIndex = 0
    public var cursor: TerminalFrameCursor?
    /// Logical input anchor separated from cursor visibility so IME works even when cursor is hidden.
    public var inputAnchor: TerminalInputAnchor = .zero
    public var modes = TerminalFrameModes(
        altScreen: false, reverseVideo: false, cursorStyle: .blinkBlock, cursorBlink: false)
    public var scroll = TerminalScrollState(
        topLine: 0, bottomLine: 0, isUserScrolling: false, unseenLinesBelow: 0, scrollbackLimit: 0)
    public var selection: TerminalSelectionRange?
    /// Visible (+ overscan) search highlight intersections.
    public var searchHighlights: [TerminalHighlightRange] = []
    /// Optional active/current search match intersecting the visible (+ overscan) rows.
    public var currentSearchHighlight: TerminalHighlightRange?
    /// Immutable 16-bit terminal palette snapshot with monotonic revision.
    public var palette: TerminalFramePalette = .default
    /// Frame-scoped visible (+ overscan) image placements and referenced immutable resources.
    public var images: TerminalFrameImages = .empty
    /// Deterministic cell geometry metrics installed on the guard (or `.default` prior to install).
    public var cellMetrics: TerminalCellMetrics = .default
    /// Monotonic update metadata for non-DEC erase coalescing, DEC+resize protection, and anchors.
    public var updateHint: TerminalFrameUpdateHint = .initial
    /// Indices into lines (including overscan) whose cell snapshots were rebuilt.
    /// Reposition reused rows by identity even if their new index isn't dirty.
    public var dirtyLines = IndexSet()
    private var synchronizedOutputRevision: UInt64 = 0
    /// Consumer-local baseline of the cursor row's `BufferLine.contentGeneration` and parser
    /// revision from the previously committed frame (keeps `changedRowCount` and `touchesCursorRow`
    /// unified on one per-consumer baseline, split-packet immune, and multi-consumer safe).
    private var lastCursorRowGeneration: UInt64 = 0
    private var lastParserContentRevision: UInt64 = 0

    public init() {}

    /// Fast path for edits in place. If a row moved (scroll, splice, reflow),
    /// index the prior snapshots once and reuse the overlapping rows by ID.
    private mutating func updateLines(
        _ terminal: Terminal,
        range: Range<Int>,
        scratch: inout FrameCopyScratch,
        retiredLines: inout [TerminalFrameLine]
    ) -> Bool {
        let source = terminal.buffer.lines
        dirtyLines.removeAll()
        let previousCount = lines.count
        if previousCount < range.count {
            lines.reserveCapacity(range.count)
        }
        var changed = previousCount != range.count
        var prior: [UInt64: Int]?
        var snapshots: [TerminalFrameLine] = []
        for (offset, absolute) in range.enumerated() {
            let line = source.existingLine(at: absolute)
            if offset < lines.count, lines[offset].matches(line, cols: terminal.cols) {
                continue
            }
            changed = true
            if prior == nil, let line, offset < previousCount, lines[offset].sourceID != line.cacheIdentity {
                snapshots = lines
                prior = Dictionary(minimumCapacity: snapshots.count)
                for i in snapshots.indices { prior?[snapshots[i].identity] = i }
            }
            let replacement: TerminalFrameLine
            if let line, let i = prior?[line.contentGeneration] {
                replacement = snapshots[i]
            } else {
                dirtyLines.insert(offset)
                var graphemeCount = 0
                var hyperlinkCount = 0
                replacement = TerminalFrameLine(
                    line,
                    terminal: terminal,
                    scratch: &scratch,
                    graphemeCount: &graphemeCount,
                    hyperlinkCount: &hyperlinkCount
                )
                if graphemeCount > 0 || hyperlinkCount > 0 {
                    scratch.pendingLines.append(
                        PendingLineMetadata(
                            offset: offset,
                            graphemeCount: graphemeCount,
                            hyperlinkCount: hyperlinkCount
                        )
                    )
                }
            }
            if offset < lines.count {
                if prior == nil {
                    retiredLines.append(lines[offset])
                }
                lines[offset] = replacement
            } else {
                lines.append(replacement)
            }
        }
        if lines.count > range.count {
            let excess = lines.count - range.count
            retiredLines.append(contentsOf: lines.suffix(excess))
            lines.removeLast(excess)
        }
        if !snapshots.isEmpty {
            retiredLines.append(contentsOf: snapshots)
        }
        return changed
    }

    /// Caller must hold the viewport lock. Kept separate to measure lock hold
    /// time independently of parser contention in the display benchmark.
    ///
    /// Return value ONLY indicates whether the terminal content snapshot changed; it does NOT
    /// dictate whether presentation/overlay/transform drawing is needed (§5.2.1).
    fileprivate mutating func update(
        from terminal: Terminal,
        guardState: TerminalStateGuard,
        scratch: inout FrameCopyScratch,
        retiredImages: inout TerminalFrameImages?,
        retiredLines: inout [TerminalFrameLine]
    ) -> Bool {
        // S6: always clear current-round dirtyLines BEFORE DEC 2026 early-return so callers
        // never observe stale dirty indices from a previous copyFrame call.
        dirtyLines.removeAll()
        guard !terminal.isSynchronizedOutputActive else { return false }

        let buffer = terminal.buffer
        let top = buffer.yDisp
        let bottom = top + terminal.rows
        let start = max(0, top - 1)
        let end = max(start, min(buffer.lines.count, bottom + 1))
        let visibleRange = start..<end

        let cursorBufferRow = buffer.yBase + buffer.y
        let cursorRow = cursorBufferRow - top
        let clampedCol = terminal.cols > 0 ? max(0, min(buffer.x, terminal.cols - 1)) : 0
        let cursorVisible = !terminal.cursorHidden && (0..<terminal.rows).contains(cursorRow)
        let newCursor = cursorVisible ? TerminalFrameCursor(col: clampedCol, row: cursorRow) : nil
        let newInputAnchor = TerminalInputAnchor(
            col: clampedCol,
            bufferRow: cursorBufferRow,
            viewportRow: cursorRow,
            isPendingWrap: buffer.hasPendingWrap || (terminal.cols > 0 && buffer.x >= terminal.cols),
            isCursorVisible: cursorVisible
        )
        let newModes = TerminalFrameModes(
            altScreen: terminal.isCurrentBufferAlternate, reverseVideo: terminal.reverseVideo,
            cursorStyle: terminal.options.cursorStyle, cursorBlink: terminal.cursorBlink)
        let newScroll = terminal.scrollState
        let newSelection = terminal.viewportSelection
        let highlights = terminal.viewportHighlights(intersecting: visibleRange)
        let newCurrentHighlight = terminal.viewportCurrentHighlight(intersecting: visibleRange)

        let meta = guardState.frameSnapshotMetadataLocked()
        let paletteChanged = palette.revision != meta.palette.revision
        let cellMetricsChanged = cellMetrics != meta.cellMetrics
        let imagesHeaderChanged = images.sourceGeneration != meta.imagesHeader.sourceGeneration
            || images.imageRevision != meta.imagesHeader.imageRevision
            || images.placementRevision != meta.imagesHeader.placementRevision
        let viewportChanged = firstLineAbsoluteIndex != start
            || lines.count != visibleRange.count
            || modes.altScreen != newModes.altScreen
            || cellMetricsChanged

        let hadPreviousFrame = cols > 0 && rows > 0
        let parserMutated = meta.parserContentRevision != lastParserContentRevision
        let visibleChangedRows: Int
        if parserMutated {
            let prevVisibleStart = scroll.topLine - firstLineAbsoluteIndex
            var count = 0
            for v in 0..<terminal.rows {
                let newLine = buffer.lines.existingLine(at: top + v)
                let prevIndex = prevVisibleStart + v
                if hadPreviousFrame, cols == terminal.cols, v < rows,
                   prevIndex >= 0, prevIndex < lines.count,
                   lines[prevIndex].matches(newLine, cols: terminal.cols) {
                    continue
                }
                count += 1
            }
            visibleChangedRows = count
        } else {
            visibleChangedRows = 0
        }

        let linesChanged = updateLines(
            terminal, range: visibleRange, scratch: &scratch, retiredLines: &retiredLines
        )

        let newImages: TerminalFrameImages?
        let imagesChanged: Bool
        if imagesHeaderChanged || linesChanged || viewportChanged {
            let extracted = guardState.copyVisibleImagesLocked(
                terminal: terminal,
                lines: lines,
                range: visibleRange
            )
            newImages = extracted
            imagesChanged = imagesHeaderChanged
                || extracted.visiblePlacements != images.visiblePlacements
                || extracted.resources.count != images.resources.count
                || extracted.resources.keys != images.resources.keys
        } else {
            newImages = nil
            imagesChanged = false
        }

        let hintChanged = updateHint.bufferGeneration != terminal.bufferGeneration
            || updateHint.historyTrimmedLines != buffer.linesTop
            || updateHint.eraseRevision != meta.eraseRevision
            || updateHint.resizeInterruptedSyncRevision != terminal.resizeInterruptedSyncRevision
            || updateHint.reflowGeneration != terminal.reflowGeneration
            || synchronizedOutputRevision != terminal.synchronizedOutputRevision

        guard linesChanged || cols != terminal.cols || rows != terminal.rows
            || firstLineAbsoluteIndex != start || cursor != newCursor
            || inputAnchor != newInputAnchor
            || modes != newModes || scroll != newScroll || selection != newSelection
            || searchHighlights != highlights
            || currentSearchHighlight != newCurrentHighlight
            || paletteChanged || imagesChanged || cellMetricsChanged || hintChanged
        else { return false }

        let newCursorLineGen = buffer.lines.existingLine(at: cursorBufferRow)?.contentGeneration ?? 0
        let cursorMoved = !hadPreviousFrame
            || newInputAnchor.col != inputAnchor.col
            || newInputAnchor.bufferRow != inputAnchor.bufferRow
        let cursorRowMutated = !hadPreviousFrame || newCursorLineGen != lastCursorRowGeneration
        let touchesCursorRow = parserMutated && (cursorMoved || cursorRowMutated)
        let frameChangedRowCount = parserMutated
            ? (visibleChangedRows > 0 ? visibleChangedRows : (cursorMoved ? 1 : 0))
            : 0

        cols = terminal.cols
        rows = terminal.rows
        firstLineAbsoluteIndex = start
        cursor = newCursor
        inputAnchor = newInputAnchor
        modes = newModes
        scroll = newScroll
        selection = newSelection
        searchHighlights = highlights
        currentSearchHighlight = newCurrentHighlight
        if paletteChanged {
            palette = meta.palette
        }
        if let newImages {
            retiredImages = images
            images = newImages
        }
        if cellMetricsChanged {
            cellMetrics = meta.cellMetrics
        }
        synchronizedOutputRevision = terminal.synchronizedOutputRevision
        lastCursorRowGeneration = newCursorLineGen
        lastParserContentRevision = meta.parserContentRevision
        let nextContentRevision = max(updateHint.contentRevision &+ 1, meta.contentRevision)
        updateHint = TerminalFrameUpdateHint(
            contentRevision: nextContentRevision,
            bufferGeneration: terminal.bufferGeneration,
            historyTrimmedLines: buffer.linesTop,
            eraseRevision: meta.eraseRevision,
            synchronizedRevision: terminal.synchronizedOutputRevision,
            resizeInterruptedSyncRevision: terminal.resizeInterruptedSyncRevision,
            reflowGeneration: terminal.reflowGeneration,
            lastMutationTime: meta.lastMutationTime,
            changedRowCount: frameChangedRowCount,
            touchesCursorRow: touchesCursorRow
        )
        return true
    }
}

public struct TerminalRenderSource: Sendable {
    private let state: TerminalStateGuard
    var renderAccess: TerminalRenderAccess { state.renderAccess }

    public init(state: TerminalStateGuard) {
        self.state = state
    }

    /// Monotonic process-unique identity of the underlying terminal state guard (ABA-free session isolation).
    public var sourceID: UInt64 {
        state.sourceID
    }

    /// Subscribes `invalidation` weakly to `.content` updates from this source and immediately
    /// requests an initial complete frame. The returned binding unbinds idempotently.
    public func bind(to invalidation: TerminalRenderInvalidation) -> TerminalRenderBinding {
        state.bind(to: invalidation)
    }

    /// Call once per display tick when `.content` is pending. Keep glyph shaping, drawing and
    /// presentation outside this method. Returns `true` iff the terminal content snapshot changed.
    public func copyFrame(into frame: inout TerminalRenderFrame) -> Bool {
        copyFrame(into: &frame, onLock: {}, onUnlock: {})
    }

    // Benchmark only. Mark lock entry to distinguish lock contention from copying.
    func copyFrame(into frame: inout TerminalRenderFrame, onLock: () -> Void) -> Bool {
        copyFrame(into: &frame, onLock: onLock, onUnlock: {})
    }

    /// Separates lock wait (`onLock`), in-lock copy (`onUnlock`), and off-lock cleanup for diagnostics and benchmarks.
    public func copyFrame(
        into frame: inout TerminalRenderFrame,
        onLock: () -> Void,
        onUnlock: () -> Void
    ) -> Bool {
        copyFrame(into: &frame, onLock: onLock, onUnlock: onUnlock, beforeMaterialization: {})
    }

    func copyFrame(
        into frame: inout TerminalRenderFrame, onLock: () -> Void,
        onUnlock: () -> Void, beforeMaterialization: () -> Void
    ) -> Bool {
        let access = renderAccess.snapshot
        guard access.mode == .allowed else { return frame.invalidate(access) }
        let ticket = TerminalRenderAccessTicket(owner: renderAccess, generation: access.generation)
        // A different source must never inherit the previous session's visible frame.
        let replacingContent = !frame.lines.isEmpty &&
            (frame.renderTicket?.owner !== renderAccess || frame.renderGeneration != access.generation)
        frame.beginRead(ticket)
        guard !access.paused else { return false }
        // Retain the last presented frame until the handoff, including a pause racing materialization.
        var pending = frame
        var retiredImages: TerminalFrameImages?
        var retiredLines: [TerminalFrameLine] = []
        var scratch = FrameCopyScratch()
        defer {
            withExtendedLifetime(retiredImages) {}
            withExtendedLifetime(retiredLines) {}
            withExtendedLifetime(scratch) {}
        }
        let changed = state.withViewportLock { terminal in
            onLock()
            defer { onUnlock() }
            guard ticket.isCurrent else { return false }
            return pending.update(
                from: terminal,
                guardState: state,
                scratch: &scratch,
                retiredImages: &retiredImages,
                retiredLines: &retiredLines
            )
        }
        beforeMaterialization()
        pending.materializePendingLines(using: scratch)
        guard ticket.commit({ swap(&pending, &frame) }) else {
            let current = renderAccess.snapshot
            guard !current.displays(access.generation) else { return false }
            return frame.invalidate(current)
        }
        return changed || replacingContent
    }
}
