//
//  ProceduralGeometricAndSextantRenderer.swift
//  SwiftTerm
//
//  Pixel-snapped procedural Geometric Shapes (U+25A0...U+25FF) and Legacy Computing
//  Sextants & Smooth Mosaics (U+1FB00...U+1FBFF) for CoreGraphics and Metal.
//

#if os(macOS) || os(iOS) || os(visionOS)
import CoreGraphics
import Foundation

extension ProceduralGlyphRenderer {
    // MARK: - Legacy Computing Sextants & Mosaics (U+1FB00...U+1FBFF)

    static func supportsLegacyComputing(_ cp: UInt32) -> Bool {
        switch cp {
        case 0x1FB00...0x1FB3B, // 60 block sextants (2x3)
             0x1FB3C...0x1FB6F, // Smooth mosaic diagonal/corner wedges & inverted triangles
             0x1FB70...0x1FB8B, // Vertical & horizontal 1/8th stripes and edge bars
             0x1FB8C...0x1FB9F: // Medium-shade halves & diagonal checker triangles
            return true
        default:
            return false
        }
    }

    static func drawLegacyComputing(codePoint cp: UInt32, on canvas: ProceduralCellCanvas) -> Bool {
        let W = Double(canvas.widthPx)
        let H = Double(canvas.heightPx)

        if (0x1FB00...0x1FB3B).contains(cp) {
            let index = Int(cp - 0x1FB00)
            var mask = index + 1
            if mask >= 21 { mask += 1 } // skip 0b010101 (U+258C)
            if mask >= 42 { mask += 1 } // skip 0b101010 (U+2590)

            canvas.setAntialias(false)
            canvas.prepareFill(alpha: 1.0)
            let midX = gridEdgePx(1, divisions: 2, totalPx: canvas.widthPx)
            for row in 0..<3 {
                let y0 = gridEdgePx(row, divisions: 3, totalPx: canvas.heightPx)
                let y1 = gridEdgePx(row + 1, divisions: 3, totalPx: canvas.heightPx)
                let leftOn = (mask & (1 << (row * 2))) != 0
                let rightOn = (mask & (1 << (row * 2 + 1))) != 0
                if leftOn && rightOn {
                    canvas.fillPixelBox(x0: 0, y0: y0, x1: canvas.widthPx, y1: y1)
                } else if leftOn {
                    canvas.fillPixelBox(x0: 0, y0: y0, x1: midX, y1: y1)
                } else if rightOn {
                    canvas.fillPixelBox(x0: midX, y0: y0, x1: canvas.widthPx, y1: y1)
                }
            }
            return true
        }

        if (0x1FB70...0x1FB75).contains(cp) {
            let idx = Int(cp - 0x1FB70) + 1
            canvas.setAntialias(false); canvas.prepareFill(alpha: 1.0)
            let x0 = gridEdgePx(idx, divisions: 8, totalPx: canvas.widthPx)
            let x1 = max(x0 + 1, gridEdgePx(idx + 1, divisions: 8, totalPx: canvas.widthPx))
            canvas.fillPixelBox(x0: x0, y0: 0, x1: min(canvas.widthPx, x1), y1: canvas.heightPx)
            return true
        }

        if (0x1FB76...0x1FB7B).contains(cp) {
            let idx = Int(cp - 0x1FB76) + 1
            canvas.setAntialias(false); canvas.prepareFill(alpha: 1.0)
            let y0 = gridEdgePx(idx, divisions: 8, totalPx: canvas.heightPx)
            let y1 = max(y0 + 1, gridEdgePx(idx + 1, divisions: 8, totalPx: canvas.heightPx))
            canvas.fillPixelBox(x0: 0, y0: y0, x1: canvas.widthPx, y1: min(canvas.heightPx, y1))
            return true
        }

        if (0x1FB7C...0x1FB8B).contains(cp) {
            canvas.setAntialias(false); canvas.prepareFill(alpha: 1.0)
            let xL = max(1, gridEdgePx(1, divisions: 8, totalPx: canvas.widthPx))
            let xR = min(canvas.widthPx - 1, gridEdgePx(7, divisions: 8, totalPx: canvas.widthPx))
            let yT = max(1, gridEdgePx(1, divisions: 8, totalPx: canvas.heightPx))
            let yB = min(canvas.heightPx - 1, gridEdgePx(7, divisions: 8, totalPx: canvas.heightPx))
            switch cp {
            case 0x1FB7C:
                canvas.fillPixelBox(x0: 0, y0: 0, x1: xL, y1: canvas.heightPx)
                canvas.fillPixelBox(x0: 0, y0: yB, x1: canvas.widthPx, y1: canvas.heightPx)
            case 0x1FB7D:
                canvas.fillPixelBox(x0: 0, y0: 0, x1: xL, y1: canvas.heightPx)
                canvas.fillPixelBox(x0: 0, y0: 0, x1: canvas.widthPx, y1: yT)
            case 0x1FB7E:
                canvas.fillPixelBox(x0: xR, y0: 0, x1: canvas.widthPx, y1: canvas.heightPx)
                canvas.fillPixelBox(x0: 0, y0: 0, x1: canvas.widthPx, y1: yT)
            case 0x1FB7F:
                canvas.fillPixelBox(x0: xR, y0: 0, x1: canvas.widthPx, y1: canvas.heightPx)
                canvas.fillPixelBox(x0: 0, y0: yB, x1: canvas.widthPx, y1: canvas.heightPx)
            case 0x1FB80:
                canvas.fillPixelBox(x0: 0, y0: 0, x1: canvas.widthPx, y1: yT)
                canvas.fillPixelBox(x0: 0, y0: yB, x1: canvas.widthPx, y1: canvas.heightPx)
            case 0x1FB81:
                for r in [0, 2, 4, 7] {
                    let y0 = gridEdgePx(r, divisions: 8, totalPx: canvas.heightPx)
                    canvas.fillPixelBox(x0: 0, y0: y0, x1: canvas.widthPx, y1: max(y0 + 1, gridEdgePx(r + 1, divisions: 8, totalPx: canvas.heightPx)))
                }
            case 0x1FB82...0x1FB86:
                let k = [0x1FB82: 2, 0x1FB83: 3, 0x1FB84: 5, 0x1FB85: 6, 0x1FB86: 7][cp] ?? 4
                canvas.fillPixelBox(x0: 0, y0: 0, x1: canvas.widthPx, y1: gridEdgePx(k, divisions: 8, totalPx: canvas.heightPx))
            default:
                let k = [0x1FB87: 2, 0x1FB88: 3, 0x1FB89: 5, 0x1FB8A: 6, 0x1FB8B: 7][cp] ?? 4
                canvas.fillPixelBox(x0: gridEdgePx(8 - k, divisions: 8, totalPx: canvas.widthPx), y0: 0, x1: canvas.widthPx, y1: canvas.heightPx)
            }
            return true
        }

        if (0x1FB8C...0x1FB9F).contains(cp) {
            let midX = gridEdgePx(1, divisions: 2, totalPx: canvas.widthPx)
            let midY = gridEdgePx(1, divisions: 2, totalPx: canvas.heightPx)
            switch cp {
            case 0x1FB8C: canvas.setAntialias(false); canvas.prepareFill(alpha: 0.5); canvas.fillPixelBox(x0: 0, y0: 0, x1: midX, y1: canvas.heightPx)
            case 0x1FB8D: canvas.setAntialias(false); canvas.prepareFill(alpha: 0.5); canvas.fillPixelBox(x0: midX, y0: 0, x1: canvas.widthPx, y1: canvas.heightPx)
            case 0x1FB8E: canvas.setAntialias(false); canvas.prepareFill(alpha: 0.5); canvas.fillPixelBox(x0: 0, y0: 0, x1: canvas.widthPx, y1: midY)
            case 0x1FB8F: canvas.setAntialias(false); canvas.prepareFill(alpha: 0.5); canvas.fillPixelBox(x0: 0, y0: midY, x1: canvas.widthPx, y1: canvas.heightPx)
            case 0x1FB91:
                canvas.setAntialias(false)
                canvas.prepareFill(alpha: 1.0); canvas.fillPixelBox(x0: 0, y0: 0, x1: canvas.widthPx, y1: midY)
                canvas.prepareFill(alpha: 0.5); canvas.fillPixelBox(x0: 0, y0: midY, x1: canvas.widthPx, y1: canvas.heightPx)
            case 0x1FB92:
                canvas.setAntialias(false)
                canvas.prepareFill(alpha: 0.5); canvas.fillPixelBox(x0: 0, y0: 0, x1: canvas.widthPx, y1: midY)
                canvas.prepareFill(alpha: 1.0); canvas.fillPixelBox(x0: 0, y0: midY, x1: canvas.widthPx, y1: canvas.heightPx)
            case 0x1FB94:
                canvas.setAntialias(false)
                canvas.prepareFill(alpha: 0.5); canvas.fillPixelBox(x0: 0, y0: 0, x1: midX, y1: canvas.heightPx)
                canvas.prepareFill(alpha: 1.0); canvas.fillPixelBox(x0: midX, y0: 0, x1: canvas.widthPx, y1: canvas.heightPx)
            case 0x1FB9A:
                canvas.setAntialias(true); canvas.prepareFill(alpha: 1.0)
                canvas.fillPolygon([(0, 0), (W, 0), (W * 0.5, H * 0.5)])
                canvas.fillPolygon([(0, H), (W, H), (W * 0.5, H * 0.5)])
            case 0x1FB9B:
                canvas.setAntialias(true); canvas.prepareFill(alpha: 1.0)
                canvas.fillPolygon([(0, 0), (0, H), (W * 0.5, H * 0.5)])
                canvas.fillPolygon([(W, 0), (W, H), (W * 0.5, H * 0.5)])
            case 0x1FB9C...0x1FB9F:
                canvas.setAntialias(true); canvas.prepareFill(alpha: 0.5)
                let tris: [UInt32: [(Double, Double)]] = [
                    0x1FB9C: [(0, 0), (W, 0), (0, H)],
                    0x1FB9D: [(0, 0), (W, 0), (W, H)],
                    0x1FB9E: [(W, 0), (W, H), (0, H)],
                    0x1FB9F: [(0, 0), (W, H), (0, H)],
                ]
                if let pts = tris[cp] { canvas.fillPolygon(pts) }
            default:
                canvas.setAntialias(false); canvas.prepareFill(alpha: 0.5)
                canvas.fillPixelBox(x0: 0, y0: 0, x1: canvas.widthPx, y1: canvas.heightPx)
            }
            return true
        }

        if (0x1FB3C...0x1FB6F).contains(cp) {
            canvas.setAntialias(true); canvas.prepareFill(alpha: 1.0)
            switch cp {
            case 0x1FB6C: canvas.fillPolygon([(0, 0), (W * 0.5, H * 0.5), (0, H)])
            case 0x1FB6D: canvas.fillPolygon([(0, 0), (W, 0), (W * 0.5, H * 0.5)])
            case 0x1FB6E: canvas.fillPolygon([(W, 0), (W, H), (W * 0.5, H * 0.5)])
            case 0x1FB6F: canvas.fillPolygon([(0, H), (W, H), (W * 0.5, H * 0.5)])
            default:
                let offset = max(0, Int(cp - 0x1FB3C))
                let quadrant = (offset / 11) % 4
                let step = offset % 11
                let fracA = Double((step % 3) + 1) / 3.0
                let fracB = Double((step / 3) + 1) / 4.0
                switch quadrant {
                case 0: canvas.fillPolygon([(0, H * (1.0 - fracA)), (W * fracB, H), (0, H)])
                case 1: canvas.fillPolygon([(W, H * (1.0 - fracA)), (W * (1.0 - fracB), H), (W, H)])
                case 2: canvas.fillPolygon([(0, 0), (W * fracB, 0), (0, H * fracA)])
                default: canvas.fillPolygon([(W * (1.0 - fracB), 0), (W, 0), (W, H * fracA)])
                }
            }
            return true
        }
        return false
    }

    // MARK: - Geometric Shapes (U+25A0...U+25FF)

    static func supportsGeometricShape(_ cp: UInt32) -> Bool {
        (0x25A0...0x25FF).contains(cp)
    }

    static func drawGeometricShape(codePoint cp: UInt32, on canvas: ProceduralCellCanvas) -> Bool {
        let W = Double(canvas.widthPx)
        let H = Double(canvas.heightPx)
        let side = min(W, H) * 0.76
        let smallSide = min(W, H) * 0.46
        let cx = W * 0.5, cy = H * 0.5

        switch cp {
        case 0x25A0, 0x25FC, 0x25FE:
            canvas.fillCenteredBox(size: (cp == 0x25FE) ? min(W, H) * 0.58 : side, filled: true)
        case 0x25A1, 0x25A2, 0x25FB, 0x25FD:
            canvas.fillCenteredBox(size: (cp == 0x25FD) ? min(W, H) * 0.58 : side, filled: false)
        case 0x25A3:
            canvas.fillCenteredBox(size: side, filled: false)
            canvas.fillCenteredBox(size: smallSide, filled: true)
        case 0x25A4...0x25A9:
            canvas.fillCenteredBox(size: side, filled: false)
            canvas.setAntialias(false); canvas.prepareFill(alpha: 0.45)
            let ix = Int(((W - side) * 0.5).rounded()), iy = Int(((H - side) * 0.5).rounded())
            canvas.fillPixelBox(x0: ix, y0: iy, x1: canvas.widthPx - ix, y1: canvas.heightPx - iy)
        case 0x25AA, 0x25AB:
            canvas.fillCenteredBox(size: smallSide, filled: cp == 0x25AA)
        case 0x25AC, 0x25AD:
            canvas.drawCenteredRect(w: W * 0.84, h: side * 0.52, filled: cp == 0x25AC)
        case 0x25AE, 0x25AF:
            canvas.drawCenteredRect(w: side * 0.54, h: H * 0.78, filled: cp == 0x25AE)
        case 0x25B0, 0x25B1:
            let h = side * 0.56
            canvas.drawPolygonShape([(W * 0.24, cy - h * 0.5), (W * 0.90, cy - h * 0.5), (W * 0.76, cy + h * 0.5), (W * 0.10, cy + h * 0.5)], filled: cp == 0x25B0)
        case 0x25B2...0x25B5:
            let s = (cp >= 0x25B4) ? smallSide : side
            canvas.drawPolygonShape([(cx, cy - s * 0.52), (cx + s * 0.54, cy + s * 0.48), (cx - s * 0.54, cy + s * 0.48)], filled: cp == 0x25B2 || cp == 0x25B4)
        case 0x25B6...0x25BB:
            let s = (cp == 0x25B8 || cp == 0x25B9) ? smallSide : side
            let wf = (cp >= 0x25BA) ? 0.62 : 0.52
            canvas.drawPolygonShape([(cx - s * wf, cy - s * 0.52), (cx + s * wf, cy), (cx - s * wf, cy + s * 0.52)], filled: cp % 2 == 0)
        case 0x25BC...0x25BF:
            let s = (cp >= 0x25BE) ? smallSide : side
            canvas.drawPolygonShape([(cx - s * 0.54, cy - s * 0.48), (cx + s * 0.54, cy - s * 0.48), (cx, cy + s * 0.52)], filled: cp == 0x25BC || cp == 0x25BE)
        case 0x25C0...0x25C5:
            let s = (cp == 0x25C2 || cp == 0x25C3) ? smallSide : side
            let wf = (cp >= 0x25C4) ? 0.62 : 0.52
            canvas.drawPolygonShape([(cx + s * wf, cy - s * 0.52), (cx - s * wf, cy), (cx + s * wf, cy + s * 0.52)], filled: cp % 2 == 0)
        case 0x25C6, 0x25C7, 0x25CA:
            let rx = (cp == 0x25CA) ? side * 0.40 : side * 0.52, ry = side * 0.54
            canvas.drawPolygonShape([(cx, cy - ry), (cx + rx, cy), (cx, cy + ry), (cx - rx, cy)], filled: cp == 0x25C6)
        case 0x25C8:
            canvas.drawPolygonShape([(cx, cy - side * 0.54), (cx + side * 0.52, cy), (cx, cy + side * 0.54), (cx - side * 0.52, cy)], filled: false)
            canvas.drawPolygonShape([(cx, cy - smallSide * 0.48), (cx + smallSide * 0.46, cy), (cx, cy + smallSide * 0.48), (cx - smallSide * 0.46, cy)], filled: true)
        case 0x25CB, 0x25CC, 0x25CD:
            canvas.setAntialias(true); canvas.prepareStroke(alpha: 1.0)
            canvas.strokeCircle(cx: cx, cy: cy, radius: side * 0.46)
        case 0x25CE, 0x25C9:
            canvas.setAntialias(true); canvas.prepareStroke(alpha: 1.0); canvas.prepareFill(alpha: 1.0)
            canvas.strokeCircle(cx: cx, cy: cy, radius: side * 0.46)
            if cp == 0x25C9 { canvas.fillCircle(cx: cx, cy: cy, radius: side * 0.24) }
            else { canvas.strokeCircle(cx: cx, cy: cy, radius: side * 0.22) }
        case 0x25CF:
            canvas.setAntialias(true); canvas.prepareFill(alpha: 1.0)
            canvas.fillCircle(cx: cx, cy: cy, radius: side * 0.48)
        case 0x25D0...0x25D7:
            let r = side * 0.46
            canvas.setAntialias(true); canvas.prepareFill(alpha: 1.0); canvas.prepareStroke(alpha: 1.0)
            if cp <= 0x25D5 { canvas.strokeCircle(cx: cx, cy: cy, radius: r) }
            switch cp {
            case 0x25D0, 0x25D6: canvas.fillSemicircle(cx: cx, cy: cy, radius: r, startAngle: .pi * 0.5, endAngle: .pi * 1.5)
            case 0x25D1, 0x25D7: canvas.fillSemicircle(cx: cx, cy: cy, radius: r, startAngle: -.pi * 0.5, endAngle: .pi * 0.5)
            case 0x25D2: canvas.fillSemicircle(cx: cx, cy: cy, radius: r, startAngle: .pi, endAngle: .pi * 2.0)
            case 0x25D3: canvas.fillSemicircle(cx: cx, cy: cy, radius: r, startAngle: 0, endAngle: .pi)
            case 0x25D4: canvas.fillSector(cx: cx, cy: cy, radius: r, startAngle: 0, endAngle: .pi * 0.5)
            default: canvas.fillSector(cx: cx, cy: cy, radius: r, startAngle: 0, endAngle: .pi * 1.5)
            }
        case 0x25E2...0x25E5:
            canvas.setAntialias(true); canvas.prepareFill(alpha: 1.0)
            switch cp {
            case 0x25E2: canvas.fillPolygon([(W, 0), (W, H), (0, H)])
            case 0x25E3: canvas.fillPolygon([(0, 0), (W, H), (0, H)])
            case 0x25E4: canvas.fillPolygon([(0, 0), (W, 0), (0, H)])
            default:     canvas.fillPolygon([(0, 0), (W, 0), (W, H)])
            }
        case 0x25E6:
            canvas.setAntialias(true); canvas.prepareStroke(alpha: 1.0)
            canvas.strokeCircle(cx: cx, cy: cy, radius: smallSide * 0.42)
        default:
            if cp == 0x25FF {
                canvas.drawPolygonShape([(W * 0.15, H * 0.80), (W * 0.85, H * 0.25), (W * 0.85, H * 0.80)], filled: false)
            } else {
                canvas.fillCenteredBox(size: smallSide, filled: cp == 0x25D8 || cp == 0x25D9)
            }
        }
        return true
    }
}
#endif
