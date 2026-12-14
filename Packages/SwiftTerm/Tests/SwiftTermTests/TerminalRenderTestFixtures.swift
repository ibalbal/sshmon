import Foundation
@testable import SwiftTerm

/// Deterministic fixed-value builders for `TerminalRenderFrame`, `TerminalPresentationState`,
/// `TerminalPresentedSnapshot`, and `TerminalRenderScene` so Agent B (RowModel) and Agent C
/// (Surface / Scheduler / Metal) can compile and unit-test completely independently.
enum TerminalRenderFixtureBuilder {
    /// Builds a `TerminalFrameLine` from plain text (handles ASCII and double-width CJK/emoji
    /// deterministically via simple width rules for unit fixtures).
    static func makeLine(
        identity: UInt64,
        text: String,
        cols: Int = 80,
        isWrapped: Bool = false,
        hyperlinks: [Int: String] = [:],
        semanticMark: TerminalSemanticMark? = nil,
        renderMode: BufferLine.RenderLineMode = .single,
        attribute: Attribute = Attribute(fg: .defaultColor, bg: .defaultColor, style: .none)
    ) -> TerminalFrameLine {
        var cells = Array(repeating: CharData(attribute: attribute), count: max(1, cols))
        var graphemes: [Int: String] = [:]
        var col = 0
        for ch in text {
            guard col < cols else { break }
            let width = estimatedColumnWidth(of: ch)
            if width == 2 && col + 1 >= cols {
                break
            }
            var cell = CharData(attribute: attribute)
            let scalars = ch.unicodeScalars
            if scalars.count == 1, let first = scalars.first, first.value < UInt32(1 << 22) {
                cell.setValue(code: Int32(first.value), size: Int32(width))
            } else {
                // Non-simple grapheme cluster: place high sentinel code and store exact grapheme text.
                cell.setValue(code: Int32(1 << 22) + Int32(col), size: Int32(width))
                graphemes[col] = String(ch)
            }
            cells[col] = cell
            if width == 2 && col + 1 < cols {
                var trail = CharData(attribute: attribute)
                trail.setValue(code: 0, size: 0)
                cells[col + 1] = trail
            }
            col += width
        }
        return TerminalFrameLine(
            identity: identity,
            cells: cells,
            graphemes: graphemes,
            hyperlinks: hyperlinks,
            isWrapped: isWrapped,
            semanticMark: semanticMark,
            renderMode: renderMode
        )
    }

    /// Builds a complete deterministic `TerminalRenderFrame` without requiring a live `Terminal`.
    static func makeFrame(
        lines textLines: [String],
        cols: Int = 80,
        rows: Int = 24,
        firstLineAbsoluteIndex: Int = 0,
        scrollTopLine: Int = 0,
        scrollBottomLine: Int = 0,
        cursor: TerminalFrameCursor? = TerminalFrameCursor(col: 0, row: 0),
        inputAnchor: TerminalInputAnchor? = nil,
        modes: TerminalFrameModes = TerminalFrameModes(
            altScreen: false,
            reverseVideo: false,
            cursorStyle: .blinkBlock,
            cursorBlink: true
        ),
        selection: TerminalSelectionRange? = nil,
        searchHighlights: [TerminalHighlightRange] = [],
        currentSearchHighlight: TerminalHighlightRange? = nil,
        palette: TerminalFramePalette = .default,
        images: TerminalFrameImages = .empty,
        cellMetrics: TerminalCellMetrics = .default,
        updateHint: TerminalFrameUpdateHint = TerminalFrameUpdateHint(contentRevision: 1, bufferGeneration: 1),
        identityBase: UInt64 = 1000,
        dirtyAll: Bool = true
    ) -> TerminalRenderFrame {
        var frame = TerminalRenderFrame()
        frame.cols = cols
        frame.rows = rows
        frame.firstLineAbsoluteIndex = firstLineAbsoluteIndex
        frame.lines = textLines.enumerated().map { idx, text in
            makeLine(identity: identityBase + UInt64(idx), text: text, cols: cols)
        }
        frame.cursor = cursor
        if let inputAnchor {
            frame.inputAnchor = inputAnchor
        } else {
            let anchorCol = cursor?.col ?? 0
            let anchorViewportRow = cursor?.row ?? 0
            frame.inputAnchor = TerminalInputAnchor(
                col: anchorCol,
                bufferRow: scrollTopLine + anchorViewportRow,
                viewportRow: anchorViewportRow,
                isPendingWrap: false,
                isCursorVisible: cursor != nil
            )
        }
        frame.modes = modes
        frame.scroll = TerminalScrollState(
            topLine: scrollTopLine,
            bottomLine: max(scrollTopLine, scrollBottomLine),
            isUserScrolling: scrollTopLine < scrollBottomLine,
            unseenLinesBelow: 0,
            scrollbackLimit: 10_000
        )
        frame.selection = selection
        frame.searchHighlights = searchHighlights
        frame.currentSearchHighlight = currentSearchHighlight
        frame.palette = palette
        frame.images = images
        frame.cellMetrics = cellMetrics
        frame.updateHint = updateHint
        if dirtyAll {
            frame.dirtyLines = IndexSet(integersIn: 0..<frame.lines.count)
        }
        return frame
    }

    /// Builds a deterministic RGBA image resource for M2 placement/texture unit tests.
    static func makeRGBAImageResource(
        sourceGeneration: UInt64 = 1,
        resourceID: UInt64 = 1,
        revision: UInt64 = 1,
        width: Int = 16,
        height: Int = 16,
        rgba: (UInt8, UInt8, UInt8, UInt8) = (0x20, 0x80, 0xE0, 0xFF),
        isPremultiplied: Bool = false
    ) -> TerminalImageResource {
        let count = max(1, width) * max(1, height)
        var bytes = Data(capacity: count * 4)
        for _ in 0..<count {
            bytes.append(contentsOf: [rgba.0, rgba.1, rgba.2, rgba.3])
        }
        let key = ImageResourceKey(
            sourceGeneration: sourceGeneration,
            resourceID: resourceID,
            revision: revision
        )
        return TerminalImageResource(
            key: key,
            payload: .rgba(bytes: bytes, width: width, height: height, isPremultiplied: isPremultiplied),
            pixelWidth: width,
            pixelHeight: height
        )
    }

    /// Builds a deterministic `TerminalPresentationState` aligned to `(cols, rows, scale)`.
    static func makePresentation(
        cols: Int = 80,
        rows: Int = 24,
        scale: Double = 2.0,
        cellWidthPoints: Double = 8.0,
        cellHeightPoints: Double = 16.0,
        layoutRevision: UInt64 = 1,
        appearanceRevision: UInt64 = 1,
        interactionRevision: UInt64 = 1,
        transformRevision: UInt64 = 1,
        subrowOffset: Double = 0,
        isFocused: Bool = true,
        ime: TerminalIMEComposition? = nil,
        accessibility: TerminalAccessibilityPreferences = .default
    ) -> TerminalPresentationState {
        let metrics = TerminalCellMetrics(
            widthPoints: cellWidthPoints,
            heightPoints: cellHeightPoints,
            scale: scale,
            baselinePoints: 4.0
        )
        let drawableSize = TerminalPixelSize(
            width: Int((Double(cols) * cellWidthPoints * scale).rounded()),
            height: Int((Double(rows) * cellHeightPoints * scale).rounded())
        )
        let layoutSnapshot = TerminalLayoutSnapshot(
            revision: layoutRevision,
            drawableSize: drawableSize,
            scale: scale,
            cellMetrics: metrics,
            columns: cols,
            rows: rows,
            contentInsets: .zero,
            subrowOffset: subrowOffset
        )
        return TerminalPresentationState(
            layout: TerminalLayoutPresentation(
                layoutRevision: layoutRevision,
                layout: layoutSnapshot
            ),
            appearance: TerminalAppearancePresentation(appearanceRevision: appearanceRevision),
            interaction: TerminalInteractionPresentation(
                interactionRevision: interactionRevision,
                isFocused: isFocused,
                ime: ime
            ),
            transform: TerminalTransformPresentation(
                transformRevision: transformRevision,
                drawableSize: drawableSize,
                subrowOffset: subrowOffset
            ),
            accessibility: accessibility
        )
    }

    /// Builds a deterministic `TerminalRenderScene` paired with an exact `TerminalPresentedSnapshot`.
    static func makeScene(
        revision: UInt64 = 1,
        sessionID: UInt64 = 1,
        bindingGeneration: UInt64 = 1,
        frame: TerminalRenderFrame? = nil,
        presentation: TerminalPresentationState = makePresentation(),
        clearColor: TerminalLinearColor = .black
    ) -> TerminalRenderScene {
        let sourceFrame = frame ?? makeFrame(
            lines: ["Hello, AirTTY", "Line 2"],
            cols: presentation.layout.layout.columns,
            rows: presentation.layout.layout.rows
        )
        let layout = TerminalLayoutSnapshot(
            revision: presentation.layout.layout.revision,
            drawableSize: presentation.transform.drawableSize,
            scale: presentation.layout.layout.scale,
            cellMetrics: presentation.layout.layout.cellMetrics,
            columns: presentation.layout.layout.columns,
            rows: presentation.layout.layout.rows,
            contentInsets: presentation.transform.contentInsets,
            subrowOffset: presentation.transform.subrowOffset
        )

        let effectiveClipRect = layout.effectiveClipRect(transformClip: presentation.transform.clipRect)
        var placedRows: [TerminalPlacedRow] = []
        var presentedLines: [TerminalPresentedLine] = []

        for (index, line) in sourceFrame.lines.enumerated() {
            let absoluteRow = sourceFrame.firstLineAbsoluteIndex + index
            let viewportRow = absoluteRow - sourceFrame.scroll.topLine
            let historyRow = sourceFrame.updateHint.historyTrimmedLines + absoluteRow
            let lineTransform = TerminalPresentedLineTransform.make(
                viewportRow: viewportRow,
                renderMode: line.renderMode,
                layout: layout,
                clipRect: presentation.transform.clipRect
            )
            let rowOriginY = lineTransform.rowOriginYPixels

            let (text, mappings) = extractPresentedTextAndMappings(from: line)
            let lineRect = lineTransform.lineRectPoints(layout: layout)
            presentedLines.append(
                TerminalPresentedLine(
                    identity: line.identity,
                    absoluteRow: absoluteRow,
                    historyRow: historyRow,
                    viewportRow: viewportRow,
                    text: text,
                    isWrappedFromPrevious: line.isWrapped,
                    cellMappings: mappings,
                    hyperlinks: line.hyperlinks,
                    semanticMark: line.semanticMark,
                    lineRect: lineRect,
                    logicalLineID: line.logicalLineID,
                    logicalCellOffset: line.logicalCellOffset,
                    lineTransform: lineTransform
                )
            )

            let prepared = TerminalPreparedRow(
                identity: line.identity,
                layoutRevision: presentation.layout.layoutRevision,
                appearanceRevision: presentation.appearance.appearanceRevision,
                renderMode: line.renderMode,
                backgroundQuads: [
                    TerminalPreparedQuad(
                        x0: 0,
                        y0: 0,
                        x1: Float(layout.cellMetrics.widthPixels * Double(layout.columns)),
                        y1: Float(layout.cellMetrics.heightPixels),
                        color: clearColor
                    )
                ]
            )
            placedRows.append(
                TerminalPlacedRow(
                    content: prepared,
                    absoluteRow: absoluteRow,
                    viewportRow: viewportRow,
                    rowOriginYPixels: rowOriginY
                )
            )
        }

        let cursorRect = layout.cellRectPoints(
            viewportRow: sourceFrame.inputAnchor.viewportRow,
            column: sourceFrame.inputAnchor.col
        )
        let cursorGeometry: TerminalCursorGeometry? = sourceFrame.cursor.map { cursor in
            let rect = layout.cellRectPoints(viewportRow: cursor.row, column: cursor.col)
            let x0 = Float(rect.minX * layout.scale)
            let x1 = Float(rect.maxX * layout.scale)
            let y0 = layout.rowOriginYPixels(viewportRow: cursor.row)
            let y1 = y0 + Float(layout.cellMetrics.heightPixels)
            let blinks = presentation.interaction.isFocused
                && sourceFrame.modes.cursorBlink
                && !presentation.accessibility.prefersNonBlinkingCursor
            return TerminalCursorGeometry(
                col: cursor.col,
                viewportRow: cursor.row,
                style: sourceFrame.modes.cursorStyle,
                isFocused: presentation.interaction.isFocused,
                blinks: blinks,
                quads: [TerminalPreparedQuad(x0: x0, y0: y0, x1: x1, y1: y1, color: .white)],
                cursorRectPoints: rect
            )
        }

        let snapshot = TerminalPresentedSnapshot(
            sessionID: sessionID,
            bindingGeneration: bindingGeneration,
            bufferGeneration: sourceFrame.updateHint.bufferGeneration,
            historyTrimBaseline: sourceFrame.updateHint.historyTrimmedLines,
            viewportStartLine: sourceFrame.scroll.topLine,
            sceneRevision: revision,
            textContentRevision: sourceFrame.updateHint.contentRevision,
            layout: layout,
            visibleLines: presentedLines,
            selection: sourceFrame.selection,
            inputAnchor: sourceFrame.inputAnchor,
            insertionPointRect: cursorRect,
            preeditGeometry: nil,
            reflowGeneration: sourceFrame.updateHint.reflowGeneration,
            clipRect: effectiveClipRect
        )

        return TerminalRenderScene(
            revision: revision,
            sessionID: sessionID,
            bindingGeneration: bindingGeneration,
            contentRevision: sourceFrame.updateHint.contentRevision,
            layoutRevision: presentation.layout.layoutRevision,
            appearanceRevision: presentation.appearance.appearanceRevision,
            interactionRevision: presentation.interaction.interactionRevision,
            transformRevision: presentation.transform.transformRevision,
            layout: layout,
            clearColor: clearColor,
            clearsDefaultBackground: presentation.appearance.clearsDefaultBackground,
            rows: placedRows,
            imageResources: sourceFrame.images.resources,
            cursor: cursorGeometry,
            preeditOverlay: nil,
            presentedSnapshot: snapshot,
            updateHint: sourceFrame.updateHint,
            accentColor: MetalColorSpace.linearColor(from: presentation.appearance.accentColor, alpha: 1.0),
            prefersReducedMotion: presentation.accessibility.reduceMotion,
            clipRect: presentation.transform.clipRect
        )
    }

    private static func extractPresentedTextAndMappings(
        from line: TerminalFrameLine
    ) -> (String, [TerminalCellTextMapping]) {
        var text = ""
        var mappings: [TerminalCellTextMapping] = []
        var utf16Cursor = 0
        var graphemeIndex = 0
        var lastNonEmptyCol = -1
        for i in line.cells.indices {
            if line.cells[i].code != 0 || line.graphemes[i] != nil {
                lastNonEmptyCol = i
            }
        }
        guard lastNonEmptyCol >= 0 else { return ("", []) }
        var col = 0
        while col <= lastNonEmptyCol {
            let cell = line.cells[col]
            if cell.width == 0 {
                col += 1
                continue
            }
            let span = max(1, Int(cell.width))
            let cluster: String
            if let g = line.graphemes[col] {
                cluster = g
            } else if cell.code == 0 {
                cluster = " "
            } else {
                cluster = String(cell.getCharacter())
            }
            let len = cluster.utf16.count
            text.append(cluster)
            mappings.append(
                TerminalCellTextMapping(
                    column: col,
                    columnSpan: span,
                    utf16Range: utf16Cursor..<(utf16Cursor + len),
                    graphemeIndex: graphemeIndex,
                    isPlaceholder: false
                )
            )
            utf16Cursor += len
            graphemeIndex += 1
            col += span
        }
        return (text, mappings)
    }

    private static func estimatedColumnWidth(of character: Character) -> Int {
        guard let scalar = character.unicodeScalars.first else { return 1 }
        if character.unicodeScalars.count > 1 && scalar.properties.isEmoji {
            return 2
        }
        let v = scalar.value
        if (0x1100...0x115F).contains(v)
            || (0x2E80...0xA4CF).contains(v)
            || (0xAC00...0xD7A3).contains(v)
            || (0xF900...0xFAFF).contains(v)
            || (0xFE10...0xFE6F).contains(v)
            || (0xFF00...0xFF60).contains(v)
            || (0x1F300...0x1FAFF).contains(v) {
            return 2
        }
        return 1
    }
}

