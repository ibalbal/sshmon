import Foundation
#if canImport(CoreText) && canImport(CoreGraphics)
import CoreGraphics
import CoreText

/// Builds drawable-space cursor overlay geometry (`TerminalCursorGeometry`) decoupled from blink phase.
///
/// The Metal encoder applies blink visibility without re-shaping rows or re-running `TerminalRowModel`.
enum TerminalOverlayBuilder {
    static func isBlinkStyle(_ style: CursorStyle) -> Bool {
        switch style {
        case .blinkBlock, .blinkUnderline, .blinkBar:
            return true
        case .steadyBlock, .steadyUnderline, .steadyBar:
            return false
        }
    }

    static func buildCursor(
        frame: TerminalRenderFrame,
        layout: TerminalLayoutSnapshot,
        lineTransform: TerminalPresentedLineTransform?,
        clipRect: TerminalRect,
        fontDescription: TerminalFontDescription,
        colorResolver: TerminalColorResolver,
        interaction: TerminalInteractionPresentation,
        accessibility: TerminalAccessibilityPreferences,
        customProceduralGlyphsEnabled: Bool,
        antiAliasCustomBlockGlyphs: Bool,
        fontCache: TerminalFontCache,
        textShaper: TerminalCoreTextShaper
    ) -> TerminalCursorGeometry? {
        guard let cursor = frame.cursor, frame.cols > 0 else { return nil }
        let clampedCol = max(0, min(frame.cols - 1, cursor.col))
        let cursorAbsRow = frame.scroll.topLine + cursor.row
        let lineIndex = cursorAbsRow - frame.firstLineAbsoluteIndex
        let cursorLine: TerminalFrameLine? = (lineIndex >= 0 && lineIndex < frame.lines.count)
            ? frame.lines[lineIndex]
            : nil

        let renderMode = cursorLine?.renderMode ?? .single
        let resolvedTransform = lineTransform ?? TerminalPresentedLineTransform.make(
            viewportRow: cursor.row,
            renderMode: renderMode,
            layout: layout,
            clipRect: clipRect
        )

        // Wide character span under cursor (snap to leading cell if cursor sits on a continuation half).
        var anchorCol = clampedCol
        var colSpan = 1
        if let line = cursorLine, anchorCol < line.cells.count {
            let cell = line.cells[anchorCol]
            if cell.width == 0 && anchorCol > 0 && line.cells[anchorCol - 1].width == 2 {
                anchorCol -= 1
                colSpan = min(2, frame.cols - anchorCol)
            } else if cell.width == 2 {
                colSpan = min(2, frame.cols - anchorCol)
            }
        }

        let scale = layout.scale
        // S3: derive view-space point rect and unscaled grid-space pixel rect from unified `lineTransform`.
        let rectPts = resolvedTransform.cellRectPoints(
            column: anchorCol,
            columnSpan: colSpan,
            layout: layout,
            clipped: false
        )
        let px = resolvedTransform.gridCellDrawablePixelRect(
            column: anchorCol,
            columnSpan: colSpan,
            layout: layout
        )
        let x0 = px.x0
        let x1 = px.x1
        let y0 = px.y0
        let y1 = px.y1
        // Dynamic viewport clipping is enforced by GPU hardware scissor.
        let drawableClip: TerminalGPUClipRect? = nil

        let style = frame.modes.cursorStyle
        let isFocused = interaction.isFocused
        // S9: `reduceMotion` disables blinking cursor animation alongside `prefersNonBlinkingCursor`.
        let blinks = isFocused
            && isBlinkStyle(style)
            && !accessibility.prefersNonBlinkingCursor
            && !accessibility.reduceMotion
        let cursorColor = colorResolver.cursorColor

        var quads: [TerminalPreparedQuad] = []
        var blockGlyphs: [TerminalPreparedGlyph] = []

        if !isFocused {
            // Unfocused cursor is ALWAYS a steady hollow outline.
            let stroke = Float(max(1.0, (2.0 * scale).rounded()))
            quads.append(TerminalPreparedQuad(x0: x0, y0: y0, x1: x1, y1: min(y1, y0 + stroke), color: cursorColor, clip: drawableClip))
            quads.append(TerminalPreparedQuad(x0: x0, y0: max(y0, y1 - stroke), x1: x1, y1: y1, color: cursorColor, clip: drawableClip))
            quads.append(TerminalPreparedQuad(x0: x0, y0: y0 + stroke, x1: min(x1, x0 + stroke), y1: max(y0 + stroke, y1 - stroke), color: cursorColor, clip: drawableClip))
            quads.append(TerminalPreparedQuad(x0: max(x0, x1 - stroke), y0: y0 + stroke, x1: x1, y1: max(y0 + stroke, y1 - stroke), color: cursorColor, clip: drawableClip))
            return TerminalCursorGeometry(
                col: anchorCol,
                viewportRow: cursor.row,
                style: style,
                isFocused: false,
                blinks: false,
                quads: quads,
                blockGlyphs: [],
                cursorRectPoints: rectPts
            )
        }

        switch style {
        case .blinkBar, .steadyBar:
            let barW = Float(max(1.0, ((accessibility.increasedContrast ? 2.5 : 2.0) * scale).rounded()))
            quads.append(TerminalPreparedQuad(x0: x0, y0: y0, x1: min(x1, x0 + barW), y1: y1, color: cursorColor, clip: drawableClip))
        case .blinkUnderline, .steadyUnderline:
            let underH = Float(max(1.0, ((accessibility.increasedContrast ? 2.5 : 2.0) * scale).rounded()))
            quads.append(TerminalPreparedQuad(x0: x0, y0: y0, x1: x1, y1: min(y1, y0 + underH), color: cursorColor, clip: drawableClip))
        case .blinkBlock, .steadyBlock:
            quads.append(TerminalPreparedQuad(x0: x0, y0: y0, x1: x1, y1: y1, color: cursorColor, clip: drawableClip))
            if let line = cursorLine, anchorCol < line.cells.count {
                appendBlockCursorGlyphs(
                    line: line,
                    col: anchorCol,
                    colSpan: colSpan,
                    x0: x0, y0: y0, x1: x1, y1: y1,
                    layout: layout,
                    drawableClip: drawableClip,
                    reduceMotion: accessibility.reduceMotion,
                    fontDescription: fontDescription,
                    colorResolver: colorResolver,
                    customProceduralGlyphsEnabled: customProceduralGlyphsEnabled,
                    antiAliasCustomBlockGlyphs: antiAliasCustomBlockGlyphs,
                    fontCache: fontCache,
                    textShaper: textShaper,
                    output: &blockGlyphs
                )
            }
        }

        return TerminalCursorGeometry(
            col: anchorCol,
            viewportRow: cursor.row,
            style: style,
            isFocused: true,
            blinks: blinks,
            quads: quads,
            blockGlyphs: blockGlyphs,
            cursorRectPoints: rectPts
        )
    }

    private static func appendBlockCursorGlyphs(
        line: TerminalFrameLine,
        col: Int,
        colSpan: Int,
        x0: Float, y0: Float, x1: Float, y1: Float,
        layout: TerminalLayoutSnapshot,
        drawableClip: TerminalGPUClipRect?,
        reduceMotion: Bool,
        fontDescription: TerminalFontDescription,
        colorResolver: TerminalColorResolver,
        customProceduralGlyphsEnabled: Bool,
        antiAliasCustomBlockGlyphs: Bool,
        fontCache: TerminalFontCache,
        textShaper: TerminalCoreTextShaper,
        output: inout [TerminalPreparedGlyph]
    ) {
        let cell = line.cells[col]
        guard !cell.attribute.style.contains(.invisible) else { return }
        let cluster: String
        if let g = line.graphemes[col] {
            cluster = g
        } else if cell.code == 0 {
            return
        } else {
            cluster = String(cell.getCharacter())
        }
        guard !cluster.isEmpty, cluster != " " else { return }
        if cluster.unicodeScalars.first?.value == KittyPlaceholder.baseScalar {
            return
        }

        let scale = layout.scale
        let allowSubpixel = !reduceMotion && abs(layout.subrowOffset) > 0.01
        let baseClip = TerminalGPUClipRect(minX: x0, minY: y0, maxX: x1, maxY: y1)
        let clip: TerminalGPUClipRect
        if let dc = drawableClip {
            let minX = max(baseClip.minX, dc.minX)
            let minY = max(baseClip.minY, dc.minY)
            clip = TerminalGPUClipRect(minX: minX, minY: minY, maxX: max(minX, min(baseClip.maxX, dc.maxX)), maxY: max(minY, min(baseClip.maxY, dc.maxY)))
        } else {
            clip = baseClip
        }
        let bgLum = colorResolver.cursorColor.relativeLuminance
        let textColor = colorResolver.cursorTextColor

        if customProceduralGlyphsEnabled,
           cluster.unicodeScalars.count == 1,
           let scalar = cluster.unicodeScalars.first,
           ProceduralGlyphRenderer.supportsAnyProcedural(codePoint: scalar.value) {
            let itemW = max(1, Int((x1 - x0).rounded()))
            let itemH = layout.cellMetrics.cellHeightPx
            let minThick = max(1, Int(scale.rounded()))
            let procThick = max(minThick, Int((scale * layout.cellMetrics.underlineThicknessPoints * 1.35).rounded()))
            let cp = scalar.value
            let thickness = BlockElementRenderer.supports(codePoint: cp) ? 0 : procThick
            let antiAlias = BoxDrawingRenderer.supports(codePoint: cp) ? false
                : (BlockElementRenderer.supports(codePoint: cp) ? antiAliasCustomBlockGlyphs : true)
            output.append(
                TerminalPreparedGlyph(
                    key: .procedural(
                        codePoint: cp,
                        cellWidthPx: itemW,
                        cellHeightPx: itemH,
                        baseThicknessPx: thickness,
                        scaleMilli: TerminalLogicalGlyphKey.quantizedScaleMilli(for: scale),
                        antiAlias: antiAlias
                    ),
                    originX: x0,
                    originY: y0,
                    explicitWidth: Float(itemW),
                    explicitHeight: Float(itemH),
                    color: textColor,
                    backgroundLuminance: bgLum,
                    bypassStemWeight: true,
                    fitBox: nil,
                    allowSubpixel: allowSubpixel,
                    renderMode: .single,
                    clip: clip
                )
            )
            return
        }

        let isBold = cell.attribute.style.contains(.bold)
        let isItalic = cell.attribute.style.contains(.italic)
        let font = fontCache.font(for: fontDescription, isBold: isBold, isItalic: isItalic)
        guard let shaped = textShaper.shape(text: cluster, font: font, ligaturesEnabled: false, fontCache: fontCache) else {
            return
        }

        let scaleMilli = TerminalLogicalGlyphKey.quantizedScaleMilli(for: scale)
        let glyphScale = TerminalLogicalGlyphKey.scale(fromScaleMilli: scaleMilli)
        let baselinePx = Float(layout.cellMetrics.baselinePoints * glyphScale)
        let totalGlyphs = shaped.runs.reduce(0) { $0 + $1.glyphs.count }

        for run in shaped.runs {
            let isColorHint = run.font.isColorHint
            let baseFirstX = run.positionsX.first ?? 0.0
            for i in 0..<run.glyphs.count {
                let originX = x0 + (i == 0 ? 0 : Float((run.positionsX[i] - baseFirstX) * glyphScale))
                let originY = y0 + baselinePx + Float(run.positionsY[i] * glyphScale)
                let fitBox: TerminalGPUClipRect? = (totalGlyphs == 1 && (colSpan > 1 || isColorHint)) ? clip : nil
                output.append(
                    TerminalPreparedGlyph(
                        key: .fontGlyph(
                            font: run.font,
                            scaleMilli: scaleMilli,
                            glyphID: run.glyphs[i]
                        ),
                        originX: originX,
                        originY: originY,
                        explicitWidth: 0,
                        explicitHeight: 0,
                        color: isColorHint ? .white : textColor,
                        backgroundLuminance: bgLum,
                        bypassStemWeight: false,
                        fitBox: fitBox,
                        allowSubpixel: allowSubpixel,
                        renderMode: .single,
                        clip: clip
                    )
                )
            }
        }
    }
}
#endif
