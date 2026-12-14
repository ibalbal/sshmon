import Foundation

/// Geometry mapping for a single grapheme segment inside an active IME preedit overlay.
public struct TerminalPreeditSegmentGeometry: Equatable, Hashable, Sendable {
    public var graphemeIndex: Int
    public var utf16Range: Range<Int>
    /// Display column span relative to `TerminalPreeditGeometry.anchorCol`.
    public var displayColumns: Range<Int>
    /// Bounding rectangle in top-down points.
    public var rect: TerminalRect

    public init(
        graphemeIndex: Int,
        utf16Range: Range<Int>,
        displayColumns: Range<Int>,
        rect: TerminalRect
    ) {
        self.graphemeIndex = graphemeIndex
        self.utf16Range = utf16Range
        self.displayColumns = displayColumns
        self.rect = rect
    }
}

/// Unified preedit geometry linking grapheme clusters, UTF-16 offsets, display columns, and screen rects.
/// Used by macOS `NSTextInputClient` and iOS `UITextInput` for candidate window & caret placement.
public struct TerminalPreeditGeometry: Equatable, Sendable {
    public var text: String
    public var anchorCol: Int
    public var anchorViewportRow: Int
    /// Bounding pill rectangle in top-down points.
    public var pillRect: TerminalRect
    public var insertionUTF16Offset: Int
    public var insertionColumnOffset: Int
    /// Exact insertion caret rectangle in top-down points.
    public var insertionCaretRect: TerminalRect
    public var segments: [TerminalPreeditSegmentGeometry]

    public init(
        text: String,
        anchorCol: Int,
        anchorViewportRow: Int,
        pillRect: TerminalRect,
        insertionUTF16Offset: Int,
        insertionColumnOffset: Int,
        insertionCaretRect: TerminalRect,
        segments: [TerminalPreeditSegmentGeometry]
    ) {
        self.text = text
        self.anchorCol = anchorCol
        self.anchorViewportRow = anchorViewportRow
        self.pillRect = pillRect
        self.insertionUTF16Offset = insertionUTF16Offset
        self.insertionColumnOffset = insertionColumnOffset
        self.insertionCaretRect = insertionCaretRect
        self.segments = segments
    }

    /// Returns the top-down point rect for a UTF-16 range inside the preedit string.
    public func rect(forUTF16Range range: Range<Int>) -> TerminalRect {
        guard !segments.isEmpty else { return insertionCaretRect }
        var unionMinX = Double.infinity
        var unionMinY = Double.infinity
        var unionMaxX = -Double.infinity
        var unionMaxY = -Double.infinity
        for seg in segments where seg.utf16Range.overlaps(range) {
            unionMinX = min(unionMinX, seg.rect.minX)
            unionMinY = min(unionMinY, seg.rect.minY)
            unionMaxX = max(unionMaxX, seg.rect.maxX)
            unionMaxY = max(unionMaxY, seg.rect.maxY)
        }
        guard unionMinX.isFinite else { return insertionCaretRect }
        return TerminalRect(
            x: unionMinX,
            y: unionMinY,
            width: max(1.0, unionMaxX - unionMinX),
            height: max(1.0, unionMaxY - unionMinY)
        )
    }
}

/// Result of hitting a top-down point against a `TerminalPresentedSnapshot`.
public struct TerminalHitTestResult: Equatable, Hashable, Sendable {
    public var bufferGeneration: UInt64
    public var historyTrimBaseline: Int
    public var reflowGeneration: UInt64
    public var absoluteRow: Int
    public var historyRow: Int
    public var viewportRow: Int
    public var column: Int
    public var columnSpan: Int
    public var utf16Offset: Int
    public var logicalLineID: UInt64
    public var logicalCellOffset: Int
    public var hyperlink: String?
    public var cellRect: TerminalRect

    public init(
        bufferGeneration: UInt64,
        historyTrimBaseline: Int,
        absoluteRow: Int,
        historyRow: Int,
        viewportRow: Int,
        column: Int,
        utf16Offset: Int,
        hyperlink: String?,
        cellRect: TerminalRect,
        reflowGeneration: UInt64 = 0,
        columnSpan: Int = 1,
        logicalLineID: UInt64 = 0,
        logicalCellOffset: Int = 0
    ) {
        self.bufferGeneration = bufferGeneration
        self.historyTrimBaseline = historyTrimBaseline
        self.reflowGeneration = reflowGeneration
        self.absoluteRow = absoluteRow
        self.historyRow = historyRow
        self.viewportRow = viewportRow
        self.column = column
        self.columnSpan = max(1, columnSpan)
        self.utf16Offset = utf16Offset
        self.logicalLineID = logicalLineID
        self.logicalCellOffset = logicalCellOffset
        self.hyperlink = hyperlink
        self.cellRect = cellRect
    }
}
