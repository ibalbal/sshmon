//
//  CaretView.swift
//
//  Created by Miguel de Icaza on 4/16/23.
//

#if os(macOS)
import Foundation
import CoreText

extension CaretView {
    func drawCursor(in context: CGContext, hasFocus: Bool) {
        guard let ctline, let terminal else {
            return
        }
        context.saveGState()
        defer { context.restoreGState() }

        context.clip(to: [bounds])
        context.clear(bounds)

        let resolvedBgColor = caretColor.cgColor

        if !hasFocus {
            context.setStrokeColor(resolvedBgColor)
            let lineWidth: CGFloat = 2
            context.setLineWidth(lineWidth)
            let strokeRect = bounds.insetBy(dx: lineWidth * 0.5, dy: lineWidth * 0.5)
            context.stroke(strokeRect)
            return
        }

        context.setFillColor(resolvedBgColor)
        let region: CGRect
        switch style {
        case .blinkBar, .steadyBar:
            region = CGRect(x: 0, y: 0, width: 2, height: bounds.height)
        case .blinkBlock, .steadyBlock:
            region = bounds
        case .blinkUnderline, .steadyUnderline:
            region = CGRect(x: 0, y: 0, width: bounds.width, height: 2)
        }
        context.fill([region])

        guard style == .steadyBlock || style == .blinkBlock else {
            return
        }

        let lineDescent = CTFontGetDescent(terminal.fontSet.normal)
        let lineLeading = CTFontGetLeading(terminal.fontSet.normal)
        let yOffset = ceil(lineDescent + lineLeading)
        let caretFG = caretTextColor ?? terminal.nativeForegroundColor

        context.textMatrix = .identity
        context.setFillColor(caretFG.cgColor)

        for run in CTLineGetGlyphRuns(ctline) as? [CTRun] ?? [] {
            let runGlyphsCount = CTRunGetGlyphCount(run)
            guard runGlyphsCount > 0 else { continue }
            let runAttributes = CTRunGetAttributes(run) as? [NSAttributedString.Key: Any] ?? [:]
            let runFont = (runAttributes[.font] as? TTFont) ?? terminal.fontSet.normal

            let runGlyphs = [CGGlyph](unsafeUninitializedCapacity: runGlyphsCount) { bufferPointer, count in
                CTRunGetGlyphs(run, CFRange(), bufferPointer.baseAddress!)
                count = runGlyphsCount
            }
            var ctPositions = [CGPoint](repeating: .zero, count: runGlyphsCount)
            CTRunGetPositions(run, CFRange(), &ctPositions)
            let baseX = ctPositions.first?.x ?? 0
            var positions = [CGPoint](repeating: .zero, count: runGlyphsCount)
            for i in 0..<runGlyphsCount {
                positions[i] = CGPoint(x: ctPositions[i].x - baseX, y: yOffset + ctPositions[i].y)
            }
            CTFontDrawGlyphs(runFont, runGlyphs, &positions, runGlyphsCount, context)
        }
    }
}
#endif
