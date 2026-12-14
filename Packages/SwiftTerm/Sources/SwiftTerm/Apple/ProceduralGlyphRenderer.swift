//
//  ProceduralGlyphRenderer.swift
//  SwiftTerm
//
//  Pixel-snapped procedural renderer entry point, Powerline (U+E0A0...U+E0D7),
//  and Braille Patterns (U+2800...U+28FF) for CoreGraphics and Metal.
//

#if os(macOS) || os(iOS) || os(visionOS)
import CoreGraphics
import Foundation
#if os(iOS) || os(visionOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

enum ProceduralGlyphRenderer {
    private static let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private static let whiteCGColor = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)

    /// Returns `true` if `codePoint` is rendered procedurally (Powerline, Braille, Geometric Shapes, Sextants/Mosaics).
    static func supports(codePoint: UInt32) -> Bool {
        switch codePoint {
        case 0x2800...0x28FF:
            return true
        case 0x25A0...0x25FF:
            return supportsGeometricShape(codePoint)
        case 0xE0A0...0xE0A3, 0xE0B0...0xE0D7:
            return supportsPowerline(codePoint)
        case 0x1FB00...0x1FBFF:
            return supportsLegacyComputing(codePoint)
        default:
            return false
        }
    }

    /// Returns `true` if `codePoint` is handled by any procedural renderer (Box Drawing, Block Elements,
    /// Powerline, Braille, Geometric Shapes, or Legacy Computing Sextants/Mosaics).
    static func supportsAnyProcedural(codePoint: UInt32) -> Bool {
        BoxDrawingRenderer.supports(codePoint: codePoint)
            || BlockElementRenderer.supports(codePoint: codePoint)
            || supports(codePoint: codePoint)
    }

    /// Draws `codePoint` into `context` inside `(cellOrigin, cellSize)` where `cellOrigin` is bottom-left in points.
    @discardableResult
    static func draw(
        codePoint: UInt32,
        in context: CGContext,
        cellOrigin: CGPoint,
        cellSize: CGSize,
        scale: CGFloat,
        color: TTColor,
        baseThicknessPx: Int
    ) -> Bool {
        draw(
            codePoint: codePoint,
            in: context,
            cellOrigin: cellOrigin,
            cellSize: cellSize,
            scale: scale,
            cgColor: color.cgColor,
            baseThicknessPx: baseThicknessPx
        )
    }

    /// Cross-platform `CGColor` entry point for Powerline, Braille, Geometric Shapes, and Legacy Computing symbols.
    @discardableResult
    static func draw(
        codePoint: UInt32,
        in context: CGContext,
        cellOrigin: CGPoint,
        cellSize: CGSize,
        scale: CGFloat,
        cgColor: CGColor,
        baseThicknessPx: Int
    ) -> Bool {
        guard supports(codePoint: codePoint) else { return false }
        let safeScale = max(1, scale)
        let widthPx = max(1, Int(round(cellSize.width * safeScale)))
        let heightPx = max(1, Int(round(cellSize.height * safeScale)))
        let minStrokePx = max(1, Int(round(safeScale)))
        let strokePx = max(minStrokePx, baseThicknessPx)

        let canvas = ProceduralCellCanvas(
            context: context,
            origin: cellOrigin,
            cellSize: cellSize,
            widthPx: widthPx,
            heightPx: heightPx,
            scale: safeScale,
            strokePx: strokePx,
            color: cgColor
        )

        switch codePoint {
        case 0x2800...0x28FF:
            drawBraille(mask: UInt8(codePoint - 0x2800), on: canvas)
            return true
        case 0x1FB00...0x1FBFF:
            return drawLegacyComputing(codePoint: codePoint, on: canvas)
        case 0xE0A0...0xE0D7:
            return drawPowerline(codePoint: codePoint, on: canvas)
        case 0x25A0...0x25FF:
            return drawGeometricShape(codePoint: codePoint, on: canvas)
        default:
            return false
        }
    }

    /// Unified cross-platform rasterizer for any procedural glyph (`BoxDrawing`, `BlockElement`,
    /// `Powerline`, `Braille`, `Geometric`, `LegacyComputing`) into premultiplied BGRA32 white mask bytes.
    static func rasterizeProceduralMask(
        codePoint: UInt32,
        cellWidthPx: Int,
        cellHeightPx: Int,
        scale: CGFloat,
        baseThicknessPx: Int,
        antiAlias: Bool
    ) -> [UInt8]? {
        guard cellWidthPx > 0, cellHeightPx > 0, supportsAnyProcedural(codePoint: codePoint) else {
            return nil
        }
        let safeScale = max(1, scale)
        let bytesPerPixel = 4
        var pixels = Array(repeating: UInt8(0), count: cellWidthPx * cellHeightPx * bytesPerPixel)
        let drew = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            guard let context = CGContext(
                data: base,
                width: cellWidthPx,
                height: cellHeightPx,
                bitsPerComponent: 8,
                bytesPerRow: cellWidthPx * bytesPerPixel,
                space: Self.sRGBColorSpace,
                bitmapInfo: bitmapInfo
            ) else {
                return false
            }

            let cellSize = CGSize(width: CGFloat(cellWidthPx) / safeScale, height: CGFloat(cellHeightPx) / safeScale)
            context.scaleBy(x: safeScale, y: safeScale)
            if BoxDrawingRenderer.supports(codePoint: codePoint) {
                context.setShouldAntialias(false)
                context.setAllowsAntialiasing(false)
                BoxDrawingRenderer.draw(
                    codePoint: codePoint,
                    in: context,
                    cellOrigin: .zero,
                    cellSize: cellSize,
                    scale: safeScale,
                    cgColor: Self.whiteCGColor,
                    baseThicknessPx: baseThicknessPx
                )
                return true
            }
            if BlockElementRenderer.supports(codePoint: codePoint) {
                return BlockElementRenderer.draw(
                    codePoint: codePoint,
                    in: context,
                    cellOrigin: .zero,
                    cellSize: cellSize,
                    scale: safeScale,
                    cgColor: Self.whiteCGColor,
                    antiAlias: antiAlias
                )
            }
            return draw(
                codePoint: codePoint,
                in: context,
                cellOrigin: .zero,
                cellSize: cellSize,
                scale: safeScale,
                cgColor: Self.whiteCGColor,
                baseThicknessPx: baseThicknessPx
            )
        }
        return drew ? pixels : nil
    }

    /// Monotonic integer grid partition `round(index * totalPx / divisions)` guaranteeing zero gaps and zero overlaps.
    @inline(__always)
    static func gridEdgePx(_ index: Int, divisions: Int, totalPx: Int) -> Int {
        guard divisions > 0 else { return 0 }
        if index <= 0 { return 0 }
        if index >= divisions { return totalPx }
        return Int((Double(index) * Double(totalPx) / Double(divisions)).rounded())
    }

    // MARK: - Braille (U+2800...U+28FF)

    private static let brailleDotCoords: [(col: Int, row: Int, bit: UInt8)] = [
        (0, 0, 0x01), (0, 1, 0x02), (0, 2, 0x04), (0, 3, 0x40),
        (1, 0, 0x08), (1, 1, 0x10), (1, 2, 0x20), (1, 3, 0x80),
    ]

    private static func drawBraille(mask: UInt8, on canvas: ProceduralCellCanvas) {
        guard mask != 0 else { return }
        canvas.setAntialias(false)
        canvas.prepareFill(alpha: 1.0)
        let colStep = Double(canvas.widthPx) / 2.0
        let rowStep = Double(canvas.heightPx) / 4.0
        let dotPx = max(1, min(max(1, canvas.widthPx / 2 - 1), max(1, Int((min(colStep, rowStep) * 0.52).rounded()))))

        for dot in brailleDotCoords where (mask & dot.bit) != 0 {
            let cx = (Double(dot.col) + 0.5) * colStep
            let cy = (Double(dot.row) + 0.5) * rowStep
            let x0 = max(0, min(canvas.widthPx - dotPx, Int((cx - Double(dotPx) * 0.5).rounded())))
            let y0 = max(0, min(canvas.heightPx - dotPx, Int((cy - Double(dotPx) * 0.5).rounded())))
            canvas.fillPixelBox(x0: x0, y0: y0, x1: x0 + dotPx, y1: y0 + dotPx)
        }
    }

    // MARK: - Powerline & Powerline Extra (U+E0A0...U+E0D7)

    static func supportsPowerline(_ cp: UInt32) -> Bool {
        switch cp {
        case 0xE0A0...0xE0A3,
             0xE0B0...0xE0C8,
             0xE0CA,
             0xE0CC...0xE0CE,
             0xE0D0...0xE0D2,
             0xE0D4,
             0xE0D6...0xE0D7:
            return true
        default:
            return false
        }
    }

    static func drawPowerline(codePoint cp: UInt32, on canvas: ProceduralCellCanvas) -> Bool {
        let W = Double(canvas.widthPx)
        let H = Double(canvas.heightPx)
        let midY = H * 0.5

        switch cp {
        case 0xE0A0:
            canvas.setAntialias(true)
            canvas.prepareStroke(alpha: 1.0)
            canvas.prepareFill(alpha: 1.0)
            let xLeft = W * 0.28, xRight = W * 0.72
            let yTop = H * 0.20, yMid = H * 0.44, yBot = H * 0.80
            let r = max(1.2, min(W, H) * 0.10)
            canvas.strokePolyline([(xLeft, yTop + r), (xLeft, yBot - r)])
            canvas.strokePolyline([(xRight, yMid - r * 0.5), (xRight, yMid + (yBot - yMid) * 0.35), (xLeft, yMid + (yBot - yMid) * 0.55)])
            canvas.fillCircle(cx: xLeft, cy: yTop, radius: r)
            canvas.fillCircle(cx: xLeft, cy: yBot, radius: r)
            canvas.fillCircle(cx: xRight, cy: yMid - r, radius: r)
            return true
        case 0xE0A1, 0xE0A3:
            canvas.setAntialias(true); canvas.prepareStroke(alpha: 1.0)
            canvas.strokePolyline([(W * 0.22, H * 0.20), (W * 0.22, H * 0.78), (W * 0.52, H * 0.78)])
            canvas.strokePolyline([(W * 0.58, H * 0.78), (W * 0.58, H * 0.36), (W * 0.84, H * 0.78), (W * 0.84, H * 0.36)])
            return true
        case 0xE0A2:
            canvas.setAntialias(true); canvas.prepareFill(alpha: 1.0); canvas.prepareStroke(alpha: 1.0)
            let bx0 = Int((W * 0.20).rounded()), bx1 = max(bx0 + 2, Int((W * 0.80).rounded()))
            let by0 = Int((H * 0.46).rounded()), by1 = max(by0 + 2, Int((H * 0.82).rounded()))
            canvas.fillPixelBox(x0: bx0, y0: by0, x1: bx1, y1: by1)
            canvas.strokeArc(cx: W * 0.5, cy: Double(by0), radius: Double(bx1 - bx0) * 0.30, startAngle: .pi, endAngle: 0)
            return true
        case 0xE0B0, 0xE0D6:
            canvas.setAntialias(true); canvas.prepareFill(alpha: 1.0)
            canvas.fillPolygon([(0, 0), (W, midY), (0, H)])
            return true
        case 0xE0B1:
            canvas.setAntialias(true); canvas.prepareStroke(alpha: 1.0)
            canvas.strokePolyline([(0, 0), (W, midY), (0, H)])
            return true
        case 0xE0B2, 0xE0D7:
            canvas.setAntialias(true); canvas.prepareFill(alpha: 1.0)
            canvas.fillPolygon([(W, 0), (0, midY), (W, H)])
            return true
        case 0xE0B3:
            canvas.setAntialias(true); canvas.prepareStroke(alpha: 1.0)
            canvas.strokePolyline([(W, 0), (0, midY), (W, H)])
            return true
        case 0xE0B4:
            canvas.setAntialias(true); canvas.prepareFill(alpha: 1.0)
            canvas.fillRoundedCap(leftFlush: true)
            return true
        case 0xE0B5:
            canvas.setAntialias(true); canvas.prepareStroke(alpha: 1.0)
            canvas.strokeRoundedCap(leftFlush: true)
            return true
        case 0xE0B6:
            canvas.setAntialias(true); canvas.prepareFill(alpha: 1.0)
            canvas.fillRoundedCap(leftFlush: false)
            return true
        case 0xE0B7:
            canvas.setAntialias(true); canvas.prepareStroke(alpha: 1.0)
            canvas.strokeRoundedCap(leftFlush: false)
            return true
        case 0xE0B8:
            canvas.setAntialias(true); canvas.prepareFill(alpha: 1.0)
            canvas.fillPolygon([(0, 0), (W, H), (0, H)])
            return true
        case 0xE0B9, 0xE0BF:
            canvas.setAntialias(true); canvas.prepareStroke(alpha: 1.0)
            canvas.strokePolyline([(0, 0), (W, H)])
            return true
        case 0xE0BA:
            canvas.setAntialias(true); canvas.prepareFill(alpha: 1.0)
            canvas.fillPolygon([(W, 0), (W, H), (0, H)])
            return true
        case 0xE0BB, 0xE0BD:
            canvas.setAntialias(true); canvas.prepareStroke(alpha: 1.0)
            canvas.strokePolyline([(0, H), (W, 0)])
            return true
        case 0xE0BC:
            canvas.setAntialias(true); canvas.prepareFill(alpha: 1.0)
            canvas.fillPolygon([(0, 0), (W, 0), (0, H)])
            return true
        case 0xE0BE:
            canvas.setAntialias(true); canvas.prepareFill(alpha: 1.0)
            canvas.fillPolygon([(0, 0), (W, 0), (W, H)])
            return true
        case 0xE0C0...0xE0C3:
            let isLeft = (cp == 0xE0C2 || cp == 0xE0C3)
            let isStroke = (cp == 0xE0C1 || cp == 0xE0C3)
            let xA = isLeft ? W : 0.0, dir = isLeft ? -1.0 : 1.0
            let pts: [(Double, Double)] = [
                (xA, 0), (xA + dir * W * 0.55, H * 0.16), (xA + dir * W * 0.25, H * 0.30),
                (xA + dir * W * 0.92, H * 0.50), (xA + dir * W * 0.32, H * 0.68), (xA + dir * W * 0.68, H * 0.84), (xA, H),
            ]
            canvas.setAntialias(true)
            if isStroke { canvas.prepareStroke(alpha: 1.0); canvas.strokePolyline(pts) }
            else { canvas.prepareFill(alpha: 1.0); canvas.fillPolygon(pts) }
            return true
        case 0xE0C4...0xE0C7:
            let isLeft = (cp == 0xE0C5 || cp == 0xE0C7)
            let rows = (cp == 0xE0C6 || cp == 0xE0C7) ? 4 : 8, cols = 4
            canvas.setAntialias(false); canvas.prepareFill(alpha: 1.0)
            for r in 0..<rows {
                let y0 = gridEdgePx(r, divisions: rows, totalPx: canvas.heightPx)
                let y1 = gridEdgePx(r + 1, divisions: rows, totalPx: canvas.heightPx)
                let threshold = cols - ((r + (r % 2)) % cols)
                for c in 0..<cols {
                    let active = ((c + r) % 2 == 0) ? (c < threshold) : (c + 1 < threshold)
                    guard active else { continue }
                    let mappedCol = isLeft ? (cols - 1 - c) : c
                    let x0 = gridEdgePx(mappedCol, divisions: cols, totalPx: canvas.widthPx)
                    let x1 = gridEdgePx(mappedCol + 1, divisions: cols, totalPx: canvas.widthPx)
                    canvas.fillPixelBox(x0: x0, y0: y0, x1: x1, y1: y1)
                }
            }
            return true
        case 0xE0C8, 0xE0CA:
            let isLeft = (cp == 0xE0CA)
            let xA = isLeft ? W : 0.0, dir = isLeft ? -1.0 : 1.0
            canvas.setAntialias(true); canvas.prepareFill(alpha: 1.0)
            canvas.fillPolygon([
                (xA, 0), (xA + dir * W * 0.85, H * 0.12), (xA + dir * W * 0.40, H * 0.34),
                (xA + dir * W * 1.00, H * 0.52), (xA + dir * W * 0.35, H * 0.74), (xA + dir * W * 0.75, H * 0.90), (xA, H),
            ])
            return true
        case 0xE0CC, 0xE0CD, 0xE0CE, 0xE0D0, 0xE0D1:
            canvas.setAntialias(true)
            if cp == 0xE0CD {
                canvas.prepareStroke(alpha: 1.0)
                canvas.strokePolyline([(0, 0), (W * 0.72, H * 0.25), (W * 0.72, H * 0.75), (0, H)])
            } else {
                canvas.prepareFill(alpha: 1.0)
                canvas.fillPolygon([(0, 0), (W * 0.75, H * 0.22), (W * 0.75, H * 0.78), (0, H)])
            }
            return true
        case 0xE0D2, 0xE0D4:
            canvas.setAntialias(true); canvas.prepareFill(alpha: 1.0)
            canvas.fillInverseRoundedCap(leftFlush: cp == 0xE0D2)
            return true
        default:
            return false
        }
    }
}
#endif
