//
//  MetalColorSpace.swift
//  SwiftTerm
//
//  Physically accurate IEC 61966-2-1 sRGB <-> linear color conversions, Rec. 709 relative
//  luminance, and Ghostty/Kitty-style luminance-aware stem weight correction.
//

#if os(macOS)
import Foundation
import CoreGraphics
import AppKit
import Metal
import simd

enum MetalColorSpace {
    private static let cacheLock = NSLock()
    private static var linearColorCache: [TTColor: SIMD4<Float>] = [:]
    static let maxLinearColorCacheEntries = 512

    static var linearColorCacheCountForTesting: Int {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return linearColorCache.count
    }

    static func resetLinearColorCacheForTesting() {
        cacheLock.lock()
        linearColorCache.removeAll(keepingCapacity: false)
        cacheLock.unlock()
    }

    /// Exact IEC 61966-2-1 sRGB component (`0...1`) to linear light (`0...1`).
    @inline(__always)
    static func srgbToLinear(_ srgb: Float) -> Float {
        let clamped = min(1.0, max(0.0, srgb))
        if clamped <= 0.04045 {
            return clamped / 12.92
        }
        return powf((clamped + 0.055) / 1.055, 2.4)
    }

    /// Exact IEC 61966-2-1 linear light (`0...1`) to sRGB component (`0...1`).
    @inline(__always)
    static func linearToSrgb(_ linear: Float) -> Float {
        let clamped = min(1.0, max(0.0, linear))
        if clamped <= 0.0031308 {
            return clamped * 12.92
        }
        return 1.055 * powf(clamped, 1.0 / 2.4) - 0.055
    }

    /// Converts an AppKit `NSColor` to straight linear-space RGBA (`SIMD4<Float>`) for `.bgra8Unorm_srgb` rendering.
    /// Memoizes immutable component-based colors (ANSI/256/truecolor/theme colors) in a bounded table so
    /// repeated styled runs skip `usingColorSpace(.sRGB)` and 3× `powf` conversions.
    static func linearSIMD(from color: TTColor) -> SIMD4<Float> {
        let isCacheable = color.type == .componentBased
        if isCacheable {
            cacheLock.lock()
            let cached = linearColorCache[color]
            cacheLock.unlock()
            if let cached {
                return cached
            }
        }
        let srgbColor: TTColor
        if isCacheable && color.colorSpace == .sRGB {
            srgbColor = color
        } else {
            srgbColor = color.usingColorSpace(.sRGB) ?? color.usingColorSpace(.deviceRGB) ?? color
        }
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 1
        srgbColor.getRed(&r, green: &g, blue: &b, alpha: &a)
        let result = SIMD4<Float>(
            srgbToLinear(Float(r)),
            srgbToLinear(Float(g)),
            srgbToLinear(Float(b)),
            min(1.0, max(0.0, Float(a)))
        )
        if isCacheable {
            cacheLock.lock()
            if linearColorCache.count >= maxLinearColorCacheEntries {
                linearColorCache.removeAll(keepingCapacity: true)
            }
            linearColorCache[color] = result
            cacheLock.unlock()
        }
        return result
    }

    /// Computes linear-space `MTLClearColor` matching `linearSIMD(from:)` for `.bgra8Unorm_srgb` targets.
    static func linearClearColor(from color: TTColor?, clearsDefaultBackground: Bool) -> MTLClearColor {
        if clearsDefaultBackground {
            return MTLClearColorMake(0, 0, 0, 0)
        }
        guard let color else {
            return MTLClearColorMake(0, 0, 0, 1)
        }
        let lin = linearSIMD(from: color)
        return MTLClearColorMake(Double(lin.x), Double(lin.y), Double(lin.z), Double(lin.w))
    }

    /// Rec. 709 / sRGB relative luminance `Y` in linear light (`0...1`).
    @inline(__always)
    static func relativeLuminance(_ linearRGB: SIMD4<Float>) -> Float {
        let y = 0.2126 * linearRGB.x + 0.7152 * linearRGB.y + 0.0722 * linearRGB.z
        return min(1.0, max(0.0, y))
    }

    /// Straight-alpha Source-Over compositing in linear space (`src` over `dst`).
    @inline(__always)
    static func compositeLinearOver(src: SIMD4<Float>, dst: SIMD4<Float>) -> SIMD4<Float> {
        let sa = min(1.0, max(0.0, src.w))
        let inv = 1.0 - sa
        return SIMD4<Float>(
            src.x * sa + dst.x * inv,
            src.y * sa + dst.y * inv,
            src.z * sa + dst.z * inv,
            sa + dst.w * inv
        )
    }

    /// CPU reference twin of `stem_corrected_linear_alpha` in `Shaders.metal`.
    /// Maps raw CoreText grayscale coverage (`0...1`) to the linear blend alpha that preserves
    /// crisp light-on-dark stem weight without linear blooming and prevents muddy dark-on-light text.
    static func stemCorrectedLinearAlpha(coverage: Float, fgLuminance: Float, bgLuminance: Float) -> Float {
        if coverage <= 0.0 { return 0.0 }
        if coverage >= 1.0 { return 1.0 }
        let fgLum = min(1.0, max(0.0, fgLuminance))
        let bgLum = min(1.0, max(0.0, bgLuminance))
        let contrast = fgLum - bgLum
        if abs(contrast) < 1e-4 {
            return coverage
        }
        let gamma: Float = contrast > 0.0 ? 1.75 : 1.45
        let invGamma: Float = 1.0 / gamma
        let pBg = powf(bgLum, invGamma)
        let pFg = powf(fgLum, invGamma)
        let pTarget = pBg + (pFg - pBg) * coverage
        let yTarget = powf(max(0.0, pTarget), gamma)
        return min(1.0, max(0.0, (yTarget - bgLum) / contrast))
    }

    /// Quantizes unscaled glyph origins to integer device pixels to prevent bilinear resampling blur,
    /// while preserving smooth fractional coordinates when subpixel/sub-row positioning is requested.
    @inline(__always)
    static func quantizePixelOrigin(_ coordinatePx: CGFloat, allowSubpixel: Bool = false) -> CGFloat {
        allowSubpixel ? coordinatePx : coordinatePx.rounded()
    }
}
#endif
