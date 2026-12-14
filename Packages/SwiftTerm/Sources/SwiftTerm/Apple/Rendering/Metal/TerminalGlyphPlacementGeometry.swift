#if canImport(Metal)
import Foundation
import simd

/// Pure coordinate/bearing/DEC-scale/clipping geometry math for resolving a `TerminalPreparedGlyph`
/// against a `TerminalResolvedGlyph` atlas entry.
enum TerminalGlyphPlacementGeometry {
    static func compute(
        for glyph: TerminalPreparedGlyph,
        resolved: TerminalResolvedGlyph,
        cellHeightPx: Float
    ) -> (x0: Float, y0: Float, x1: Float, y1: Float, u0: Float, v0: Float, u1: Float, v1: Float)? {
        var rx0: Float
        var ry0: Float
        var rx1: Float
        var ry1: Float

        if resolved.isProcedural {
            let w = glyph.explicitWidth > 0 ? glyph.explicitWidth : Float(resolved.width)
            let h = glyph.explicitHeight > 0 ? glyph.explicitHeight : Float(resolved.height)
            rx0 = glyph.originX; ry0 = glyph.originY
            rx1 = rx0 + w; ry1 = ry0 + h
        } else if let fitBox = glyph.fitBox,
                  (fitBox.maxX - fitBox.minX) > 0, (fitBox.maxY - fitBox.minY) > 0,
                  resolved.width > 0, resolved.height > 0,
                  (Float(resolved.width) > (fitBox.maxX - fitBox.minX) * 1.02
                    || Float(resolved.height) > (fitBox.maxY - fitBox.minY) * 1.02) {
            let boxW = fitBox.maxX - fitBox.minX
            let boxH = fitBox.maxY - fitBox.minY
            let fit = min(boxW / Float(resolved.width), boxH / Float(resolved.height))
            let fittedW = Float(resolved.width) * fit
            let fittedH = Float(resolved.height) * fit
            rx0 = fitBox.minX + (boxW - fittedW) * 0.5
            let rawY = glyph.originY + resolved.bearingY * fit
            ry0 = min(max(fitBox.minY, rawY), max(fitBox.minY, fitBox.maxY - fittedH))
            rx1 = rx0 + fittedW; ry1 = ry0 + fittedH
        } else {
            let qx = MetalColorSpace.quantizePixelOrigin(glyph.originX, allowSubpixel: glyph.allowSubpixel)
            let qy = MetalColorSpace.quantizePixelOrigin(glyph.originY, allowSubpixel: glyph.allowSubpixel)
            rx0 = qx + resolved.bearingX; ry0 = qy + resolved.bearingY
            rx1 = rx0 + Float(resolved.width); ry1 = ry0 + Float(resolved.height)
        }

        switch glyph.renderMode {
        case .single:
            break
        case .doubleWidth:
            rx0 *= 2; rx1 *= 2
        case .doubledTop:
            rx0 *= 2; rx1 *= 2
            ry0 = cellHeightPx + (ry0 - cellHeightPx) * 2
            ry1 = cellHeightPx + (ry1 - cellHeightPx) * 2
        case .doubledDown:
            rx0 *= 2; rx1 *= 2; ry0 *= 2; ry1 *= 2
        }

        let xMin = min(rx0, rx1), xMax = max(rx0, rx1)
        let yMin = min(ry0, ry1), yMax = max(ry0, ry1)
        let uvOrigin = resolved.uvOrigin, uvSize = resolved.uvSize
        let u0 = uvOrigin.x, v0 = uvOrigin.y
        let u1 = uvOrigin.x + uvSize.x, v1 = uvOrigin.y + uvSize.y

        guard let clip = glyph.clip else {
            guard xMax > xMin, yMax > yMin else { return nil }
            return (xMin, yMin, xMax, yMax, u0, v0, u1, v1)
        }
        let width = xMax - xMin, height = yMax - yMin
        guard width > 0, height > 0 else { return nil }
        let cx0 = max(xMin, clip.minX), cy0 = max(yMin, clip.minY)
        let cx1 = min(xMax, clip.maxX), cy1 = min(yMax, clip.maxY)
        guard cx1 > cx0, cy1 > cy0 else { return nil }
        let du = u1 - u0, dv = v1 - v0
        return (
            cx0, cy0, cx1, cy1,
            u0 + ((cx0 - xMin) / width) * du, v0 + ((cy0 - yMin) / height) * dv,
            u0 + ((cx1 - xMin) / width) * du, v0 + ((cy1 - yMin) / height) * dv
        )
    }
}
#endif
