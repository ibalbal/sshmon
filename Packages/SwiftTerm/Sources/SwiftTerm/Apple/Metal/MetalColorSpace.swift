//
//  MetalColorSpace.swift
//  SwiftTerm
//
//  Physically accurate IEC 61966-2-1 sRGB <-> linear color conversions, Rec. 709 relative
//  luminance, and Ghostty/Kitty-style luminance-aware stem weight correction.
//

import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif
#if canImport(Metal)
import Metal
#endif
#if canImport(simd)
import simd
#endif
#if os(macOS)
import AppKit
import os
#endif

#if canImport(simd)
enum MetalColorSpace {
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

    /// Converts an immutable 16-bit sRGB `TerminalFrameColor` into straight linear-light RGBA.
    @inline(__always)
    static func linearSIMD(from color: TerminalFrameColor, alpha: Float = 1.0) -> SIMD4<Float> {
        SIMD4<Float>(
            srgbToLinear(color.redUnit),
            srgbToLinear(color.greenUnit),
            srgbToLinear(color.blueUnit),
            min(1.0, max(0.0, alpha))
        )
    }

    /// Converts an immutable 16-bit sRGB `TerminalFrameColor` into a `TerminalLinearColor`.
    @inline(__always)
    static func linearColor(from color: TerminalFrameColor, alpha: Float = 1.0) -> TerminalLinearColor {
        TerminalLinearColor(
            r: srgbToLinear(color.redUnit),
            g: srgbToLinear(color.greenUnit),
            b: srgbToLinear(color.blueUnit),
            a: min(1.0, max(0.0, alpha))
        )
    }

    /// Rec. 709 / sRGB relative luminance `Y` in linear light (`0...1`).
    @inline(__always)
    static func relativeLuminance(_ linearRGB: SIMD4<Float>) -> Float {
        let y = 0.2126 * linearRGB.x + 0.7152 * linearRGB.y + 0.0722 * linearRGB.z
        return min(1.0, max(0.0, y))
    }

    /// Rec. 709 / sRGB relative luminance `Y` in linear light (`0...1`).
    @inline(__always)
    static func relativeLuminance(_ color: TerminalLinearColor) -> Float {
        color.relativeLuminance
    }

    /// WCAG 2.1 contrast ratio `(L1 + 0.05) / (L2 + 0.05)` in `[1.0, 21.0]`.
    @inline(__always)
    static func contrastRatio(_ lhs: TerminalLinearColor, _ rhs: TerminalLinearColor) -> Float {
        let l1 = max(lhs.relativeLuminance, rhs.relativeLuminance)
        let l2 = min(lhs.relativeLuminance, rhs.relativeLuminance)
        return (l1 + 0.05) / (l2 + 0.05)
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

    /// Straight-alpha Source-Over compositing in linear space (`src` over `dst`).
    @inline(__always)
    static func compositeLinearOver(src: TerminalLinearColor, dst: TerminalLinearColor) -> TerminalLinearColor {
        TerminalLinearColor(simd: compositeLinearOver(src: src.simd, dst: dst.simd))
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
    static func quantizePixelOrigin(_ coordinatePx: Double, allowSubpixel: Bool = false) -> Double {
        allowSubpixel ? coordinatePx : coordinatePx.rounded()
    }

    @inline(__always)
    static func quantizePixelOrigin(_ coordinatePx: Float, allowSubpixel: Bool = false) -> Float {
        allowSubpixel ? coordinatePx : coordinatePx.rounded()
    }

    #if canImport(CoreGraphics)
    @inline(__always)
    static func quantizePixelOrigin(_ coordinatePx: CGFloat, allowSubpixel: Bool = false) -> CGFloat {
        allowSubpixel ? coordinatePx : coordinatePx.rounded()
    }
    #endif

    #if canImport(Metal)
    /// Computes linear-space `MTLClearColor` matching `TerminalLinearColor` for `.bgra8Unorm_srgb` targets.
    static func linearClearColor(from color: TerminalLinearColor, clearsDefaultBackground: Bool) -> MTLClearColor {
        if clearsDefaultBackground {
            return MTLClearColorMake(0, 0, 0, 0)
        }
        return MTLClearColorMake(Double(color.r), Double(color.g), Double(color.b), Double(color.a))
    }
    #endif
}

#if os(macOS)
extension MetalColorSpace {
    private final class LegacyColorCacheBox: @unchecked Sendable {
        let lock = OSAllocatedUnfairLock(initialState: ())
        var storage: [TTColor: SIMD4<Float>] = [:]
    }

    private static let legacyColorCache = LegacyColorCacheBox()
    static let maxLinearColorCacheEntries = 512

    static var linearColorCacheCountForTesting: Int {
        legacyColorCache.lock.withLock { _ in legacyColorCache.storage.count }
    }

    static func resetLinearColorCacheForTesting() {
        legacyColorCache.lock.withLock { _ in legacyColorCache.storage.removeAll(keepingCapacity: false) }
    }

    /// Converts an AppKit `NSColor` to straight linear-space RGBA (`SIMD4<Float>`) for `.bgra8Unorm_srgb` rendering.
    /// Preserved for legacy macOS `MetalTerminalRenderer` and existing unit tests.
    static func linearSIMD(from color: TTColor) -> SIMD4<Float> {
        let isCacheable = color.type == .componentBased
        if isCacheable {
            let cached = legacyColorCache.lock.withLock { _ in legacyColorCache.storage[color] }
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
            legacyColorCache.lock.withLock { _ in
                if legacyColorCache.storage.count >= maxLinearColorCacheEntries {
                    legacyColorCache.storage.removeAll(keepingCapacity: true)
                }
                legacyColorCache.storage[color] = result
            }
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
}
#endif
#endif
