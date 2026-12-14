import Foundation

/// Builds immutable `TerminalPresentedSnapshot` values atomically from the exact same
/// `TerminalRenderFrame`, `TerminalLayoutSnapshot`, and `TerminalPreeditGeometry` rendered
/// into `TerminalRenderScene` (§5.2.1 / UX §7.1).
///
/// Guarantees:
/// - Zero live `Terminal` access, zero GPU wait, zero duplicate cell -> text conversion.
/// - Includes all visible + overscan lines with exact cell <-> grapheme <-> UTF-16 mappings.
/// - Preedit text NEVER enters `visibleLines` or copy results; it lives solely in `preeditGeometry`
///   and updates `insertionPointRect`.
enum TerminalPresentedSnapshotBuilder {
    static func build(
        frame: TerminalRenderFrame,
        layout: TerminalLayoutSnapshot,
        lineTransforms: [TerminalPresentedLineTransform],
        clipRect: TerminalRect,
        sessionID: UInt64,
        bindingGeneration: UInt64,
        sceneRevision: UInt64,
        textContentRevision: UInt64,
        preeditGeometry: TerminalPreeditGeometry?
    ) -> TerminalPresentedSnapshot {
        let cols = max(1, frame.cols > 0 ? frame.cols : layout.columns)
        let trimBaseline = frame.updateHint.historyTrimmedLines
        let viewportStart = frame.scroll.topLine
        let effectiveClip = clipRect.isEmpty ? layout.viewportBoundsPoints : clipRect

        var presentedLines: [TerminalPresentedLine] = []
        presentedLines.reserveCapacity(frame.lines.count)

        for (index, line) in frame.lines.enumerated() {
            let absoluteRow = frame.firstLineAbsoluteIndex + index
            let viewportRow = absoluteRow - viewportStart
            let historyRow = trimBaseline + absoluteRow
            let transform = (index < lineTransforms.count)
                ? lineTransforms[index]
                : TerminalPresentedLineTransform.make(
                    viewportRow: viewportRow,
                    renderMode: line.renderMode,
                    layout: layout,
                    clipRect: effectiveClip
                )

            let (text, mappings) = extractTextAndMappings(from: line, cols: cols)
            let lineRect = transform.lineRectPoints(layout: layout)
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
                    lineTransform: transform
                )
            )
        }

        let insertionPointRect: TerminalRect?
        if let preedit = preeditGeometry {
            insertionPointRect = preedit.insertionCaretRect
        } else {
            let anchorCol: Int
            let anchorRow: Int
            if frame.inputAnchor.isPendingWrap {
                anchorCol = 0
                anchorRow = min(max(0, layout.rows - 1), frame.inputAnchor.viewportRow + 1)
            } else {
                anchorCol = max(0, min(cols - 1, frame.inputAnchor.col))
                anchorRow = frame.inputAnchor.viewportRow
            }
            if let anchorLine = presentedLines.first(where: { $0.viewportRow == anchorRow }) {
                let raw = anchorLine.cellRectPoints(column: anchorCol, columnSpan: 1, layout: layout, clipped: false)
                let clipped = raw.intersection(effectiveClip)
                insertionPointRect = clipped.isEmpty ? raw : clipped
            } else {
                let fallbackTransform = TerminalPresentedLineTransform.make(
                    viewportRow: anchorRow,
                    renderMode: .single,
                    layout: layout,
                    clipRect: effectiveClip
                )
                insertionPointRect = fallbackTransform.cellRectPoints(column: anchorCol, columnSpan: 1, layout: layout, clipped: false)
            }
        }

        return TerminalPresentedSnapshot(
            sessionID: sessionID,
            bindingGeneration: bindingGeneration,
            bufferGeneration: frame.updateHint.bufferGeneration,
            historyTrimBaseline: trimBaseline,
            viewportStartLine: viewportStart,
            sceneRevision: sceneRevision,
            textContentRevision: textContentRevision,
            layout: layout,
            visibleLines: presentedLines,
            selection: frame.selection,
            inputAnchor: frame.inputAnchor,
            insertionPointRect: insertionPointRect,
            preeditGeometry: preeditGeometry,
            reflowGeneration: frame.updateHint.reflowGeneration,
            clipRect: effectiveClip
        )
    }

    static func extractTextAndMappings(
        from line: TerminalFrameLine,
        cols: Int
    ) -> (String, [TerminalCellTextMapping]) {
        let limit = min(cols, line.cells.count)
        guard limit > 0 else { return ("", []) }

        var lastNonEmptyCol = -1
        for col in 0..<limit {
            let cell = line.cells[col]
            if cell.code != 0 || line.graphemes[col] != nil {
                lastNonEmptyCol = col
            }
        }
        guard lastNonEmptyCol >= 0 else { return ("", []) }

        var text = ""
        text.reserveCapacity(lastNonEmptyCol + 1)
        var mappings: [TerminalCellTextMapping] = []
        mappings.reserveCapacity(lastNonEmptyCol + 1)

        var utf16Cursor = 0
        var graphemeIndex = 0
        var col = 0

        while col <= lastNonEmptyCol {
            let cell = line.cells[col]
            if cell.width == 0 {
                col += 1
                continue
            }
            let rawSpan = max(1, Int(cell.width))
            let span = min(rawSpan, limit - col)

            let cluster: String
            let isKittyPlaceholder: Bool
            if let g = line.graphemes[col] {
                isKittyPlaceholder = (g.unicodeScalars.first?.value == KittyPlaceholder.baseScalar)
                cluster = g
            } else if cell.code == 0 {
                isKittyPlaceholder = false
                cluster = " "
            } else {
                let ch = cell.getCharacter()
                isKittyPlaceholder = (ch.unicodeScalars.first?.value == KittyPlaceholder.baseScalar)
                cluster = String(ch)
            }

            if isKittyPlaceholder {
                // Exclude Kitty private-use placeholder scalars from copy / VoiceOver text while
                // preserving exact column span for hit-testing.
                mappings.append(
                    TerminalCellTextMapping(
                        column: col,
                        columnSpan: span,
                        utf16Range: utf16Cursor..<utf16Cursor,
                        graphemeIndex: graphemeIndex,
                        isPlaceholder: true
                    )
                )
            } else {
                let utf16Len = cluster.utf16.count
                text.append(cluster)
                mappings.append(
                    TerminalCellTextMapping(
                        column: col,
                        columnSpan: span,
                        utf16Range: utf16Cursor..<(utf16Cursor + utf16Len),
                        graphemeIndex: graphemeIndex,
                        isPlaceholder: false
                    )
                )
                utf16Cursor += utf16Len
                graphemeIndex += 1
            }

            col += span
        }

        return (text, mappings)
    }
}
