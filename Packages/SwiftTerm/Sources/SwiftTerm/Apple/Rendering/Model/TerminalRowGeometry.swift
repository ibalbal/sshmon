import Foundation

/// Pure cross-platform row geometry, DEC line-mode transforms, backgrounds, search highlights,
/// and text decoration builders shared across `TerminalRowShaper`, `TerminalRowMaterializer`, and `TerminalImagePlacementBuilder`.
enum TerminalRowGeometry {
    static func isLigatureOperatorScalar(_ code: Int32) -> Bool {
        switch code {
        case 0x21, 0x23, 0x24, 0x25, 0x26, 0x2A, 0x2B, 0x2D, 0x2E, 0x2F,
             0x3A, 0x3B, 0x3C, 0x3D, 0x3E, 0x3F, 0x40, 0x5C, 0x5E, 0x7C, 0x7E:
            return true
        default:
            return false
        }
    }

    static func isPlainNonLigatureASCII(_ code: Int32) -> Bool {
        code == 0
            || code == 0x20
            || code == 0x09
            || (code >= 0x30 && code <= 0x39)
            || (code >= 0x41 && code <= 0x5A)
            || (code >= 0x61 && code <= 0x7A)
    }

    /// Computes columns where ligatures should be broken at the logical cursor cell (Ghostty semantics).
    /// Depends ONLY on logical cursor position and line contents — NEVER on blink phase or selection.
    static func ligatureBreakColumns(
        for line: TerminalFrameLine,
        cols: Int,
        cursorCol: Int?,
        ligaturesEnabled: Bool
    ) -> Range<Int>? {
        guard ligaturesEnabled, let cursorCol, cols > 0 else { return nil }
        let limit = min(cols, line.cells.count)
        guard cursorCol >= 0, cursorCol < limit else { return nil }
        let cell = line.cells[cursorCol]
        if cell.isSimpleRune {
            if isLigatureOperatorScalar(cell.code) {
                var start = cursorCol
                while start > 0 && line.cells[start - 1].isSimpleRune && isLigatureOperatorScalar(line.cells[start - 1].code) {
                    start -= 1
                }
                var end = cursorCol + 1
                while end < limit && line.cells[end].isSimpleRune && isLigatureOperatorScalar(line.cells[end].code) {
                    end += 1
                }
                return start..<end
            }
            if isPlainNonLigatureASCII(cell.code) {
                return nil
            }
        }
        let leftIsOp = cursorCol > 0 && line.cells[cursorCol - 1].isSimpleRune && isLigatureOperatorScalar(line.cells[cursorCol - 1].code)
        let rightIsOp = cursorCol + 1 < limit && line.cells[cursorCol + 1].isSimpleRune && isLigatureOperatorScalar(line.cells[cursorCol + 1].code)
        if leftIsOp || rightIsOp {
            return cursorCol..<(cursorCol + 1)
        }
        return nil
    }

    /// Computes row-local selection column range (`startCol..<endCol`) if `selection` intersects `absoluteRow`.
    static func selectionColumns(
        forAbsoluteRow absoluteRow: Int,
        cols: Int,
        selection: TerminalSelectionRange?
    ) -> Range<Int>? {
        guard let sel = selection, cols > 0 else { return nil }
        let (startRow, startCol, endRow, endCol): (Int, Int, Int, Int)
        if (sel.startRow, sel.startCol) <= (sel.endRow, sel.endCol) {
            (startRow, startCol, endRow, endCol) = (sel.startRow, sel.startCol, sel.endRow, sel.endCol)
        } else {
            (startRow, startCol, endRow, endCol) = (sel.endRow, sel.endCol, sel.startRow, sel.startCol)
        }
        guard absoluteRow >= startRow && absoluteRow <= endRow else { return nil }
        let lo = (absoluteRow == startRow) ? max(0, min(cols, startCol)) : 0
        let hi = (absoluteRow == endRow) ? max(0, min(cols, endCol)) : cols
        guard hi > lo else { return nil }
        return lo..<hi
    }

    /// Computes row-local normal and current search highlight spans (works identically for visible + overscan rows).
    static func searchSpans(
        forAbsoluteRow absoluteRow: Int,
        cols: Int,
        highlights: [TerminalHighlightRange],
        currentHighlight: TerminalHighlightRange?
    ) -> [TerminalRowSearchSpan] {
        guard cols > 0 else { return [] }
        func rowRange(_ range: TerminalHighlightRange) -> Range<Int>? {
            guard absoluteRow >= range.startRow && absoluteRow <= range.endRow else { return nil }
            let lo = (absoluteRow == range.startRow) ? max(0, min(cols, range.startCol)) : 0
            let hi = (absoluteRow == range.endRow) ? max(0, min(cols, range.endCol)) : cols
            return hi > lo ? (lo..<hi) : nil
        }

        let currentRowRange = currentHighlight.flatMap(rowRange)
        var spans: [TerminalRowSearchSpan] = []

        for hit in highlights {
            guard let r = rowRange(hit) else { continue }
            if let cur = currentRowRange, r == cur {
                continue
            }
            spans.append(TerminalRowSearchSpan(lowerBound: r.lowerBound, upperBound: r.upperBound, isCurrent: false))
        }
        if let cur = currentRowRange {
            spans.append(TerminalRowSearchSpan(lowerBound: cur.lowerBound, upperBound: cur.upperBound, isCurrent: true))
        }

        spans.sort { lhs, rhs in
            if lhs.lowerBound != rhs.lowerBound { return lhs.lowerBound < rhs.lowerBound }
            if lhs.upperBound != rhs.upperBound { return lhs.upperBound < rhs.upperBound }
            return !lhs.isCurrent && rhs.isCurrent
        }
        return spans
    }

    static func transformRect(
        x0: Double,
        y0: Double,
        x1: Double,
        y1: Double,
        renderMode: BufferLine.RenderLineMode,
        pivotY: Double
    ) -> (Float, Float, Float, Float) {
        func map(_ x: Double, _ y: Double) -> (Double, Double) {
            switch renderMode {
            case .single:
                return (x, y)
            case .doubleWidth:
                return (x * 2.0, y)
            case .doubledTop, .doubledDown:
                return (x * 2.0, pivotY + (y - pivotY) * 2.0)
            }
        }
        let p0 = map(x0, y0)
        let p1 = map(x1, y1)
        return (
            Float(min(p0.0, p1.0)),
            Float(min(p0.1, p1.1)),
            Float(max(p0.0, p1.0)),
            Float(max(p0.1, p1.1))
        )
    }

    static func makeTransformedQuad(
        x0: Double,
        y0: Double,
        x1: Double,
        y1: Double,
        color: TerminalLinearColor,
        renderMode: BufferLine.RenderLineMode,
        pivotY: Double,
        clipRect: TerminalGPUClipRect?
    ) -> TerminalPreparedQuad? {
        let t = transformRect(x0: x0, y0: y0, x1: x1, y1: y1, renderMode: renderMode, pivotY: pivotY)
        let minX = clipRect.map { max(t.0, $0.minX) } ?? t.0
        let minY = clipRect.map { max(t.1, $0.minY) } ?? t.1
        let maxX = clipRect.map { min(t.2, $0.maxX) } ?? t.2
        let maxY = clipRect.map { min(t.3, $0.maxY) } ?? t.3
        guard minX < maxX, minY < maxY else { return nil }
        return TerminalPreparedQuad(x0: minX, y0: minY, x1: maxX, y1: maxY, color: color, clip: nil)
    }

    static func clipUVRect(
        x0: Float, y0: Float, x1: Float, y1: Float,
        u0: Float, v0: Float, u1: Float, v1: Float,
        clip: TerminalGPUClipRect?
    ) -> (x0: Float, y0: Float, x1: Float, y1: Float, u0: Float, v0: Float, u1: Float, v1: Float)? {
        guard let clip else { return (x0, y0, x1, y1, u0, v0, u1, v1) }
        let width = x1 - x0
        let height = y1 - y0
        guard width > 0, height > 0 else { return nil }
        let minX = max(x0, clip.minX)
        let minY = max(y0, clip.minY)
        let maxX = min(x1, clip.maxX)
        let maxY = min(y1, clip.maxY)
        guard minX < maxX, minY < maxY else { return nil }
        let du = u1 - u0
        let dv = v1 - v0
        return (
            minX, minY, maxX, maxY,
            u0 + (minX - x0) / width * du,
            v0 + (minY - y0) / height * dv,
            u0 + (maxX - x0) / width * du,
            v0 + (maxY - y0) / height * dv
        )
    }

    static func appendLineDecoration(
        x0: Double,
        x1: Double,
        yCenter: Double,
        thickness: Double,
        color: TerminalLinearColor,
        style: UnderlineStyle,
        scale: Double,
        renderMode: BufferLine.RenderLineMode,
        pivotY: Double,
        clipRect: TerminalGPUClipRect?,
        output: inout [TerminalPreparedQuad]
    ) {
        let half = thickness * 0.5
        func emit(_ a: Double, _ b: Double, _ cy: Double) {
            if let q = makeTransformedQuad(
                x0: a, y0: cy - half, x1: b, y1: cy + half,
                color: color, renderMode: renderMode, pivotY: pivotY, clipRect: clipRect
            ) {
                output.append(q)
            }
        }
        switch style {
        case .none:
            break
        case .single, .double:
            emit(x0, x1, yCenter)
        case .dotted, .dashed:
            let seg = style == .dotted ? max(thickness, scale) : max(thickness * 2.0, scale * 2.0)
            let gap = style == .dotted ? (seg * 2.0) : seg
            var pos = x0
            while pos < x1 {
                let end = min(pos + seg, x1)
                emit(pos, end, yCenter)
                pos += seg + gap
            }
        case .curly:
            let amp = max(thickness, scale)
            let wavelength = max(thickness * 4.0, scale * 4.0)
            let step = max(thickness, scale)
            var pos = x0
            while pos < x1 {
                let phase = (pos - x0) / wavelength * (Double.pi * 2.0)
                let end = min(pos + step, x1)
                emit(pos, end, yCenter + amp * sin(phase))
                pos = end
            }
        }
    }
}
