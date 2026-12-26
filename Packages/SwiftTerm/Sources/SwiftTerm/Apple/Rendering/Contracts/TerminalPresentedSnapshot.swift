import Foundation

/// Bidirectional mapping between a terminal cell column span, grapheme index, and UTF-16 offset
/// within `TerminalPresentedLine.text`.
public struct TerminalCellTextMapping: Equatable, Hashable, Sendable {
    /// Zero-based starting cell column.
    public var column: Int
    /// Number of terminal grid columns occupied (`1` for standard, `2` for wide CJK/emoji).
    public var columnSpan: Int
    /// UTF-16 code unit range in `TerminalPresentedLine.text`.
    public var utf16Range: Range<Int>
    /// Zero-based grapheme cluster index in `TerminalPresentedLine.text`.
    public var graphemeIndex: Int
    /// True if this cell is an empty fill or wide-character continuation placeholder.
    public var isPlaceholder: Bool

    public init(
        column: Int,
        columnSpan: Int,
        utf16Range: Range<Int>,
        graphemeIndex: Int,
        isPlaceholder: Bool = false
    ) {
        self.column = column
        self.columnSpan = max(1, columnSpan)
        self.utf16Range = utf16Range
        self.graphemeIndex = graphemeIndex
        self.isPlaceholder = isPlaceholder
    }
}

/// Immutable presented text and cell-geometry descriptor for one visible (or overscan) line.
public struct TerminalPresentedLine: Equatable, Sendable {
    public var identity: UInt64
    /// Zero-based absolute row index in the active buffer at presentation time.
    public var absoluteRow: Int
    /// Immutable monotonic history row (`historyTrimBaseline + absoluteRow`).
    public var historyRow: Int
    /// Viewport-relative row (`absoluteRow - viewportStartLine`; may be `-1` or `rows` for overscan).
    public var viewportRow: Int
    /// Rendered logical text of this row (without synthetic trailing padding beyond content if trimmed,
    /// matching `cellMappings` UTF-16 offsets).
    public var text: String
    /// True if this line soft-wrapped from the preceding buffer line.
    public var isWrappedFromPrevious: Bool
    /// Ordered cell <-> grapheme <-> UTF-16 entries sorted by ascending `column`.
    public var cellMappings: [TerminalCellTextMapping]
    /// Resolved OSC 8 hyperlinks keyed by zero-based column.
    public var hyperlinks: [Int: String]
    public var semanticMark: TerminalSemanticMark?
    /// Row bounding rect in top-down points.
    public var lineRect: TerminalRect
    /// Stable logical paragraph identifier preserved across soft-wraps & width reflows.
    public var logicalLineID: UInt64
    /// Starting cell offset of this row within its logical paragraph (`0` for non-wrapped lines).
    public var logicalCellOffset: Int
    /// Authoritative per-line geometric transform (DEC scaling, pixel rounding, clip rect).
    public var lineTransform: TerminalPresentedLineTransform

    public init(
        identity: UInt64,
        absoluteRow: Int,
        historyRow: Int,
        viewportRow: Int,
        text: String,
        isWrappedFromPrevious: Bool,
        cellMappings: [TerminalCellTextMapping],
        hyperlinks: [Int: String] = [:],
        semanticMark: TerminalSemanticMark? = nil,
        lineRect: TerminalRect,
        logicalLineID: UInt64 = 0,
        logicalCellOffset: Int = 0,
        lineTransform: TerminalPresentedLineTransform? = nil
    ) {
        self.identity = identity
        self.absoluteRow = absoluteRow
        self.historyRow = historyRow
        self.viewportRow = viewportRow
        self.text = text
        self.isWrappedFromPrevious = isWrappedFromPrevious
        self.cellMappings = cellMappings
        self.hyperlinks = hyperlinks
        self.semanticMark = semanticMark
        self.lineRect = lineRect
        self.logicalLineID = logicalLineID
        self.logicalCellOffset = logicalCellOffset
        self.lineTransform = lineTransform ?? TerminalPresentedLineTransform(
            renderMode: .single,
            rowOriginXPixels: Float(lineRect.x),
            rowOriginYPixels: 0,
            clipRect: lineRect
        )
    }

    /// Resolves a zero-based cell column to its exact mapping entry (matching both halves of wide chars).
    public func mapping(forColumn column: Int) -> TerminalCellTextMapping? {
        for entry in cellMappings {
            if column >= entry.column && column < entry.column + entry.columnSpan {
                return entry
            }
            if entry.column > column {
                break
            }
        }
        return nil
    }

    /// Resolves a UTF-16 code unit offset in `text` to its starting terminal column.
    public func column(forUTF16Offset offset: Int) -> Int {
        guard !cellMappings.isEmpty else { return 0 }
        for entry in cellMappings {
            if offset >= entry.utf16Range.lowerBound && offset < entry.utf16Range.upperBound {
                return entry.column
            }
            if offset < entry.utf16Range.lowerBound {
                return entry.column
            }
        }
        if let last = cellMappings.last {
            return last.column + last.columnSpan
        }
        return 0
    }

    /// Resolves a cell column to its UTF-16 range inside `text`.
    public func utf16Range(forColumn column: Int) -> Range<Int>? {
        mapping(forColumn: column)?.utf16Range
    }

    /// Bounding rectangle in top-down points for a single cell/wide-char using this line's authoritative transform.
    public func cellRectPoints(
        column: Int,
        columnSpan: Int = 1,
        layout: TerminalLayoutSnapshot,
        clipped: Bool = false
    ) -> TerminalRect {
        lineTransform.cellRectPoints(column: column, columnSpan: columnSpan, layout: layout, clipped: clipped)
    }

    /// Bounding rectangle in top-down points for a column range on this line using `lineTransform`.
    public func rect(forColumnRange columns: Range<Int>, layout: TerminalLayoutSnapshot) -> TerminalRect {
        let lower = max(0, columns.lowerBound)
        let upper = max(lower + 1, columns.upperBound)
        return lineTransform.cellRectPoints(column: lower, columnSpan: upper - lower, layout: layout, clipped: false)
    }
}

/// Single authoritative immutable pixel <-> text snapshot paired 1:1 with each presented
/// `TerminalRenderScene` (§5.2.1).
///
/// Platform hit-testing, mouse/touch selection, link activation, visible copy, IME candidate
/// positioning, selection handles, and VoiceOver read exclusively from this snapshot — NEVER
/// accessing a live `Terminal`, waiting on the GPU, or triggering row re-shaping.
public struct TerminalPresentedSnapshot: Equatable, Sendable {
    public var sessionID: UInt64
    public var bindingGeneration: UInt64
    public var bufferGeneration: UInt64
    /// Scrollback trim baseline (`buffer.linesTop`) matching `visibleLines`.
    public var historyTrimBaseline: Int
    /// Width reflow generation matching `visibleLines`.
    public var reflowGeneration: UInt64
    /// Top visible buffer line (`scroll.topLine` / `yDisp`).
    public var viewportStartLine: Int
    /// Scene revision that produced this snapshot.
    public var sceneRevision: UInt64
    /// Monotonic revision that changes ONLY when visible text/layout/selection changes;
    /// blink phase and pure theme color changes MUST NOT advance this revision.
    public var textContentRevision: UInt64
    public var layout: TerminalLayoutSnapshot
    /// Effective top-down logical clip rectangle in points (shared by drawing, hit-test, IME, accessibility).
    public var clipRect: TerminalRect
    /// Visible rows plus available top/bottom overscan lines in ascending `absoluteRow` order.
    public var visibleLines: [TerminalPresentedLine]
    public var selection: TerminalSelectionRange?
    /// Logical cursor buffer anchor independent of cursor visibility.
    public var inputAnchor: TerminalInputAnchor
    /// Active insertion rect in top-down points (IME caret if composing, else input anchor cell rect).
    public var insertionPointRect: TerminalRect?
    public var preeditGeometry: TerminalPreeditGeometry?

    public init(
        sessionID: UInt64 = 0,
        bindingGeneration: UInt64 = 0,
        bufferGeneration: UInt64 = 0,
        historyTrimBaseline: Int = 0,
        viewportStartLine: Int = 0,
        sceneRevision: UInt64 = 0,
        textContentRevision: UInt64 = 0,
        layout: TerminalLayoutSnapshot = .default,
        visibleLines: [TerminalPresentedLine] = [],
        selection: TerminalSelectionRange? = nil,
        inputAnchor: TerminalInputAnchor = .zero,
        insertionPointRect: TerminalRect? = nil,
        preeditGeometry: TerminalPreeditGeometry? = nil,
        reflowGeneration: UInt64 = 0,
        clipRect: TerminalRect? = nil
    ) {
        self.sessionID = sessionID
        self.bindingGeneration = bindingGeneration
        self.bufferGeneration = bufferGeneration
        self.historyTrimBaseline = historyTrimBaseline
        self.reflowGeneration = reflowGeneration
        self.viewportStartLine = viewportStartLine
        self.sceneRevision = sceneRevision
        self.textContentRevision = textContentRevision
        self.layout = layout
        self.clipRect = clipRect ?? layout.viewportBoundsPoints
        self.visibleLines = visibleLines
        self.selection = selection
        self.inputAnchor = inputAnchor
        self.insertionPointRect = insertionPointRect
        self.preeditGeometry = preeditGeometry
    }

    public func line(forViewportRow viewportRow: Int) -> TerminalPresentedLine? {
        visibleLines.first { $0.viewportRow == viewportRow }
    }

    public func line(forAbsoluteRow absoluteRow: Int) -> TerminalPresentedLine? {
        visibleLines.first { $0.absoluteRow == absoluteRow }
    }

    public func line(forHistoryRow historyRow: Int) -> TerminalPresentedLine? {
        visibleLines.first { $0.historyRow == historyRow }
    }

    /// Maps a top-down view point into an exact history-anchored cell hit using each line's unified
    /// `TerminalPresentedLineTransform` (respecting viewport scaling/panning, DEC scaling, pixel rounding,
    /// overscan, and `clipRect`). Returns `nil` when `clipRect` is empty.
    public func hitTest(point: TerminalPoint) -> TerminalHitTestResult? {
        guard !visibleLines.isEmpty, !clipRect.isEmpty else { return nil }
        let maxX = max(clipRect.minX, clipRect.maxX - 1e-6)
        let maxY = max(clipRect.minY, clipRect.maxY - 1e-6)
        let effectiveViewPoint = TerminalPoint(
            x: min(max(point.x, clipRect.minX), maxX),
            y: min(max(point.y, clipRect.minY), maxY)
        )
        let gridPoint = layout.viewportTransform.viewToGrid(effectiveViewPoint)

        let matchedLine: TerminalPresentedLine
        if let containing = visibleLines.first(where: { effectiveViewPoint.y >= $0.lineRect.minY && effectiveViewPoint.y < $0.lineRect.maxY }) {
            matchedLine = containing
        } else {
            let targetViewportRow = layout.viewportRow(atPointY: gridPoint.y)
            if let exact = line(forViewportRow: targetViewportRow) {
                matchedLine = exact
            } else if let first = visibleLines.first, targetViewportRow < first.viewportRow {
                matchedLine = first
            } else if let last = visibleLines.last {
                matchedLine = last
            } else {
                return nil
            }
        }

        let rawCol = matchedLine.lineTransform.clampedColumn(atGridPointX: gridPoint.x, layout: layout)
        let mapping = matchedLine.mapping(forColumn: rawCol)
        let col = mapping?.column ?? rawCol
        let span = mapping?.columnSpan ?? 1
        let utf16Offset = mapping?.utf16Range.lowerBound ?? matchedLine.text.utf16.count
        let rect = matchedLine.cellRectPoints(column: col, columnSpan: span, layout: layout, clipped: false)
        return TerminalHitTestResult(
            bufferGeneration: bufferGeneration,
            historyTrimBaseline: historyTrimBaseline,
            absoluteRow: matchedLine.absoluteRow,
            historyRow: matchedLine.historyRow,
            viewportRow: matchedLine.viewportRow,
            column: col,
            utf16Offset: utf16Offset,
            hyperlink: matchedLine.hyperlinks[col] ?? matchedLine.hyperlinks[rawCol],
            cellRect: rect,
            reflowGeneration: reflowGeneration,
            columnSpan: span,
            logicalLineID: matchedLine.logicalLineID,
            logicalCellOffset: matchedLine.logicalCellOffset + col
        )
    }

    /// Maps a top-down view point to authoritative cell and SGR-Pixel (DECSET 1016) coordinates.
    /// Subtracts viewport padding and row-0 origin so the top-left of cell `(0, 0)` maps to pixel `(0, 0)`,
    /// clamped strictly within the authoritative grid extent.
    public func mouseCoordinates(atViewPoint point: TerminalPoint) -> (col: Int, row: Int, pixelX: Int, pixelY: Int)? {
        guard let hit = hitTest(point: point) else { return nil }
        let maxX = max(clipRect.minX, clipRect.maxX - 1e-6)
        let maxY = max(clipRect.minY, clipRect.maxY - 1e-6)
        let clampedView = TerminalPoint(
            x: min(max(point.x, clipRect.minX), maxX),
            y: min(max(point.y, clipRect.minY), maxY)
        )
        let gridPoint = layout.viewportTransform.viewToGrid(clampedView)
        let pixels = layout.sgrPixelCoordinates(forGridPoint: gridPoint)
        return (
            col: max(0, min(max(0, layout.columns - 1), hit.column)),
            row: max(0, min(max(0, layout.rows - 1), hit.viewportRow)),
            pixelX: pixels.pixelX,
            pixelY: pixels.pixelY
        )
    }

    /// Constructs a history-anchored selection request from two hit-test endpoints while preserving
    /// BOTH endpoints' original `bufferGeneration`, `historyTrimBaseline`, `reflowGeneration`,
    /// mouse-down anchor coordinates, and logical-line anchors (NEVER overwriting from `self`).
    public func makeAnchoredSelectionRequest(
        from start: TerminalHitTestResult,
        to end: TerminalHitTestResult
    ) -> TerminalAnchoredSelectionRequest {
        if start.reflowGeneration == end.reflowGeneration {
            let a = (start.historyRow, start.column)
            let b = (end.historyRow, end.column)
            let isReverse = b < a
            let (first, second) = isReverse ? (end, start) : (start, end)
            let fallbackSpan: Int
            if second.bufferGeneration == bufferGeneration && second.reflowGeneration == reflowGeneration {
                fallbackSpan = line(forHistoryRow: second.historyRow)?.mapping(forColumn: second.column)?.columnSpan ?? 1
            } else {
                fallbackSpan = 1
            }
            let endSpan = max(second.columnSpan, fallbackSpan)
            let endColExclusive = min(max(layout.columns, second.column + endSpan), second.column + endSpan)
            let clampedEndCol = (second.bufferGeneration == bufferGeneration && second.reflowGeneration == reflowGeneration)
                ? min(layout.columns, second.column + endSpan)
                : endColExclusive
            return TerminalAnchoredSelectionRequest(
                bufferGeneration: start.bufferGeneration,
                historyTrimBaseline: first.historyTrimBaseline,
                startHistoryRow: first.historyRow,
                startCol: first.column,
                endHistoryRow: second.historyRow,
                endCol: clampedEndCol,
                endBufferGeneration: end.bufferGeneration,
                endHistoryTrimBaseline: second.historyTrimBaseline,
                startReflowGeneration: first.reflowGeneration,
                endReflowGeneration: second.reflowGeneration,
                anchorHistoryRow: start.historyRow,
                anchorCol: start.column,
                startLogicalLineID: first.logicalLineID != 0 ? first.logicalLineID : nil,
                startLogicalCellOffset: first.logicalLineID != 0 ? first.logicalCellOffset : nil,
                endLogicalLineID: second.logicalLineID != 0 ? second.logicalLineID : nil,
                endLogicalCellOffset: second.logicalLineID != 0 ? (second.logicalCellOffset + endSpan) : nil,
                startColumnSpan: first.columnSpan,
                endColumnSpan: endSpan,
                isReverseDrag: isReverse
            )
        }

        // Cross-reflow drag: preserve both endpoints with their distinct reflow generations & logical anchors.
        return TerminalAnchoredSelectionRequest(
            bufferGeneration: start.bufferGeneration,
            historyTrimBaseline: start.historyTrimBaseline,
            startHistoryRow: start.historyRow,
            startCol: start.column,
            endHistoryRow: end.historyRow,
            endCol: end.column,
            endBufferGeneration: end.bufferGeneration,
            endHistoryTrimBaseline: end.historyTrimBaseline,
            startReflowGeneration: start.reflowGeneration,
            endReflowGeneration: end.reflowGeneration,
            anchorHistoryRow: start.historyRow,
            anchorCol: start.column,
            startLogicalLineID: start.logicalLineID != 0 ? start.logicalLineID : nil,
            startLogicalCellOffset: start.logicalLineID != 0 ? start.logicalCellOffset : nil,
            endLogicalLineID: end.logicalLineID != 0 ? end.logicalLineID : nil,
            endLogicalCellOffset: end.logicalLineID != 0 ? end.logicalCellOffset : nil,
            startColumnSpan: start.columnSpan,
            endColumnSpan: end.columnSpan,
            isReverseDrag: false
        )
    }

    /// Returns the top-down point rect for a specific buffer row and column via unified `lineTransform`.
    public func characterRect(absoluteRow: Int, column: Int) -> TerminalRect? {
        guard let line = line(forAbsoluteRow: absoluteRow) else { return nil }
        let mapping = line.mapping(forColumn: column)
        let maxCol = max(0, line.lineTransform.visibleColumnCount(layout: layout) - 1)
        let startCol = mapping?.column ?? max(0, min(maxCol, column))
        let span = mapping?.columnSpan ?? 1
        return line.cellRectPoints(column: startCol, columnSpan: span, layout: layout, clipped: false)
    }

    /// Returns unified selection start & end handle anchor rects derived from `visibleLines` + `lineTransform`.
    public func selectionHandleRects() -> (start: TerminalRect, end: TerminalRect)? {
        guard let sel = selection else { return nil }
        let (sRow, sCol, eRow, eCol) = (sel.startRow, sel.startCol) <= (sel.endRow, sel.endCol)
            ? (sel.startRow, sel.startCol, sel.endRow, sel.endCol)
            : (sel.endRow, sel.endCol, sel.startRow, sel.startCol)
        guard let startLine = line(forAbsoluteRow: sRow),
              let endLine = line(forAbsoluteRow: eRow) else {
            return nil
        }
        let startRect = startLine.cellRectPoints(column: max(0, sCol), columnSpan: 1, layout: layout, clipped: true)
        let endEdgeCol = max(0, eCol - 1)
        let endCell = endLine.cellRectPoints(column: endEdgeCol, columnSpan: 1, layout: layout, clipped: true)
        let handleW = max(1.0, 2.0 / max(1.0, layout.scale))
        let startHandle = TerminalRect(x: startRect.minX, y: startRect.minY, width: handleW, height: startRect.height)
        let endHandle = TerminalRect(x: max(endCell.minX, endCell.maxX - handleW), y: endCell.minY, width: handleW, height: endCell.height)
        return (startHandle, endHandle)
    }

    /// Returns the hyperlink URL and unified top-down rects for a contiguous link run on `absoluteRow`.
    public func hyperlinkRects(atAbsoluteRow absoluteRow: Int, column: Int) -> (url: String, rects: [TerminalRect])? {
        guard let line = line(forAbsoluteRow: absoluteRow),
              let url = line.hyperlinks[column] else {
            return nil
        }
        var lo = column
        while lo > 0 && line.hyperlinks[lo - 1] == url { lo -= 1 }
        var hi = column + 1
        while hi < layout.columns && line.hyperlinks[hi] == url { hi += 1 }
        let rect = line.cellRectPoints(column: lo, columnSpan: hi - lo, layout: layout, clipped: true)
        return rect.isEmpty ? nil : (url, [rect])
    }

    /// Returns the clipped top-down accessibility frame for a presented line (VoiceOver single geometry source).
    public func accessibilityLineFrame(forAbsoluteRow absoluteRow: Int) -> TerminalRect? {
        guard let line = line(forAbsoluteRow: absoluteRow) else { return nil }
        return line.lineRect.intersection(clipRect)
    }

    /// Concatenates visible rows (`0..<layout.rows`) respecting soft-wrap boundaries.
    public func visibleText() -> String {
        let inViewport = visibleLines.filter { $0.viewportRow >= 0 && $0.viewportRow < layout.rows }
        var output = ""
        for (idx, line) in inViewport.enumerated() {
            if idx > 0 && !line.isWrappedFromPrevious {
                output.append("\n")
            }
            output.append(line.text)
        }
        return output
    }

    /// Extracts text covered by `selection` within the visible (+ overscan) lines of this snapshot.
    public func selectedTextInVisibleLines() -> String? {
        guard let sel = selection else { return nil }
        let matched = visibleLines.filter { $0.absoluteRow >= sel.startRow && $0.absoluteRow <= sel.endRow }
        guard !matched.isEmpty else { return nil }
        var output = ""
        for (idx, line) in matched.enumerated() {
            if idx > 0 && !line.isWrappedFromPrevious {
                output.append("\n")
            }
            let startCol = line.absoluteRow == sel.startRow ? sel.startCol : 0
            let endCol = line.absoluteRow == sel.endRow ? sel.endCol : layout.columns
            guard endCol > startCol else { continue }
            var startUTF16: Int?
            var endUTF16 = 0
            for entry in line.cellMappings where !entry.isPlaceholder {
                let entryEnd = entry.column + entry.columnSpan
                if entryEnd > startCol && entry.column < endCol {
                    if startUTF16 == nil { startUTF16 = entry.utf16Range.lowerBound }
                    endUTF16 = max(endUTF16, entry.utf16Range.upperBound)
                }
            }
            if let s = startUTF16, endUTF16 >= s {
                let utf16 = line.text.utf16
                let lo = utf16.index(utf16.startIndex, offsetBy: min(s, utf16.count))
                let hi = utf16.index(utf16.startIndex, offsetBy: min(endUTF16, utf16.count))
                output.append(String(line.text[lo..<hi]))
            }
        }
        return output
    }
}
