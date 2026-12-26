#if canImport(CoreText) && canImport(CoreGraphics)
import CoreGraphics
import CoreText

final class CoreTextGlyphRasterizer: Sendable {
    private static let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private static let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
    private static let whiteColor = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)

    init() {}

    func rasterize(font: CTFont, glyph: CGGlyph, scale: CGFloat) -> GlyphBitmap? {
        let safeScale = (scale.isFinite && scale > 0) ? scale : 1.0
        var glyphVar = glyph
        let rect = CTFontGetBoundingRectsForGlyphs(font, .default, &glyphVar, nil, 1)
        if rect.width <= 0 || rect.height <= 0 {
            return nil
        }

        let left = floor(rect.minX * safeScale) - 1
        let bottom = floor(rect.minY * safeScale) - 1
        let right = ceil(rect.maxX * safeScale) + 1
        let top = ceil(rect.maxY * safeScale) + 1
        let width = Int(right - left)
        let height = Int(top - bottom)
        if width <= 0 || height <= 0 {
            return nil
        }

        let bytesPerPixel = 4
        var pixels = Array(repeating: UInt8(0), count: width * height * bytesPerPixel)
        let drew = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else {
                return false
            }
            guard let context = CGContext(data: base,
                                          width: width,
                                          height: height,
                                          bitsPerComponent: 8,
                                          bytesPerRow: width * bytesPerPixel,
                                          space: Self.sRGBColorSpace,
                                          bitmapInfo: Self.bitmapInfo) else {
                return false
            }

            context.setAllowsAntialiasing(true)
            context.setShouldAntialias(true)
            context.setAllowsFontSubpixelPositioning(true)
            context.setShouldSubpixelPositionFonts(true)
            context.setAllowsFontSubpixelQuantization(true)
            context.setShouldSubpixelQuantizeFonts(true)
            // Disable legacy stem dilation; optical stem weight is controlled analytically
            // in linear space by `stem_corrected_linear_alpha` based on fg/bg luminance polarity.
            context.setAllowsFontSmoothing(false)
            context.setShouldSmoothFonts(false)

            context.setFillColor(Self.whiteColor)
            context.setStrokeColor(Self.whiteColor)

            // Unflipped bottom-origin CGContext: map glyph point p to device pixel p * s - (left, bottom).
            context.translateBy(x: -left, y: -bottom)
            context.scaleBy(x: safeScale, y: safeScale)
            var position = CGPoint.zero
            CTFontDrawGlyphs(font, &glyphVar, &position, 1, context)
            return true
        }
        if !drew {
            return nil
        }

        var isColor = false
        var idx = 0
        while idx < pixels.count {
            let b = pixels[idx]
            let g = pixels[idx + 1]
            let r = pixels[idx + 2]
            if r != g || g != b {
                isColor = true
                break
            }
            idx += 4
        }

        return GlyphBitmap(width: width,
                           height: height,
                           bearing: CGPoint(x: left, y: bottom),
                           pixels: pixels,
                           isColor: isColor)
    }
}
#endif
