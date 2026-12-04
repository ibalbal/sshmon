//
//  ProceduralGlyphCanvas.swift
//  SwiftTerm
//
//  Top-down pixel-snapped vector canvas shared by ProceduralGlyphRenderer across CoreGraphics & Metal.
//

#if os(macOS) || os(iOS) || os(visionOS)
import CoreGraphics
import Foundation
#if os(iOS) || os(visionOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

struct ProceduralRenderItem {
    let column: Int
    let columnWidth: Int
    let codePoint: UInt32
    let foregroundColor: TTColor
}

struct ProceduralCellCanvas {
    let context: CGContext
    let origin: CGPoint
    let cellSize: CGSize
    let widthPx: Int
    let heightPx: Int
    let scale: CGFloat
    let strokePx: Int
    let color: CGColor

    @inline(__always)
    func pt(_ xPx: Double, _ yPx: Double) -> CGPoint {
        CGPoint(
            x: origin.x + CGFloat(xPx) / scale,
            y: origin.y + cellSize.height - CGFloat(yPx) / scale
        )
    }

    func setAntialias(_ enabled: Bool) {
        context.setAllowsAntialiasing(enabled)
        context.setShouldAntialias(enabled)
    }

    func prepareFill(alpha: CGFloat) {
        context.setFillColor(color.copy(alpha: color.alpha * alpha) ?? color)
    }

    func prepareStroke(alpha: CGFloat) {
        context.setStrokeColor(color.copy(alpha: color.alpha * alpha) ?? color)
        context.setLineWidth(CGFloat(strokePx) / scale)
        context.setLineCap(.round)
        context.setLineJoin(.round)
    }

    func fillPixelBox(x0: Int, y0: Int, x1: Int, y1: Int) {
        let cx0 = max(0, min(widthPx, x0))
        let cx1 = max(0, min(widthPx, x1))
        let cy0 = max(0, min(heightPx, y0))
        let cy1 = max(0, min(heightPx, y1))
        guard cx1 > cx0, cy1 > cy0 else { return }
        let rect = CGRect(
            x: origin.x + CGFloat(cx0) / scale,
            y: origin.y + cellSize.height - CGFloat(cy1) / scale,
            width: CGFloat(cx1 - cx0) / scale,
            height: CGFloat(cy1 - cy0) / scale
        )
        context.fill(rect)
    }

    func fillCenteredBox(size: Double, filled: Bool) {
        drawCenteredRect(w: size, h: size, filled: filled)
    }

    func drawCenteredRect(w: Double, h: Double, filled: Bool) {
        setAntialias(false)
        let x0 = max(0, Int(((Double(widthPx) - w) * 0.5).rounded()))
        let x1 = min(widthPx, max(x0 + 2, Int(((Double(widthPx) + w) * 0.5).rounded())))
        let y0 = max(0, Int(((Double(heightPx) - h) * 0.5).rounded()))
        let y1 = min(heightPx, max(y0 + 2, Int(((Double(heightPx) + h) * 0.5).rounded())))
        prepareFill(alpha: 1.0)
        if filled {
            fillPixelBox(x0: x0, y0: y0, x1: x1, y1: y1)
        } else {
            let t = min(strokePx, max(1, min(x1 - x0, y1 - y0) / 3))
            fillPixelBox(x0: x0, y0: y0, x1: x1, y1: y0 + t)
            fillPixelBox(x0: x0, y0: y1 - t, x1: x1, y1: y1)
            fillPixelBox(x0: x0, y0: y0 + t, x1: x0 + t, y1: y1 - t)
            fillPixelBox(x0: x1 - t, y0: y0 + t, x1: x1, y1: y1 - t)
        }
    }

    func fillPolygon(_ points: [(Double, Double)], evenOdd: Bool = false) {
        guard points.count >= 3 else { return }
        let path = CGMutablePath()
        path.move(to: pt(points[0].0, points[0].1))
        for p in points.dropFirst() {
            path.addLine(to: pt(p.0, p.1))
        }
        path.closeSubpath()
        context.addPath(path)
        context.fillPath(using: evenOdd ? .evenOdd : .winding)
    }

    func strokePolyline(_ points: [(Double, Double)], closed: Bool = false) {
        guard points.count >= 2 else { return }
        let path = CGMutablePath()
        path.move(to: pt(points[0].0, points[0].1))
        for p in points.dropFirst() {
            path.addLine(to: pt(p.0, p.1))
        }
        if closed { path.closeSubpath() }
        context.addPath(path)
        context.strokePath()
    }

    func drawPolygonShape(_ points: [(Double, Double)], filled: Bool) {
        setAntialias(true)
        if filled {
            prepareFill(alpha: 1.0)
            fillPolygon(points)
        } else {
            prepareStroke(alpha: 1.0)
            strokePolyline(points, closed: true)
        }
    }

    func fillCircle(cx: Double, cy: Double, radius: Double) {
        let p = pt(cx - radius, cy + radius)
        let d = CGFloat(radius * 2.0) / scale
        context.fillEllipse(in: CGRect(x: p.x, y: p.y, width: d, height: d))
    }

    func strokeCircle(cx: Double, cy: Double, radius: Double) {
        let p = pt(cx - radius, cy + radius)
        let d = CGFloat(radius * 2.0) / scale
        context.strokeEllipse(in: CGRect(x: p.x, y: p.y, width: d, height: d))
    }

    func strokeArc(cx: Double, cy: Double, radius: Double, startAngle: CGFloat, endAngle: CGFloat) {
        let center = pt(cx, cy)
        context.addArc(center: center, radius: CGFloat(radius) / scale, startAngle: startAngle, endAngle: endAngle, clockwise: false)
        context.strokePath()
    }

    func fillSemicircle(cx: Double, cy: Double, radius: Double, startAngle: CGFloat, endAngle: CGFloat) {
        fillSector(cx: cx, cy: cy, radius: radius, startAngle: startAngle, endAngle: endAngle)
    }

    func fillSector(cx: Double, cy: Double, radius: Double, startAngle: CGFloat, endAngle: CGFloat) {
        let center = pt(cx, cy)
        let path = CGMutablePath()
        path.move(to: center)
        path.addArc(center: center, radius: CGFloat(radius) / scale, startAngle: startAngle, endAngle: endAngle, clockwise: false)
        path.closeSubpath()
        context.addPath(path)
        context.fillPath()
    }

    func fillRoundedCap(leftFlush: Bool) {
        let W = Double(widthPx)
        let H = Double(heightPx)
        let k = 0.5522847498
        let path = CGMutablePath()
        if leftFlush {
            path.move(to: pt(0, 0))
            path.addCurve(to: pt(W, H * 0.5), control1: pt(W * k, 0), control2: pt(W, H * 0.5 * (1.0 - k)))
            path.addCurve(to: pt(0, H), control1: pt(W, H * 0.5 * (1.0 + k)), control2: pt(W * k, H))
        } else {
            path.move(to: pt(W, 0))
            path.addCurve(to: pt(0, H * 0.5), control1: pt(W * (1.0 - k), 0), control2: pt(0, H * 0.5 * (1.0 - k)))
            path.addCurve(to: pt(W, H), control1: pt(0, H * 0.5 * (1.0 + k)), control2: pt(W * (1.0 - k), H))
        }
        path.closeSubpath()
        context.addPath(path)
        context.fillPath()
    }

    func strokeRoundedCap(leftFlush: Bool) {
        let W = Double(widthPx)
        let H = Double(heightPx)
        let k = 0.5522847498
        let inset = Double(strokePx) * 0.5
        let path = CGMutablePath()
        if leftFlush {
            let maxX = max(inset, W - inset)
            path.move(to: pt(0, inset))
            path.addCurve(to: pt(maxX, H * 0.5), control1: pt(maxX * k, inset), control2: pt(maxX, H * 0.5 * (1.0 - k)))
            path.addCurve(to: pt(0, H - inset), control1: pt(maxX, H * 0.5 * (1.0 + k)), control2: pt(maxX * k, H - inset))
        } else {
            let minX = min(W - inset, inset)
            path.move(to: pt(W, inset))
            path.addCurve(to: pt(minX, H * 0.5), control1: pt(W - (W - minX) * k, inset), control2: pt(minX, H * 0.5 * (1.0 - k)))
            path.addCurve(to: pt(W, H - inset), control1: pt(minX, H * 0.5 * (1.0 + k)), control2: pt(W - (W - minX) * k, H - inset))
        }
        context.addPath(path)
        context.strokePath()
    }

    func fillInverseRoundedCap(leftFlush: Bool) {
        let W = Double(widthPx)
        let H = Double(heightPx)
        let path = CGMutablePath()
        path.addRect(CGRect(x: origin.x, y: origin.y, width: cellSize.width, height: cellSize.height))
        let k = 0.5522847498
        if leftFlush {
            path.move(to: pt(0, 0))
            path.addCurve(to: pt(W, H * 0.5), control1: pt(W * k, 0), control2: pt(W, H * 0.5 * (1.0 - k)))
            path.addCurve(to: pt(0, H), control1: pt(W, H * 0.5 * (1.0 + k)), control2: pt(W * k, H))
        } else {
            path.move(to: pt(W, 0))
            path.addCurve(to: pt(0, H * 0.5), control1: pt(W * (1.0 - k), 0), control2: pt(0, H * 0.5 * (1.0 - k)))
            path.addCurve(to: pt(W, H), control1: pt(0, H * 0.5 * (1.0 + k)), control2: pt(W * (1.0 - k), H))
        }
        path.closeSubpath()
        context.addPath(path)
        context.fillPath(using: .evenOdd)
    }
}
#endif
