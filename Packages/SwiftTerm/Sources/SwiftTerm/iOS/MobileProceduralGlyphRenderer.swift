#if os(iOS) || os(visionOS)
import UIKit
import CoreGraphics

/// Pixel-snapped procedural vector renderer for Box Drawing, Block Elements, Braille,
/// Powerline dividers, Geometric Shapes, and Legacy Computing Sextants on UIKit's top-down canvas.
enum MobileProceduralGlyphRenderer {
    static func isProceduralScalar(_ scalar: UInt32) -> Bool {
        switch scalar {
        case 0x2500...0x257F, // Box Drawing
             0x2580...0x259F, // Block Elements
             0x25A0...0x25FF, // Geometric Shapes (subset falls back if unhandled)
             0x2800...0x28FF, // Braille Patterns
             0xE0A0...0xE0A3, // Powerline Symbols (branch, LN, lock, CN)
             0xE0B0...0xE0D7, // Powerline & Extra Dividers
             0x1FB00...0x1FB3B: // Legacy Computing Sextants
            return supportsExactScalar(scalar)
        default:
            return false
        }
    }

    private static func supportsExactScalar(_ s: UInt32) -> Bool {
        switch s {
        case 0x2500...0x257F, 0x2580...0x259F, 0x2800...0x28FF,
             0xE0A0...0xE0A3, 0xE0B0...0xE0D7, 0x1FB00...0x1FB3B:
            return true
        case 0x25A0, 0x25A1, 0x25AA, 0x25AB, 0x25AC, 0x25AE,
             0x25B2, 0x25B3, 0x25B6, 0x25B7, 0x25B8, 0x25BA,
             0x25BC, 0x25BD, 0x25BE, 0x25C0, 0x25C1, 0x25C2, 0x25C4,
             0x25C6, 0x25C7, 0x25CA, 0x25CB, 0x25CF, 0x25E2, 0x25E3, 0x25E4, 0x25E5:
            return true
        default:
            return false
        }
    }

    /// Renders a procedural glyph into a pixel-snapped cell rectangle in UIKit top-down coordinates.
    @discardableResult
    static func draw(
        scalar: UInt32,
        in ctx: CGContext,
        cellRect rawRect: CGRect,
        scale: CGFloat,
        color: UIColor
    ) -> Bool {
        let s = max(1.0, scale)
        let x0 = round(rawRect.minX * s) / s
        let y0 = round(rawRect.minY * s) / s
        let x1 = round(rawRect.maxX * s) / s
        let y1 = round(rawRect.maxY * s) / s
        let rect = CGRect(x: x0, y: y0, width: max(1.0 / s, x1 - x0), height: max(1.0 / s, y1 - y0))

        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.setFillColor(color.cgColor)
        ctx.setStrokeColor(color.cgColor)

        switch scalar {
        case 0x2500...0x257F:
            drawBoxDrawing(scalar: scalar, in: ctx, rect: rect, scale: s, color: color)
            return true
        case 0x2580...0x259F:
            drawBlockElement(scalar: scalar, in: ctx, rect: rect, scale: s, color: color)
            return true
        case 0x2800...0x28FF:
            drawBraille(scalar: scalar, in: ctx, rect: rect, scale: s)
            return true
        case 0xE0A0...0xE0A3, 0xE0B0...0xE0D7:
            drawPowerline(scalar: scalar, in: ctx, rect: rect, scale: s)
            return true
        case 0x1FB00...0x1FB3B:
            drawSextant(scalar: scalar, in: ctx, rect: rect, scale: s)
            return true
        case 0x25A0...0x25FF:
            return drawGeometricShape(scalar: scalar, in: ctx, rect: rect, scale: s)
        default:
            return false
        }
    }

    // MARK: - Box Drawing (U+2500...U+257F)

    private static func drawBoxDrawing(scalar: UInt32, in ctx: CGContext, rect: CGRect, scale: CGFloat, color: UIColor) {
        // Flip local cell vertically so SwiftTerm's pixel-exact BoxDrawingRenderer (which uses bottom-up y)
        // maps 1:1 to UIKit's top-down cell coordinates without a single off-by-one seam!
        ctx.saveGState()
        ctx.translateBy(x: rect.minX, y: rect.maxY)
        ctx.scaleBy(x: 1.0, y: -1.0)
        let baseThicknessPx = max(1, Int(round(scale * 1.1)))
        BoxDrawingRenderer.draw(
            codePoint: scalar,
            in: ctx,
            cellOrigin: .zero,
            cellSize: rect.size,
            scale: scale,
            color: color,
            baseThicknessPx: baseThicknessPx
        )
        ctx.restoreGState()
    }

    // MARK: - Block Elements (U+2580...U+259F)

    private static func snap(_ v: CGFloat, scale: CGFloat) -> CGFloat {
        round(v * scale) / scale
    }

    private static func fillSnapped(_ ctx: CGContext, x0: CGFloat, y0: CGFloat, x1: CGFloat, y1: CGFloat, scale: CGFloat) {
        let sx0 = snap(x0, scale: scale)
        let sy0 = snap(y0, scale: scale)
        let sx1 = snap(x1, scale: scale)
        let sy1 = snap(y1, scale: scale)
        guard sx1 > sx0, sy1 > sy0 else { return }
        ctx.fill(CGRect(x: sx0, y: sy0, width: sx1 - sx0, height: sy1 - sy0))
    }

    private static func drawBlockElement(scalar: UInt32, in ctx: CGContext, rect: CGRect, scale: CGFloat, color: UIColor) {
        let w = rect.width
        let h = rect.height
        let x0 = rect.minX
        let y0 = rect.minY
        let x1 = rect.maxX
        let y1 = rect.maxY
        let mx = snap(x0 + w * 0.5, scale: scale)
        let my = snap(y0 + h * 0.5, scale: scale)

        switch scalar {
        case 0x2580: // ▀ Upper half
            fillSnapped(ctx, x0: x0, y0: y0, x1: x1, y1: my, scale: scale)
        case 0x2581...0x2588: // ▁..█ Lower 1/8 .. 8/8
            let eighths = CGFloat(scalar - 0x2580) / 8.0
            fillSnapped(ctx, x0: x0, y0: y1 - h * eighths, x1: x1, y1: y1, scale: scale)
        case 0x2589...0x258F: // ▉..▏ Left 7/8 .. 1/8
            let eighths = CGFloat(0x2590 - scalar) / 8.0
            fillSnapped(ctx, x0: x0, y0: y0, x1: x0 + w * eighths, y1: y1, scale: scale)
        case 0x2590: // ▐ Right half
            fillSnapped(ctx, x0: mx, y0: y0, x1: x1, y1: y1, scale: scale)
        case 0x2591: // ░ Light shade
            ctx.setFillColor(color.withAlphaComponent(0.25).cgColor)
            ctx.fill(rect)
        case 0x2592: // ▒ Medium shade
            ctx.setFillColor(color.withAlphaComponent(0.50).cgColor)
            ctx.fill(rect)
        case 0x2593: // ▓ Dark shade
            ctx.setFillColor(color.withAlphaComponent(0.75).cgColor)
            ctx.fill(rect)
        case 0x2594: // ▔ Upper 1/8
            fillSnapped(ctx, x0: x0, y0: y0, x1: x1, y1: y0 + h / 8.0, scale: scale)
        case 0x2595: // ▕ Right 1/8
            fillSnapped(ctx, x0: x1 - w / 8.0, y0: y0, x1: x1, y1: y1, scale: scale)
        case 0x2596...0x259F: // Quadrants (TL=1, TR=2, BL=4, BR=8)
            let table: [UInt8] = [0b0100, 0b1000, 0b0001, 0b1101, 0b1001, 0b0111, 0b1011, 0b0010, 0b0110, 0b1110]
            let mask = table[Int(scalar - 0x2596)]
            if (mask & 0b0001) != 0 { fillSnapped(ctx, x0: x0, y0: y0, x1: mx, y1: my, scale: scale) }
            if (mask & 0b0010) != 0 { fillSnapped(ctx, x0: mx, y0: y0, x1: x1, y1: my, scale: scale) }
            if (mask & 0b0100) != 0 { fillSnapped(ctx, x0: x0, y0: my, x1: mx, y1: y1, scale: scale) }
            if (mask & 0b1000) != 0 { fillSnapped(ctx, x0: mx, y0: my, x1: x1, y1: y1, scale: scale) }
        default:
            break
        }
    }

    // MARK: - Braille (U+2800...U+28FF)

    private static func drawBraille(scalar: UInt32, in ctx: CGContext, rect: CGRect, scale: CGFloat) {
        let bits = UInt8(scalar - 0x2800)
        guard bits != 0 else { return }
        ctx.setShouldAntialias(true)
        let dotDiameter = max(1.5, min(rect.width * 0.28, rect.height * 0.14))
        let r = dotDiameter * 0.5
        let xCols = [rect.minX + rect.width * 0.30, rect.minX + rect.width * 0.70]
        let yRows = [
            rect.minY + rect.height * 0.17,
            rect.minY + rect.height * 0.39,
            rect.minY + rect.height * 0.61,
            rect.minY + rect.height * 0.83,
        ]
        // Standard Unicode Braille bit layout:
        // (col 0, row 0..2) = bits 0,1,2; (col 1, row 0..2) = bits 3,4,5; (col 0, row 3) = bit 6; (col 1, row 3) = bit 7
        let map: [(bit: UInt8, col: Int, row: Int)] = [
            (0x01, 0, 0), (0x02, 0, 1), (0x04, 0, 2),
            (0x08, 1, 0), (0x10, 1, 1), (0x20, 1, 2),
            (0x40, 0, 3), (0x80, 1, 3),
        ]
        for item in map where (bits & item.bit) != 0 {
            let cx = snap(xCols[item.col], scale: scale)
            let cy = snap(yRows[item.row], scale: scale)
            ctx.fillEllipse(in: CGRect(x: cx - r, y: cy - r, width: dotDiameter, height: dotDiameter))
        }
    }

    // MARK: - Powerline Dividers (U+E0B0...U+E0BF)

    private static func drawPowerline(scalar: UInt32, in ctx: CGContext, rect: CGRect, scale: CGFloat) {
        ctx.setShouldAntialias(true)
        let x0 = rect.minX
        let y0 = rect.minY
        let x1 = rect.maxX
        let y1 = rect.maxY
        let my = (y0 + y1) * 0.5
        let strokeW = max(1.0 / scale, round(scale * 1.15) / scale)
        ctx.setLineWidth(strokeW)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        switch scalar {
        case 0xE0B0: //  Hard right arrow
            ctx.beginPath()
            ctx.move(to: CGPoint(x: x0, y: y0))
            ctx.addLine(to: CGPoint(x: x1, y: my))
            ctx.addLine(to: CGPoint(x: x0, y: y1))
            ctx.closePath()
            ctx.fillPath()
        case 0xE0B1: //  Soft right chevron
            ctx.beginPath()
            ctx.move(to: CGPoint(x: x0 + strokeW * 0.5, y: y0 + strokeW * 0.5))
            ctx.addLine(to: CGPoint(x: x1 - strokeW * 0.5, y: my))
            ctx.addLine(to: CGPoint(x: x0 + strokeW * 0.5, y: y1 - strokeW * 0.5))
            ctx.strokePath()
        case 0xE0B2: //  Hard left arrow
            ctx.beginPath()
            ctx.move(to: CGPoint(x: x1, y: y0))
            ctx.addLine(to: CGPoint(x: x0, y: my))
            ctx.addLine(to: CGPoint(x: x1, y: y1))
            ctx.closePath()
            ctx.fillPath()
        case 0xE0B3: //  Soft left chevron
            ctx.beginPath()
            ctx.move(to: CGPoint(x: x1 - strokeW * 0.5, y: y0 + strokeW * 0.5))
            ctx.addLine(to: CGPoint(x: x0 + strokeW * 0.5, y: my))
            ctx.addLine(to: CGPoint(x: x1 - strokeW * 0.5, y: y1 - strokeW * 0.5))
            ctx.strokePath()
        case 0xE0B4: //  Right rounded cap
            let path = UIBezierPath()
            path.move(to: CGPoint(x: x0, y: y0))
            path.addQuadCurve(to: CGPoint(x: x0, y: y1), controlPoint: CGPoint(x: x1 + rect.width * 0.28, y: my))
            path.close()
            ctx.addPath(path.cgPath)
            ctx.fillPath()
        case 0xE0B5: //  Right rounded arc
            let path = UIBezierPath()
            path.move(to: CGPoint(x: x0, y: y0 + strokeW * 0.5))
            path.addQuadCurve(to: CGPoint(x: x0, y: y1 - strokeW * 0.5), controlPoint: CGPoint(x: x1 + rect.width * 0.20, y: my))
            ctx.addPath(path.cgPath)
            ctx.strokePath()
        case 0xE0B6: //  Left rounded cap
            let path = UIBezierPath()
            path.move(to: CGPoint(x: x1, y: y0))
            path.addQuadCurve(to: CGPoint(x: x1, y: y1), controlPoint: CGPoint(x: x0 - rect.width * 0.28, y: my))
            path.close()
            ctx.addPath(path.cgPath)
            ctx.fillPath()
        case 0xE0B7: //  Left rounded arc
            let path = UIBezierPath()
            path.move(to: CGPoint(x: x1, y: y0 + strokeW * 0.5))
            path.addQuadCurve(to: CGPoint(x: x1, y: y1 - strokeW * 0.5), controlPoint: CGPoint(x: x0 - rect.width * 0.20, y: my))
            ctx.addPath(path.cgPath)
            ctx.strokePath()
        case 0xE0B8: //  Lower-left triangle
            ctx.beginPath()
            ctx.move(to: CGPoint(x: x0, y: y0))
            ctx.addLine(to: CGPoint(x: x1, y: y1))
            ctx.addLine(to: CGPoint(x: x0, y: y1))
            ctx.closePath()
            ctx.fillPath()
        case 0xE0B9, 0xE0BF: //  /  Backslash diagonal
            ctx.beginPath()
            ctx.move(to: CGPoint(x: x0, y: y0))
            ctx.addLine(to: CGPoint(x: x1, y: y1))
            ctx.strokePath()
        case 0xE0BA: //  Lower-right triangle
            ctx.beginPath()
            ctx.move(to: CGPoint(x: x1, y: y0))
            ctx.addLine(to: CGPoint(x: x1, y: y1))
            ctx.addLine(to: CGPoint(x: x0, y: y1))
            ctx.closePath()
            ctx.fillPath()
        case 0xE0BB, 0xE0BD: //  /  Forward slash diagonal
            ctx.beginPath()
            ctx.move(to: CGPoint(x: x0, y: y1))
            ctx.addLine(to: CGPoint(x: x1, y: y0))
            ctx.strokePath()
        case 0xE0BC: //  Upper-left triangle
            ctx.beginPath()
            ctx.move(to: CGPoint(x: x0, y: y0))
            ctx.addLine(to: CGPoint(x: x1, y: y0))
            ctx.addLine(to: CGPoint(x: x0, y: y1))
            ctx.closePath()
            ctx.fillPath()
        case 0xE0BE: //  Upper-right triangle
            ctx.beginPath()
            ctx.move(to: CGPoint(x: x0, y: y0))
            ctx.addLine(to: CGPoint(x: x1, y: y0))
            ctx.addLine(to: CGPoint(x: x1, y: y1))
            ctx.closePath()
            ctx.fillPath()
        case 0xE0A0: //  Git branch icon
            let lx = x0 + rect.width * 0.28
            let rx = x0 + rect.width * 0.72
            let topY = y0 + rect.height * 0.22
            let midY = y0 + rect.height * 0.46
            let botY = y0 + rect.height * 0.78
            let r = max(1.3, min(rect.width, rect.height) * 0.11)
            ctx.beginPath()
            ctx.move(to: CGPoint(x: lx, y: topY))
            ctx.addLine(to: CGPoint(x: lx, y: botY))
            ctx.move(to: CGPoint(x: rx, y: topY + r))
            ctx.addQuadCurve(to: CGPoint(x: lx, y: midY + r), control: CGPoint(x: rx, y: midY + r))
            ctx.strokePath()
            ctx.fillEllipse(in: CGRect(x: lx - r, y: topY - r, width: r * 2, height: r * 2))
            ctx.fillEllipse(in: CGRect(x: lx - r, y: botY - r, width: r * 2, height: r * 2))
            ctx.fillEllipse(in: CGRect(x: rx - r, y: topY - r, width: r * 2, height: r * 2))
        case 0xE0A2: //  Lock icon
            let bw = rect.width * 0.62
            let bh = rect.height * 0.36
            let bx = rect.midX - bw * 0.5
            let by = y0 + rect.height * 0.46
            ctx.fill(CGRect(x: bx, y: by, width: bw, height: bh))
            let shackleR = bw * 0.30
            ctx.addArc(center: CGPoint(x: rect.midX, y: by), radius: shackleR, startAngle: .pi, endAngle: 0, clockwise: false)
            ctx.strokePath()
        case 0xE0A1, 0xE0A3: //  LN /  CN compact line indicator
            let padX = rect.width * 0.18
            let padY = rect.height * 0.24
            ctx.stroke(CGRect(x: x0 + padX, y: y0 + padY, width: rect.width - padX * 2, height: rect.height - padY * 2))
        case 0xE0C0...0xE0D7: // Powerline Extra (flame, pixel, waveform, trapezoid dividers)
            let isLeft = (scalar % 2) == 0 && scalar != 0xE0D2
            let steps = 4
            let stepH = rect.height / CGFloat(steps)
            for i in 0..<steps {
                let sy = y0 + CGFloat(i) * stepH
                let frac = 1.0 - abs((CGFloat(i) + 0.5) / CGFloat(steps) - 0.5) * 1.4
                let spanW = max(rect.width * 0.25, rect.width * frac)
                if isLeft {
                    fillSnapped(ctx, x0: x0, y0: sy, x1: x0 + spanW, y1: sy + stepH, scale: scale)
                } else {
                    fillSnapped(ctx, x0: x1 - spanW, y0: sy, x1: x1, y1: sy + stepH, scale: scale)
                }
            }
        default:
            break
        }
    }

    // MARK: - Legacy Computing Sextants (U+1FB00...U+1FB3B)

    private static func drawSextant(scalar: UInt32, in ctx: CGContext, rect: CGRect, scale: CGFloat) {
        // Unicode 13.0 Legacy Computing 2x3 sextants skip 0b000000 (space), 0b010101 (▌), 0b101010 (▐), 0b111111 (█)
        let idx = Int(scalar - 0x1FB00)
        var pattern = idx + 1
        if pattern >= 0b010101 { pattern += 1 }
        if pattern >= 0b101010 { pattern += 1 }
        let mask = UInt8(pattern & 0x3F)

        let x0 = rect.minX
        let mx = snap(rect.minX + rect.width * 0.5, scale: scale)
        let x1 = rect.maxX
        let y0 = rect.minY
        let y1Third = snap(rect.minY + rect.height / 3.0, scale: scale)
        let y2Third = snap(rect.minY + rect.height * 2.0 / 3.0, scale: scale)
        let y1 = rect.maxY

        if (mask & 0x01) != 0 { fillSnapped(ctx, x0: x0, y0: y0, x1: mx, y1: y1Third, scale: scale) }
        if (mask & 0x02) != 0 { fillSnapped(ctx, x0: mx, y0: y0, x1: x1, y1: y1Third, scale: scale) }
        if (mask & 0x04) != 0 { fillSnapped(ctx, x0: x0, y0: y1Third, x1: mx, y1: y2Third, scale: scale) }
        if (mask & 0x08) != 0 { fillSnapped(ctx, x0: mx, y0: y1Third, x1: x1, y1: y2Third, scale: scale) }
        if (mask & 0x10) != 0 { fillSnapped(ctx, x0: x0, y0: y2Third, x1: mx, y1: y1, scale: scale) }
        if (mask & 0x20) != 0 { fillSnapped(ctx, x0: mx, y0: y2Third, x1: x1, y1: y1, scale: scale) }
    }

    // MARK: - Geometric Shapes (U+25A0...U+25FF)

    private static func drawGeometricShape(scalar: UInt32, in ctx: CGContext, rect: CGRect, scale: CGFloat) -> Bool {
        ctx.setShouldAntialias(true)
        let side = min(rect.width, rect.height) * 0.72
        let smallSide = side * 0.58
        let cx = rect.midX
        let cy = rect.midY
        let strokeW = max(1.0 / scale, round(scale * 1.1) / scale)
        ctx.setLineWidth(strokeW)

        switch scalar {
        case 0x25A0: // ■
            ctx.fill(CGRect(x: cx - side * 0.5, y: cy - side * 0.5, width: side, height: side))
        case 0x25A1: // □
            ctx.stroke(CGRect(x: cx - side * 0.5, y: cy - side * 0.5, width: side, height: side).insetBy(dx: strokeW * 0.5, dy: strokeW * 0.5))
        case 0x25AA: // ▪
            ctx.fill(CGRect(x: cx - smallSide * 0.5, y: cy - smallSide * 0.5, width: smallSide, height: smallSide))
        case 0x25AB: // ▫
            ctx.stroke(CGRect(x: cx - smallSide * 0.5, y: cy - smallSide * 0.5, width: smallSide, height: smallSide))
        case 0x25AC: // ▬
            ctx.fill(CGRect(x: rect.minX + rect.width * 0.1, y: cy - side * 0.28, width: rect.width * 0.8, height: side * 0.56))
        case 0x25AE: // ▮
            ctx.fill(CGRect(x: cx - side * 0.32, y: rect.minY + rect.height * 0.16, width: side * 0.64, height: rect.height * 0.68))
        case 0x25B2, 0x25B3: // ▲ △
            let h = side * 0.86
            ctx.beginPath()
            ctx.move(to: CGPoint(x: cx, y: cy - h * 0.5))
            ctx.addLine(to: CGPoint(x: cx + side * 0.5, y: cy + h * 0.5))
            ctx.addLine(to: CGPoint(x: cx - side * 0.5, y: cy + h * 0.5))
            ctx.closePath()
            scalar == 0x25B2 ? ctx.fillPath() : ctx.strokePath()
        case 0x25B6, 0x25B7, 0x25B8, 0x25BA: // ▶ ▷ ▸ ►
            let s = (scalar == 0x25B8) ? smallSide : side
            ctx.beginPath()
            ctx.move(to: CGPoint(x: cx - s * 0.42, y: cy - s * 0.5))
            ctx.addLine(to: CGPoint(x: cx + s * 0.48, y: cy))
            ctx.addLine(to: CGPoint(x: cx - s * 0.42, y: cy + s * 0.5))
            ctx.closePath()
            scalar == 0x25B7 ? ctx.strokePath() : ctx.fillPath()
        case 0x25BC, 0x25BD, 0x25BE: // ▼ ▽ ▾
            let s = (scalar == 0x25BE) ? smallSide : side
            let h = s * 0.86
            ctx.beginPath()
            ctx.move(to: CGPoint(x: cx - s * 0.5, y: cy - h * 0.5))
            ctx.addLine(to: CGPoint(x: cx + s * 0.5, y: cy - h * 0.5))
            ctx.addLine(to: CGPoint(x: cx, y: cy + h * 0.5))
            ctx.closePath()
            scalar == 0x25BD ? ctx.strokePath() : ctx.fillPath()
        case 0x25C0, 0x25C1, 0x25C2, 0x25C4: // ◀ ◁ ◂ ◄
            let s = (scalar == 0x25C2) ? smallSide : side
            ctx.beginPath()
            ctx.move(to: CGPoint(x: cx + s * 0.42, y: cy - s * 0.5))
            ctx.addLine(to: CGPoint(x: cx - s * 0.48, y: cy))
            ctx.addLine(to: CGPoint(x: cx + s * 0.42, y: cy + s * 0.5))
            ctx.closePath()
            scalar == 0x25C1 ? ctx.strokePath() : ctx.fillPath()
        case 0x25C6, 0x25C7, 0x25CA: // ◆ ◇ ◊
            let rx = (scalar == 0x25CA) ? side * 0.38 : side * 0.5
            let ry = side * 0.5
            ctx.beginPath()
            ctx.move(to: CGPoint(x: cx, y: cy - ry))
            ctx.addLine(to: CGPoint(x: cx + rx, y: cy))
            ctx.addLine(to: CGPoint(x: cx, y: cy + ry))
            ctx.addLine(to: CGPoint(x: cx - rx, y: cy))
            ctx.closePath()
            scalar == 0x25C6 ? ctx.fillPath() : ctx.strokePath()
        case 0x25CB: // ○
            ctx.strokeEllipse(in: CGRect(x: cx - side * 0.46, y: cy - side * 0.46, width: side * 0.92, height: side * 0.92))
        case 0x25CF: // ●
            ctx.fillEllipse(in: CGRect(x: cx - side * 0.46, y: cy - side * 0.46, width: side * 0.92, height: side * 0.92))
        case 0x25E2: // ◢
            ctx.beginPath()
            ctx.move(to: CGPoint(x: rect.maxX, y: rect.minY))
            ctx.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            ctx.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
            ctx.closePath()
            ctx.fillPath()
        case 0x25E3: // ◣
            ctx.beginPath()
            ctx.move(to: CGPoint(x: rect.minX, y: rect.minY))
            ctx.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            ctx.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
            ctx.closePath()
            ctx.fillPath()
        case 0x25E4: // ◤
            ctx.beginPath()
            ctx.move(to: CGPoint(x: rect.minX, y: rect.minY))
            ctx.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
            ctx.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
            ctx.closePath()
            ctx.fillPath()
        case 0x25E5: // ◥
            ctx.beginPath()
            ctx.move(to: CGPoint(x: rect.minX, y: rect.minY))
            ctx.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
            ctx.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            ctx.closePath()
            ctx.fillPath()
        default:
            return false
        }
        return true
    }
}
#endif
