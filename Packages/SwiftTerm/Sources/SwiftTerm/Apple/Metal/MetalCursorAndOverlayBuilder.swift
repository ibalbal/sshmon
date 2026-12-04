#if os(macOS)
import Foundation
import CoreText
import AppKit

/// Builds screen-space cursor quads/glyphs and native IME marked-text preedit overlays for Metal.
final class MetalCursorAndOverlayBuilder {
    private let atlasStore: MetalGlyphAtlasStore

    init(atlasStore: MetalGlyphAtlasStore) {
        self.atlasStore = atlasStore
    }

    func buildCursor(
        terminalView: TerminalView,
        scale: CGFloat,
        cellWidth: CGFloat,
        cellHeight: CGFloat,
        lineDescent: CGFloat,
        lineLeading: CGFloat,
        yDisp: Int,
        subRowOffset: CGFloat,
        firstRow: Int,
        lastRow: Int,
        cursorBlinkOn: Bool
    ) -> OverlayDrawData {
        let buffer = terminalView.terminal.displayBuffer
        guard !terminalView.terminal.displayCursorHidden else {
            return .empty
        }
        let cursorRow = buffer.yBase + buffer.y
        guard cursorRow >= firstRow, cursorRow <= lastRow,
              cursorRow >= 0, cursorRow < buffer.lines.count,
              buffer.cols > 0 else {
            return .empty
        }

        // Clamp pending-wrap (`buffer.x == buffer.cols`) to the rightmost column so the cursor
        // never disappears at the right margin (matching CoreGraphics `updateCursorPosition`).
        let clampedCol = max(0, min(buffer.x, buffer.cols - 1))
        let hasFocus = terminalView.caretViewTracksFocus ? terminalView.hasFocus : true
        let cursorStyle = terminalView.terminal.options.cursorStyle

        // Only blink while focused; unfocused cursor stays a steady hollow outline.
        if hasFocus && Self.isBlinkStyle(cursorStyle) && !cursorBlinkOn {
            return .empty
        }

        let lineOffset = cellHeight * CGFloat(cursorRow - yDisp + 1) - subRowOffset
        let lineOriginY = terminalView.bounds.height - lineOffset
        let cellWidthPx = cellWidth * scale
        let cellHeightPx = cellHeight * scale
        let doublePosition: CGFloat = buffer.lines[cursorRow].renderMode == .single ? 1.0 : 2.0

        let x0 = CGFloat(clampedCol) * cellWidthPx * doublePosition
        let y0 = lineOriginY * scale
        let x1 = x0 + cellWidthPx
        let y1 = y0 + cellHeightPx

        let cursorColor = MetalGeometry.colorToSIMD(terminalView.caretColor)
        var colorVertices: [ColorVertex] = []
        var glyphVerticesGray: [GlyphVertex] = []
        var glyphVerticesColor: [GlyphVertex] = []

        if !hasFocus {
            let stroke = max(1, 2 * scale)
            colorVertices.append(contentsOf: MetalGeometry.quadVertices(x0: x0, y0: y0, x1: x1, y1: y0 + stroke, color: cursorColor))
            colorVertices.append(contentsOf: MetalGeometry.quadVertices(x0: x0, y0: y1 - stroke, x1: x1, y1: y1, color: cursorColor))
            colorVertices.append(contentsOf: MetalGeometry.quadVertices(x0: x0, y0: y0 + stroke, x1: x0 + stroke, y1: y1 - stroke, color: cursorColor))
            colorVertices.append(contentsOf: MetalGeometry.quadVertices(x0: x1 - stroke, y0: y0 + stroke, x1: x1, y1: y1 - stroke, color: cursorColor))
            return OverlayDrawData(colorVertices: colorVertices, glyphVerticesGray: [], glyphVerticesColor: [])
        }

        switch cursorStyle {
        case .blinkBar, .steadyBar:
            let barWidth = max(1, 2 * scale)
            colorVertices.append(contentsOf: MetalGeometry.quadVertices(x0: x0, y0: y0, x1: x0 + barWidth, y1: y1, color: cursorColor))
            return OverlayDrawData(colorVertices: colorVertices, glyphVerticesGray: [], glyphVerticesColor: [])
        case .blinkUnderline, .steadyUnderline:
            let underlineHeight = max(1, 2 * scale)
            colorVertices.append(contentsOf: MetalGeometry.quadVertices(x0: x0, y0: y0, x1: x1, y1: y0 + underlineHeight, color: cursorColor))
            return OverlayDrawData(colorVertices: colorVertices, glyphVerticesGray: [], glyphVerticesColor: [])
        case .blinkBlock, .steadyBlock:
            colorVertices.append(contentsOf: MetalGeometry.quadVertices(x0: x0, y0: y0, x1: x1, y1: y1, color: cursorColor))
        }

        let line = buffer.lines[cursorRow]
        let charData = clampedCol < line.count ? line[clampedCol] : CharData.Null
        let character: Character = charData.code == 0 ? " " : terminalView.terminal.getCharacter(for: charData)
        guard character != " " else {
            return OverlayDrawData(colorVertices: colorVertices, glyphVerticesGray: [], glyphVerticesColor: [])
        }

        let caretTextColor = terminalView.caretTextColor ?? terminalView.nativeForegroundColor
        let attributes = terminalView.getAttributedValue(
            charData.attribute,
            usingFg: terminalView.caretColor,
            andBg: caretTextColor
        ) ?? [.font: terminalView.fontSet.normal]
        let attributedString = NSAttributedString(string: String(character), attributes: attributes)
        let ctLine = CTLineCreateWithAttributedString(attributedString)
        let yOffset = ceil(lineDescent + lineLeading)
        let baseX = cellWidth * doublePosition * CGFloat(clampedCol)
        let clip = ClipRect(minX: Float(x0), minY: Float(y0), maxX: Float(x1), maxY: Float(y1))

        appendCTLineGlyphs(
            ctLine: ctLine,
            fallbackFont: terminalView.fontSet.normal,
            baseX: baseX,
            baselineY: lineOriginY + yOffset,
            scale: scale,
            allowSubpixelY: subRowOffset > 0.01,
            textColorSIMD: MetalGeometry.colorToSIMD(caretTextColor),
            bgLuminance: MetalColorSpace.relativeLuminance(cursorColor),
            clip: clip,
            grayOutput: &glyphVerticesGray,
            colorOutput: &glyphVerticesColor
        )

        return OverlayDrawData(
            colorVertices: colorVertices,
            glyphVerticesGray: glyphVerticesGray,
            glyphVerticesColor: glyphVerticesColor
        )
    }

    func buildMarkedTextOverlay(
        terminalView: TerminalView,
        scale: CGFloat,
        cellWidth: CGFloat,
        cellHeight: CGFloat,
        lineDescent: CGFloat,
        lineLeading: CGFloat,
        yDisp: Int,
        subRowOffset: CGFloat
    ) -> OverlayDrawData {
        guard let text = terminalView.markedTextString, !text.isEmpty else {
            return .empty
        }
        let buffer = terminalView.terminal.displayBuffer
        let cursorRow = buffer.yBase + buffer.y
        let clampedCol = max(0, min(buffer.x, max(0, buffer.cols - 1)))
        let doublePosition: CGFloat = (cursorRow >= 0 && cursorRow < buffer.lines.count && buffer.lines[cursorRow].renderMode != .single) ? 2.0 : 1.0

        let lineOffset = cellHeight * CGFloat(cursorRow - yDisp + 1) - subRowOffset
        let originY = terminalView.bounds.height - lineOffset
        let rawOriginX = cellWidth * doublePosition * CGFloat(clampedCol)

        let attrs: [NSAttributedString.Key: Any] = [
            .font: terminalView.fontSet.normal,
            .foregroundColor: terminalView.nativeForegroundColor,
            .ligature: 0
        ]
        let ctLine = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
        let textWidth = ceil(CGFloat(CTLineGetTypographicBounds(ctLine, nil, nil, nil)))
        let padX: CGFloat = 2
        let pillWidth = max(cellWidth, textWidth + padX * 2)
        let originX = min(max(0, rawOriginX), max(0, terminalView.bounds.width - pillWidth))

        let x0 = originX * scale
        let y0 = originY * scale
        let x1 = (originX + pillWidth) * scale
        let y1 = (originY + cellHeight) * scale

        var colorVertices: [ColorVertex] = []
        var glyphVerticesGray: [GlyphVertex] = []
        var glyphVerticesColor: [GlyphVertex] = []

        let bgColor = MetalGeometry.colorToSIMD(terminalView.nativeBackgroundColor.withAlphaComponent(0.96))
        colorVertices.append(contentsOf: MetalGeometry.quadVertices(x0: x0, y0: y0, x1: x1, y1: y1, color: bgColor))

        let underlineH = max(1.5, terminalView.fontSet.underlineThickness()) * scale
        let accentColor = MetalGeometry.colorToSIMD(terminalView.caretColor)
        colorVertices.append(contentsOf: MetalGeometry.quadVertices(x0: x0, y0: y0, x1: x1, y1: y0 + underlineH, color: accentColor))

        let yOffset = ceil(lineDescent + lineLeading)
        let clip = ClipRect(minX: Float(x0), minY: Float(y0), maxX: Float(x1), maxY: Float(y1))
        appendCTLineGlyphs(
            ctLine: ctLine,
            fallbackFont: terminalView.fontSet.normal,
            baseX: originX + padX,
            baselineY: originY + yOffset,
            scale: scale,
            allowSubpixelY: subRowOffset > 0.01,
            textColorSIMD: MetalGeometry.colorToSIMD(terminalView.nativeForegroundColor),
            bgLuminance: MetalColorSpace.relativeLuminance(bgColor),
            clip: clip,
            grayOutput: &glyphVerticesGray,
            colorOutput: &glyphVerticesColor
        )

        return OverlayDrawData(
            colorVertices: colorVertices,
            glyphVerticesGray: glyphVerticesGray,
            glyphVerticesColor: glyphVerticesColor
        )
    }

    static func isBlinkStyle(_ style: CursorStyle) -> Bool {
        switch style {
        case .blinkBlock, .blinkUnderline, .blinkBar:
            return true
        case .steadyBlock, .steadyUnderline, .steadyBar:
            return false
        }
    }

    private func appendCTLineGlyphs(
        ctLine: CTLine,
        fallbackFont: TTFont,
        baseX: CGFloat,
        baselineY: CGFloat,
        scale: CGFloat,
        allowSubpixelY: Bool,
        textColorSIMD: SIMD4<Float>,
        bgLuminance: Float,
        clip: ClipRect,
        grayOutput: inout [GlyphVertex],
        colorOutput: inout [GlyphVertex]
    ) {
        guard let runs = CTLineGetGlyphRuns(ctLine) as? [CTRun] else { return }
        let grayStyle = SIMD4<Float>(bgLuminance, 0, 0, 0)
        let colorStyle = SIMD4<Float>(bgLuminance, 1, 0, 0)
        for run in runs {
            let count = CTRunGetGlyphCount(run)
            guard count > 0 else { continue }
            let runAttrs = CTRunGetAttributes(run) as? [NSAttributedString.Key: Any] ?? [:]
            let runFont = (runAttrs[.font] as? TTFont) ?? fallbackFont
            let scaledFont = atlasStore.scaledFont(for: runFont as CTFont, scale: scale)

            let glyphs = [CGGlyph](unsafeUninitializedCapacity: count) { ptr, outCount in
                CTRunGetGlyphs(run, CFRange(), ptr.baseAddress!)
                outCount = count
            }
            var ctPositions = [CGPoint](repeating: .zero, count: count)
            CTRunGetPositions(run, CFRange(), &ctPositions)

            for i in 0..<count {
                guard let entry = atlasStore.glyphEntry(for: scaledFont, glyph: glyphs[i]),
                      entry.size.width > 0, entry.size.height > 0 else {
                    continue
                }
                let ctPos = ctPositions[i]
                let snappedOriginX = MetalColorSpace.quantizePixelOrigin((baseX + ctPos.x) * scale, allowSubpixel: false)
                let snappedOriginY = MetalColorSpace.quantizePixelOrigin((baselineY + ctPos.y) * scale, allowSubpixel: allowSubpixelY)
                let pxX = Float(snappedOriginX + entry.bearing.x)
                let pxY = Float(snappedOriginY + entry.bearing.y)
                let x1 = pxX + Float(entry.size.width)
                let y1 = pxY + Float(entry.size.height)

                let atlasSize = Float(entry.atlasKind == .color ? atlasStore.colorAtlas.size : atlasStore.grayscaleAtlas.size)
                let u0 = Float(entry.region.x) / atlasSize
                let v0 = Float(entry.region.y) / atlasSize
                let u1 = Float(entry.region.x + entry.region.width) / atlasSize
                let v1 = Float(entry.region.y + entry.region.height) / atlasSize
                let color = entry.isColor ? SIMD4<Float>(1, 1, 1, 1) : textColorSIMD
                let style = entry.isColor ? colorStyle : grayStyle

                if let clipped = MetalGeometry.clipRect(pxX, pxY, x1, y1, u0, v0, u1, v1, clip) {
                    let verts = MetalGeometry.glyphQuadVertices(
                        x0: clipped.x0, y0: clipped.y0, x1: clipped.x1, y1: clipped.y1,
                        u0: clipped.u0, v0: clipped.v0, u1: clipped.u1, v1: clipped.v1,
                        color: color,
                        styleParams: style
                    )
                    switch entry.atlasKind {
                    case .grayscale:
                        grayOutput.append(contentsOf: verts)
                    case .color:
                        colorOutput.append(contentsOf: verts)
                    }
                }
            }
        }
    }
}
#endif
