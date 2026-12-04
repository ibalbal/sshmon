#if os(iOS) || os(visionOS)
import UIKit
import CoreText
import CoreGraphics

extension MobileTerminalRowShaper {
    func drawRowBackgrounds(
        _ layout: CachedRowLayout,
        in ctx: CGContext,
        originX: CGFloat,
        rowY: CGFloat
    ) {
        guard !layout.backgroundSpans.isEmpty else { return }
        let s = backingScale
        let y0 = round(rowY * s) / s
        let y1 = round((rowY + cellHeight) * s) / s
        let h = max(1.0 / s, y1 - y0)
        for span in layout.backgroundSpans {
            let x0 = round((originX + CGFloat(span.startCol) * cellWidth) * s) / s
            let x1 = round((originX + CGFloat(span.startCol + span.spanCols) * cellWidth) * s) / s
            ctx.setFillColor(span.color)
            ctx.fill(CGRect(x: x0, y: y0, width: max(1.0 / s, x1 - x0), height: h))
        }
    }

    func drawRowForeground(
        _ layout: CachedRowLayout,
        in ctx: CGContext,
        originX: CGFloat,
        rowY: CGFloat
    ) {
        let s = backingScale
        let snappedRowY = round(rowY * s) / s

        // 1. Shaped CoreText glyph batches (zero per-frame allocations!)
        if !layout.glyphBatches.isEmpty || !layout.colorEmojiCells.isEmpty {
            ctx.saveGState()
            ctx.translateBy(x: originX, y: snappedRowY + baselineOffset)
            ctx.scaleBy(x: 1.0, y: -1.0)
            ctx.textMatrix = .identity

            var currentColor: CGColor?
            for batch in layout.glyphBatches {
                if currentColor !== batch.fgColor {
                    ctx.setFillColor(batch.fgColor)
                    currentColor = batch.fgColor
                }
                batch.glyphs.withUnsafeBufferPointer { glyphPtr in
                    batch.positions.withUnsafeBufferPointer { posPtr in
                        guard let gBase = glyphPtr.baseAddress, let pBase = posPtr.baseAddress else { return }
                        CTFontDrawGlyphs(batch.font, gBase, pBase, batch.glyphs.count, ctx)
                    }
                }
            }

            for emoji in layout.colorEmojiCells {
                ctx.textPosition = CGPoint(x: emoji.xOffset, y: 0)
                CTLineDraw(emoji.ctLine, ctx)
            }
            ctx.restoreGState()
        }

        // 2. Pixel-snapped procedural glyphs (Box / Block / Braille / Powerline / Sextants / Shapes)
        for cell in layout.proceduralCells {
            let cellRect = CGRect(
                x: originX + CGFloat(cell.col) * cellWidth,
                y: snappedRowY,
                width: CGFloat(cell.spanCols) * cellWidth,
                height: cellHeight
            )
            MobileProceduralGlyphRenderer.draw(
                scalar: cell.scalar,
                in: ctx,
                cellRect: cellRect,
                scale: s,
                color: cell.color
            )
        }

        // 3. Underlines & strikethroughs
        if !layout.decorations.isEmpty {
            let lineThickness = max(1.0 / s, round(s * 1.0) / s)
            let underlineY = round((snappedRowY + cellHeight - max(1.5, lineThickness * 1.5)) * s) / s
            let strikeY = round((snappedRowY + cellHeight * 0.52) * s) / s
            for dec in layout.decorations {
                ctx.setFillColor(dec.color)
                let x0 = round((originX + CGFloat(dec.startCol) * cellWidth) * s) / s
                let w = round(CGFloat(dec.spanCols) * cellWidth * s) / s
                if dec.underline {
                    ctx.fill(CGRect(x: x0, y: underlineY, width: w, height: lineThickness))
                }
                if dec.strikethrough {
                    ctx.fill(CGRect(x: x0, y: strikeY, width: w, height: lineThickness))
                }
            }
        }
    }

    /// Draws a single character inverted under a solid block cursor using CoreText.
    func drawSingleCursorCharacter(
        _ ch: Character,
        style: CharacterStyle,
        spanCols: Int,
        color: UIColor,
        in ctx: CGContext,
        cellOrigin: CGPoint
    ) {
        if ch.unicodeScalars.count == 1,
           let scalar = ch.unicodeScalars.first,
           MobileProceduralGlyphRenderer.isProceduralScalar(scalar.value) {
            MobileProceduralGlyphRenderer.draw(
                scalar: scalar.value,
                in: ctx,
                cellRect: CGRect(origin: cellOrigin, size: CGSize(width: CGFloat(spanCols) * cellWidth, height: cellHeight)),
                scale: backingScale,
                color: color
            )
            return
        }
        let font = pickCTFont(for: style)
        let attr = NSAttributedString(string: String(ch), attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color.cgColor,
            .ligature: 0,
        ])
        let line = CTLineCreateWithAttributedString(attr)
        ctx.saveGState()
        ctx.translateBy(x: cellOrigin.x, y: cellOrigin.y + baselineOffset)
        ctx.scaleBy(x: 1.0, y: -1.0)
        ctx.textMatrix = .identity
        ctx.textPosition = .zero
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }
}
#endif
