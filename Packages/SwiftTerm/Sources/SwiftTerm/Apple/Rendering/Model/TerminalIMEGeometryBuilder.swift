import Foundation
#if canImport(CoreText) && canImport(CoreGraphics)
import CoreGraphics
import CoreText

/// Builds exact unified IME preedit geometry (`TerminalPreeditGeometry`) and drawable-space GPU
/// overlay primitives (`TerminalPreeditOverlay`) anchored strictly to `TerminalInputAnchor`.
///
/// Invariants (§5.2.1 / UX §3.4):
/// - Works identically when `frame.cursor == nil` (cursor hidden by `CSI ?25l`).
/// - Uses `UnicodeUtil.graphemeClusterColumnWidth` (never `String.count` or `NSString.length`)
///   so CJK, emoji, ZWJ sequences, regional flags, and combining marks align to the cell grid.
/// - Handles line-end wrapping cleanly when composition reaches the last columns.
/// - Preedit text enters presentation ONLY — never terminal cells, `visibleText()`, or copy results.
enum TerminalIMEGeometryBuilder {
    private struct VisualSegment {
        let cluster: String
        let graphemeIndex: Int
        let utf16Range: Range<Int>
        let displayColumns: Range<Int>
        let viewportRow: Int
        let column: Int
        let widthCols: Int
        let rectPoints: TerminalRect
    }

    static func build(
        ime: TerminalIMEComposition?,
        inputAnchor: TerminalInputAnchor,
        layout: TerminalLayoutSnapshot,
        anchorLineTransform: TerminalPresentedLineTransform?,
        clipRect: TerminalRect,
        fontDescription: TerminalFontDescription,
        colorResolver: TerminalColorResolver,
        accessibility: TerminalAccessibilityPreferences,
        fontCache: TerminalFontCache,
        textShaper: TerminalCoreTextShaper
    ) -> TerminalPreeditOverlay? {
        guard let ime, !ime.text.isEmpty, !clipRect.isEmpty else { return nil }
        let renderMode = anchorLineTransform?.renderMode ?? .single
        let horizontalScale = anchorLineTransform?.horizontalScale ?? ((renderMode == .single) ? 1.0 : 2.0)
        let safeCols = max(1, Int(ceil(Double(max(1, layout.columns)) / max(1.0, horizontalScale))))
        // Perform all IME wrapping, bottom-line clamping, and GPU primitive layout in unscaled grid space,
        // then map outward `TerminalPreeditGeometry` rects through `viewportTransform.gridToView`.
        let viewportClip = clipRect
        let gridViewportClip = layout.viewportTransform.viewToGrid(viewportClip)

        let anchorCol: Int
        let anchorViewportRow: Int
        if inputAnchor.isPendingWrap {
            anchorCol = 0
            anchorViewportRow = inputAnchor.viewportRow + 1
        } else {
            anchorCol = max(0, min(safeCols - 1, inputAnchor.col))
            anchorViewportRow = inputAnchor.viewportRow
        }

        // 1. Walk extended grapheme clusters using exact terminal display widths and wrap at line end.
        var visualSegments: [VisualSegment] = []
        var curCol = anchorCol
        var curRow = anchorViewportRow
        var relColOffset = 0
        var utf16Cursor = 0
        var graphemeIndex = 0

        func segmentRect(viewportRow: Int, column: Int, span: Int) -> TerminalRect {
            let rowTransform = TerminalPresentedLineTransform.make(
                viewportRow: viewportRow,
                renderMode: (viewportRow == anchorViewportRow) ? renderMode : .single,
                layout: layout,
                clipRect: viewportClip
            )
            return rowTransform.gridCellRectPoints(column: column, columnSpan: span, layout: layout)
        }

        for ch in ime.text {
            let cluster = String(ch)
            let utf16Len = cluster.utf16.count
            let rawWidth = UnicodeUtil.graphemeClusterColumnWidth(ch)
            let displayWidth = min(safeCols, max(1, rawWidth))

            if curCol + displayWidth > safeCols && curCol > 0 {
                curCol = 0
                curRow += 1
            }

            let rectPts = segmentRect(viewportRow: curRow, column: curCol, span: displayWidth)
            visualSegments.append(
                VisualSegment(
                    cluster: cluster,
                    graphemeIndex: graphemeIndex,
                    utf16Range: utf16Cursor..<(utf16Cursor + utf16Len),
                    displayColumns: relColOffset..<(relColOffset + displayWidth),
                    viewportRow: curRow,
                    column: curCol,
                    widthCols: displayWidth,
                    rectPoints: rectPts
                )
            )
            curCol += displayWidth
            relColOffset += displayWidth
            utf16Cursor += utf16Len
            graphemeIndex += 1
        }

        // S3: Bottom-line wrap & pending-wrap viewport clamp — shift IME preedit upward in grid space
        // so it NEVER lands outside `gridViewportClip` when composing at the visible bottom edge.
        let cellH = layout.cellMetrics.heightPoints
        let minClipY = gridViewportClip.minY
        let maxClipY = gridViewportClip.maxY
        var adjustedAnchorViewportRow = anchorViewportRow
        if let maxSegY = visualSegments.map(\.rectPoints.maxY).max(), maxSegY > maxClipY + 1e-4 {
            let overflowY = maxSegY - maxClipY
            let shiftRows = max(1, Int(ceil((overflowY - 1e-4) / max(1.0, cellH))))
            let rawShiftPts = Double(shiftRows) * cellH
            let minSegY = visualSegments.map(\.rectPoints.minY).min() ?? minClipY
            let maxAllowedShift = max(0.0, minSegY - minClipY)
            let appliedShiftPts = min(rawShiftPts, maxAllowedShift)
            if appliedShiftPts > 0 {
                let rowDelta = Int((appliedShiftPts / max(1.0, cellH)).rounded())
                adjustedAnchorViewportRow = max(0, anchorViewportRow - rowDelta)
                visualSegments = visualSegments.map { seg in
                    VisualSegment(
                        cluster: seg.cluster,
                        graphemeIndex: seg.graphemeIndex,
                        utf16Range: seg.utf16Range,
                        displayColumns: seg.displayColumns,
                        viewportRow: seg.viewportRow - rowDelta,
                        column: seg.column,
                        widthCols: seg.widthCols,
                        rectPoints: TerminalRect(
                            x: seg.rectPoints.x,
                            y: seg.rectPoints.y - appliedShiftPts,
                            width: seg.rectPoints.width,
                            height: seg.rectPoints.height
                        )
                    )
                }
            }
        }

        let geometrySegments = visualSegments.map { seg in
            TerminalPreeditSegmentGeometry(
                graphemeIndex: seg.graphemeIndex,
                utf16Range: seg.utf16Range,
                displayColumns: seg.displayColumns,
                rect: layout.viewportTransform.gridToView(seg.rectPoints)
            )
        }

        // 2. Compute union pill rect and insertion caret rect in grid space (for GPU), then map to view space.
        let rawGridPillRect = computeUnionRect(visualSegments.map(\.rectPoints))
            ?? segmentRect(viewportRow: adjustedAnchorViewportRow, column: anchorCol, span: 1)
        let rawViewPillRect = layout.viewportTransform.gridToView(rawGridPillRect)
        let clippedViewPill = rawViewPillRect.intersection(viewportClip)
        let pillRect = clippedViewPill.isEmpty ? rawViewPillRect : clippedViewPill

        let caretWidthPts = max(1.5, 2.0 / layout.scale)
        let (insertionColOffset, rawGridCaretRect) = resolveInsertionCaret(
            insertionUTF16Offset: ime.insertionUTF16Offset,
            segments: visualSegments,
            anchorCol: anchorCol,
            anchorViewportRow: adjustedAnchorViewportRow,
            caretWidthPts: caretWidthPts,
            layout: layout
        )
        let clampedGridCaretX = min(
            max(rawGridCaretRect.x, gridViewportClip.minX),
            max(gridViewportClip.minX, gridViewportClip.maxX - caretWidthPts)
        )
        let clampedGridCaretY = min(
            max(rawGridCaretRect.y, gridViewportClip.minY),
            max(gridViewportClip.minY, gridViewportClip.maxY - rawGridCaretRect.height)
        )
        let gridInsertionCaretRect = TerminalRect(
            x: clampedGridCaretX,
            y: clampedGridCaretY,
            width: min(rawGridCaretRect.width, max(0, gridViewportClip.maxX - clampedGridCaretX)),
            height: min(rawGridCaretRect.height, max(0, gridViewportClip.maxY - clampedGridCaretY))
        )
        let rawViewCaretRect = layout.viewportTransform.gridToView(gridInsertionCaretRect)
        let clippedViewCaret = rawViewCaretRect.intersection(viewportClip)
        let insertionCaretRect = clippedViewCaret.isEmpty ? rawViewCaretRect : clippedViewCaret

        let geometry = TerminalPreeditGeometry(
            text: ime.text,
            anchorCol: anchorCol,
            anchorViewportRow: adjustedAnchorViewportRow,
            pillRect: pillRect,
            insertionUTF16Offset: ime.insertionUTF16Offset,
            insertionColumnOffset: insertionColOffset,
            insertionCaretRect: insertionCaretRect,
            segments: geometrySegments
        )

        // 3. Emit unscaled grid-space GPU quads & shaped preedit glyphs (GPU scissor enforces viewport clip).
        let (quads, glyphs) = buildOverlayPrimitives(
            ime: ime,
            segments: visualSegments,
            insertionCaretRect: gridInsertionCaretRect,
            layout: layout,
            fontDescription: fontDescription,
            colorResolver: colorResolver,
            accessibility: accessibility,
            fontCache: fontCache,
            textShaper: textShaper
        )

        return TerminalPreeditOverlay(quads: quads, glyphs: glyphs, geometry: geometry)
    }

    // MARK: - Caret & Rect Helpers

    private static func computeUnionRect(_ rects: [TerminalRect]) -> TerminalRect? {
        guard let first = rects.first else { return nil }
        var minX = first.minX
        var minY = first.minY
        var maxX = first.maxX
        var maxY = first.maxY
        for r in rects.dropFirst() {
            minX = min(minX, r.minX)
            minY = min(minY, r.minY)
            maxX = max(maxX, r.maxX)
            maxY = max(maxY, r.maxY)
        }
        return TerminalRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    private static func resolveInsertionCaret(
        insertionUTF16Offset: Int,
        segments: [VisualSegment],
        anchorCol: Int,
        anchorViewportRow: Int,
        caretWidthPts: Double,
        layout: TerminalLayoutSnapshot
    ) -> (Int, TerminalRect) {
        guard !segments.isEmpty else {
            let cell = layout.cellRectPoints(viewportRow: anchorViewportRow, column: anchorCol)
            return (0, TerminalRect(x: cell.minX, y: cell.minY, width: caretWidthPts, height: cell.height))
        }
        if insertionUTF16Offset <= 0 {
            let first = segments[0]
            return (0, TerminalRect(x: first.rectPoints.minX, y: first.rectPoints.minY, width: caretWidthPts, height: first.rectPoints.height))
        }
        for seg in segments {
            if insertionUTF16Offset < seg.utf16Range.upperBound {
                return (
                    seg.displayColumns.lowerBound,
                    TerminalRect(x: seg.rectPoints.minX, y: seg.rectPoints.minY, width: caretWidthPts, height: seg.rectPoints.height)
                )
            }
        }
        let last = segments[segments.count - 1]
        return (
            last.displayColumns.upperBound,
            TerminalRect(x: last.rectPoints.maxX, y: last.rectPoints.minY, width: caretWidthPts, height: last.rectPoints.height)
        )
    }

    // MARK: - Drawable-Space Quads & Glyphs

    private static func buildOverlayPrimitives(
        ime: TerminalIMEComposition,
        segments: [VisualSegment],
        insertionCaretRect: TerminalRect,
        layout: TerminalLayoutSnapshot,
        fontDescription: TerminalFontDescription,
        colorResolver: TerminalColorResolver,
        accessibility: TerminalAccessibilityPreferences,
        fontCache: TerminalFontCache,
        textShaper: TerminalCoreTextShaper
    ) -> ([TerminalPreparedQuad], [TerminalPreparedGlyph]) {
        let scale = layout.scale
        let drawableH = Double(layout.drawableSize.height)
        let allowSubpixel = !accessibility.reduceMotion && abs(layout.subrowOffset) > 0.01

        func toDrawableQuad(_ rect: TerminalRect, color: TerminalLinearColor) -> TerminalPreparedQuad {
            let x0 = Float((rect.minX * scale).rounded())
            let x1 = Float((rect.maxX * scale).rounded())
            let y0 = Float((drawableH - rect.maxY * scale).rounded())
            let y1 = Float((drawableH - rect.minY * scale).rounded())
            return TerminalPreparedQuad(x0: x0, y0: y0, x1: x1, y1: y1, color: color, clip: nil)
        }

        var quads: [TerminalPreparedQuad] = []
        var glyphs: [TerminalPreparedGlyph] = []

        // Group segments by visual row to draw per-line pill backgrounds.
        var rowBounds: [(row: Int, minX: Double, maxX: Double, minY: Double, maxY: Double)] = []
        for seg in segments {
            let r = seg.rectPoints
            if let lastIdx = rowBounds.indices.last, rowBounds[lastIdx].row == seg.viewportRow {
                rowBounds[lastIdx].minX = min(rowBounds[lastIdx].minX, r.minX)
                rowBounds[lastIdx].maxX = max(rowBounds[lastIdx].maxX, r.maxX)
            } else {
                rowBounds.append((seg.viewportRow, r.minX, r.maxX, r.minY, r.maxY))
            }
        }

        let pillAlpha: Float = accessibility.reduceTransparency ? 1.0 : 0.96
        let baseBg = colorResolver.effectiveDefaultBackground
        let pillBg = TerminalLinearColor(r: baseBg.r, g: baseBg.g, b: baseBg.b, a: pillAlpha)
        let thinUnderlinePts = max(1.0, layout.cellMetrics.underlineThicknessPoints)
        let thickUnderlinePts = max(2.0, thinUnderlinePts * 2.0)

        for rb in rowBounds {
            let bgRect = TerminalRect(x: rb.minX, y: rb.minY, width: rb.maxX - rb.minX, height: rb.maxY - rb.minY)
            quads.append(toDrawableQuad(bgRect, color: pillBg))
        }

        // Clause styling spans (or default full preedit underline).
        let effectiveSpans: [TerminalPreeditStyleSpan]
        if ime.styleSpans.isEmpty {
            effectiveSpans = [
                TerminalPreeditStyleSpan(
                    utf16Location: 0,
                    utf16Length: ime.text.utf16.count,
                    isUnderlined: true,
                    isThickUnderline: !ime.selectedUTF16Range.isEmpty,
                    isSelectedClause: false
                )
            ]
        } else {
            effectiveSpans = ime.styleSpans
        }

        for seg in segments {
            let matchingSpan = effectiveSpans.first { span in
                let r = span.utf16Location..<(span.utf16Location + span.utf16Length)
                return r.overlaps(seg.utf16Range)
            }
            let isSelected = matchingSpan?.isSelectedClause == true
                || (!ime.selectedUTF16Range.isEmpty && ime.selectedUTF16Range.overlaps(seg.utf16Range))
            if isSelected {
                quads.append(toDrawableQuad(seg.rectPoints, color: colorResolver.imeSelectedClauseColor))
            }
            if matchingSpan?.isUnderlined ?? true {
                let uHeight = (matchingSpan?.isThickUnderline == true || isSelected) ? thickUnderlinePts : thinUnderlinePts
                let uRect = TerminalRect(
                    x: seg.rectPoints.minX,
                    y: max(seg.rectPoints.minY, seg.rectPoints.maxY - uHeight),
                    width: seg.rectPoints.width,
                    height: uHeight
                )
                quads.append(toDrawableQuad(uRect, color: colorResolver.accentColor))
            }
        }

        // Shape ONLY the preedit segment glyphs (never terminal content!).
        let font = fontCache.font(for: fontDescription, isBold: false, isItalic: false)
        let baselinePts = layout.cellMetrics.baselinePoints
        let scaleMilli = TerminalLogicalGlyphKey.quantizedScaleMilli(for: scale)
        let glyphScale = TerminalLogicalGlyphKey.scale(fromScaleMilli: scaleMilli)
        let fgColor = colorResolver.effectiveDefaultForeground
        let bgLum = pillBg.relativeLuminance

        for seg in segments {
            guard seg.cluster != " ",
                  let shaped = textShaper.shape(text: seg.cluster, font: font, ligaturesEnabled: false, fontCache: fontCache) else {
                continue
            }
            let segOriginXPx = seg.rectPoints.minX * scale
            let segBottomYPx = drawableH - seg.rectPoints.maxY * scale
            let segTopYPx = drawableH - seg.rectPoints.minY * scale
            let segClip = TerminalGPUClipRect(
                minX: Float(segOriginXPx),
                minY: Float(segBottomYPx),
                maxX: Float(seg.rectPoints.maxX * scale),
                maxY: Float(segTopYPx)
            )
            let totalGlyphCount = shaped.runs.reduce(0) { $0 + $1.glyphs.count }

            for run in shaped.runs {
                let isColorHint = run.font.isColorHint
                let baseFirstX = run.positionsX.first ?? 0.0
                for i in 0..<run.glyphs.count {
                    let originX = segOriginXPx + (i == 0 ? 0.0 : (run.positionsX[i] - baseFirstX) * glyphScale)
                    let originY = segBottomYPx + (baselinePts + run.positionsY[i]) * glyphScale
                    let fitBox: TerminalGPUClipRect? = (totalGlyphCount == 1 && (seg.widthCols > 1 || isColorHint))
                        ? segClip
                        : nil
                    glyphs.append(
                        TerminalPreparedGlyph(
                            key: .fontGlyph(
                                font: run.font,
                                scaleMilli: scaleMilli,
                                glyphID: run.glyphs[i]
                            ),
                            originX: Float(originX),
                            originY: Float(originY),
                            explicitWidth: 0,
                            explicitHeight: 0,
                            color: isColorHint ? .white : fgColor,
                            backgroundLuminance: bgLum,
                            bypassStemWeight: false,
                            fitBox: fitBox,
                            allowSubpixel: allowSubpixel,
                            renderMode: .single,
                            clip: segClip
                        )
                    )
                }
            }
        }

        // Insertion caret bar drawn on top of preedit pill using system accentColor (S9).
        quads.append(toDrawableQuad(insertionCaretRect, color: colorResolver.accentColor))
        return (quads, glyphs)
    }
}
#endif
