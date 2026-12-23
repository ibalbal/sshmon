import Foundation
import simd

/// Pure cross-platform linear-space color resolver for `TerminalRowModel`.
///
/// Accessibility invariants (§5.2.1):
/// - `increasedContrast` enhances ONLY AirTTY-owned default theme foreground/background, selection,
///   search highlight, cursor (when not explicitly overridden by OSC 12), and link colors.
/// - ANSI 0..255 (`Attribute.Color.ansi256`), trueColor (`Attribute.Color.trueColor`), and explicit
///   OSC 10/11/12 colors from `TerminalFramePalette` are NEVER rewritten.
/// - `reduceTransparency` enforces opaque background alpha (`1.0`) and disables `clearsDefaultBackground`.
struct TerminalColorResolver: Sendable {
    struct ResolvedCellColors: Equatable, Sendable {
        let foreground: TerminalLinearColor
        let background: TerminalLinearColor
        let drawsBackgroundQuad: Bool
        let isInvisible: Bool
        let underlineColor: TerminalLinearColor?
    }

    let palette: TerminalFramePalette
    let appearance: TerminalAppearancePresentation
    let accessibility: TerminalAccessibilityPreferences
    let reverseVideo: Bool

    let effectiveClearsDefaultBackground: Bool
    let effectiveBackgroundOpacity: Float
    let effectiveDefaultForeground: TerminalLinearColor
    let effectiveDefaultBackground: TerminalLinearColor
    let clearColor: TerminalLinearColor
    let selectionColor: TerminalLinearColor
    let searchHighlightColor: TerminalLinearColor
    let currentSearchHighlightColor: TerminalLinearColor
    let currentSearchBorderColor: TerminalLinearColor
    let linkColor: TerminalLinearColor
    let accentColor: TerminalLinearColor
    let imeSelectedClauseColor: TerminalLinearColor
    let cursorColor: TerminalLinearColor
    let cursorTextColor: TerminalLinearColor

    init(
        palette: TerminalFramePalette,
        appearance: TerminalAppearancePresentation,
        accessibility: TerminalAccessibilityPreferences,
        reverseVideo: Bool
    ) {
        self.palette = palette
        self.appearance = appearance
        self.accessibility = accessibility
        self.reverseVideo = reverseVideo

        let opacity: Float = accessibility.reduceTransparency ? 1.0 : appearance.backgroundOpacity
        let clearsBg: Bool = accessibility.reduceTransparency ? false : appearance.clearsDefaultBackground
        self.effectiveBackgroundOpacity = opacity
        self.effectiveClearsDefaultBackground = clearsBg

        // S4: NEVER infer default vs explicit by RGB equality.
        // Honor engine-recorded `foregroundSource` / `backgroundSource` unconditionally so explicit
        // OSC 10/11 overrides matching default/theme RGB render verbatim and are NEVER contrast-rewritten.
        let isDefaultFg = (palette.foregroundSource == .default)
        let isDefaultBg = (palette.backgroundSource == .default)
        let rawFgFrame = isDefaultFg ? appearance.defaultForeground : palette.foreground
        let rawBgFrame = isDefaultBg ? appearance.defaultBackground : palette.background

        var baseFg = MetalColorSpace.linearColor(from: rawFgFrame, alpha: 1.0)
        var baseBg = MetalColorSpace.linearColor(from: rawBgFrame, alpha: 1.0)

        if accessibility.increasedContrast && isDefaultFg {
            (baseFg, baseBg) = Self.boostDefaultTextContrast(fg: baseFg, bg: baseBg)
        }

        let screenFg = reverseVideo ? baseBg : baseFg
        let screenBg = reverseVideo ? baseFg : baseBg
        self.effectiveDefaultForeground = screenFg
        self.effectiveDefaultBackground = screenBg

        if clearsBg {
            self.clearColor = .clear
        } else {
            self.clearColor = TerminalLinearColor(r: screenBg.r, g: screenBg.g, b: screenBg.b, a: opacity)
        }

        // AirTTY-owned overlays: eligible for increasedContrast boost.
        let selAlpha = accessibility.increasedContrast
            ? max(appearance.selectionAlpha, 0.55)
            : appearance.selectionAlpha
        self.selectionColor = Self.boostedOverlayColor(
            frameColor: appearance.selectionColor,
            alpha: selAlpha,
            against: screenBg,
            increasedContrast: accessibility.increasedContrast,
            minContrast: 3.0
        )

        let searchAlpha = accessibility.increasedContrast
            ? max(appearance.searchHighlightAlpha, 0.55)
            : appearance.searchHighlightAlpha
        self.searchHighlightColor = Self.boostedOverlayColor(
            frameColor: appearance.searchHighlightColor,
            alpha: searchAlpha,
            against: screenBg,
            increasedContrast: accessibility.increasedContrast,
            minContrast: 3.0
        )

        let currentSearchAlpha = accessibility.increasedContrast
            ? max(appearance.currentSearchHighlightAlpha, 0.80)
            : appearance.currentSearchHighlightAlpha
        self.currentSearchHighlightColor = Self.boostedOverlayColor(
            frameColor: appearance.currentSearchHighlightColor,
            alpha: currentSearchAlpha,
            against: screenBg,
            increasedContrast: accessibility.increasedContrast,
            minContrast: 4.5
        )

        let rawBorder = MetalColorSpace.linearColor(from: appearance.currentSearchBorderColor, alpha: 1.0)
        if accessibility.increasedContrast {
            self.currentSearchBorderColor = Self.ensureContrast(rawBorder, against: screenBg, minRatio: 7.0)
        } else {
            self.currentSearchBorderColor = rawBorder
        }

        let rawLink = MetalColorSpace.linearColor(from: appearance.linkColor, alpha: 1.0)
        self.linkColor = accessibility.increasedContrast
            ? Self.ensureContrast(rawLink, against: screenBg, minRatio: 4.5)
            : rawLink

        let rawAccent = MetalColorSpace.linearColor(from: appearance.accentColor, alpha: 1.0)
        self.accentColor = accessibility.increasedContrast
            ? Self.ensureContrast(rawAccent, against: screenBg, minRatio: 4.5)
            : rawAccent

        self.imeSelectedClauseColor = Self.boostedOverlayColor(
            frameColor: appearance.accentColor,
            alpha: selAlpha,
            against: screenBg,
            increasedContrast: accessibility.increasedContrast,
            minContrast: 3.0
        )

        // Cursor: explicit OSC 12 (`palette.cursorSource == .explicit`) is NEVER rewritten by increasedContrast.
        if palette.cursorSource == .explicit, let oscCursor = palette.cursor {
            self.cursorColor = MetalColorSpace.linearColor(from: oscCursor, alpha: 1.0)
        } else {
            let rawCursor = MetalColorSpace.linearColor(from: appearance.cursorColor, alpha: 1.0)
            self.cursorColor = accessibility.increasedContrast
                ? Self.ensureContrast(rawCursor, against: screenBg, minRatio: 7.0)
                : rawCursor
        }

        if let explicitCursorText = appearance.cursorTextColor {
            let raw = MetalColorSpace.linearColor(from: explicitCursorText, alpha: 1.0)
            self.cursorTextColor = accessibility.increasedContrast
                ? Self.ensureContrast(raw, against: self.cursorColor, minRatio: 4.5)
                : raw
        } else {
            // Default cursor text contrasts strongly with cursor block fill.
            self.cursorTextColor = self.cursorColor.relativeLuminance > 0.35 ? .black : .white
        }
    }

    func resolveCellColors(_ attribute: Attribute) -> ResolvedCellColors {
        let flags = attribute.style
        var fg = attribute.fg
        var bg = attribute.bg

        if flags.contains(.inverse) {
            swap(&fg, &bg)
            if fg == .defaultColor {
                fg = .defaultInvertedColor
            }
            if bg == .defaultColor {
                bg = .defaultInvertedColor
            }
        }

        let isBold = flags.contains(.bold)
        var fgLinear = resolveColor(fg, isForeground: true, isBold: isBold)
        let bgLinear = resolveColor(bg, isForeground: false, isBold: false)
        let drawsBgQuad = (bg != .defaultColor)

        if flags.contains(.dim) {
            let targetBg = drawsBgQuad ? bgLinear : effectiveDefaultBackground
            fgLinear = Self.dimmedLinear(fgLinear, toward: targetBg)
        }

        let underlineLinear: TerminalLinearColor?
        if flags.contains(.underline) {
            if let explicitUnderline = attribute.underlineColor {
                underlineLinear = resolveColor(explicitUnderline, isForeground: true, isBold: isBold)
            } else {
                underlineLinear = fgLinear
            }
        } else {
            underlineLinear = nil
        }

        return ResolvedCellColors(
            foreground: fgLinear,
            background: bgLinear,
            drawsBackgroundQuad: drawsBgQuad,
            isInvisible: flags.contains(.invisible),
            underlineColor: underlineLinear
        )
    }

    func resolveColor(
        _ color: Attribute.Color,
        isForeground: Bool,
        isBold: Bool
    ) -> TerminalLinearColor {
        switch color {
        case .defaultColor:
            return isForeground ? effectiveDefaultForeground : effectiveDefaultBackground
        case .defaultInvertedColor:
            return isForeground ? effectiveDefaultBackground : effectiveDefaultForeground
        case .ansi256(let code):
            let index: UInt8
            if isForeground && isBold && appearance.boldBrightensAnsi && code < 8 {
                index = code + 8
            } else {
                index = code
            }
            // ANSI 0..255 palette colors are NEVER rewritten by increasedContrast.
            return MetalColorSpace.linearColor(from: palette.ansiColor(at: index), alpha: 1.0)
        case .trueColor(let r, let g, let b):
            // Explicit 24-bit trueColor values are NEVER rewritten by increasedContrast.
            return MetalColorSpace.linearColor(
                from: TerminalFrameColor(red8: r, green8: g, blue8: b),
                alpha: 1.0
            )
        }
    }

    /// Resolve only the transient search ink, leaving the underlying ANSI palette intact.
    func searchForeground(_ ink: TerminalLinearColor, over fill: TerminalLinearColor) -> TerminalLinearColor {
        guard MetalColorSpace.contrastRatio(ink, fill) < 4.5 else { return ink }
        return MetalColorSpace.contrastRatio(.black, fill) > MetalColorSpace.contrastRatio(.white, fill)
            ? .black : .white
    }

    // MARK: - Contrast & Dim Helpers

    private static func dimmedLinear(
        _ fg: TerminalLinearColor,
        toward bg: TerminalLinearColor
    ) -> TerminalLinearColor {
        let weight: Float = 0.55
        let inv: Float = 1.0 - weight
        return TerminalLinearColor(
            r: fg.r * weight + bg.r * inv,
            g: fg.g * weight + bg.g * inv,
            b: fg.b * weight + bg.b * inv,
            a: fg.a
        )
    }

    private static func boostDefaultTextContrast(
        fg: TerminalLinearColor,
        bg: TerminalLinearColor
    ) -> (TerminalLinearColor, TerminalLinearColor) {
        if MetalColorSpace.contrastRatio(fg, bg) >= 7.0 {
            return (fg, bg)
        }
        let targetFg: TerminalLinearColor = bg.relativeLuminance < 0.5 ? .white : .black
        let boostedFg = ensureContrast(fg, against: bg, minRatio: 7.0, fallback: targetFg)
        return (boostedFg, bg)
    }

    private static func boostedOverlayColor(
        frameColor: TerminalFrameColor,
        alpha: Float,
        against bg: TerminalLinearColor,
        increasedContrast: Bool,
        minContrast: Float
    ) -> TerminalLinearColor {
        var base = MetalColorSpace.linearColor(from: frameColor, alpha: alpha)
        if !increasedContrast {
            return base
        }
        let composited = MetalColorSpace.compositeLinearOver(src: base, dst: bg)
        if MetalColorSpace.contrastRatio(composited, bg) >= minContrast {
            return base
        }
        let boostedRGB = ensureContrast(
            TerminalLinearColor(r: base.r, g: base.g, b: base.b, a: 1.0),
            against: bg,
            minRatio: minContrast
        )
        base.r = boostedRGB.r
        base.g = boostedRGB.g
        base.b = boostedRGB.b
        return base
    }

    private static func ensureContrast(
        _ color: TerminalLinearColor,
        against bg: TerminalLinearColor,
        minRatio: Float,
        fallback: TerminalLinearColor? = nil
    ) -> TerminalLinearColor {
        if MetalColorSpace.contrastRatio(color, bg) >= minRatio {
            return color
        }
        let extreme = fallback ?? (bg.relativeLuminance < 0.5 ? .white : .black)
        var lo: Float = 0.0
        var hi: Float = 1.0
        var best = extreme
        for _ in 0..<10 {
            let mid = (lo + hi) * 0.5
            let candidate = TerminalLinearColor(
                r: color.r + (extreme.r - color.r) * mid,
                g: color.g + (extreme.g - color.g) * mid,
                b: color.b + (extreme.b - color.b) * mid,
                a: color.a
            )
            if MetalColorSpace.contrastRatio(candidate, bg) >= minRatio {
                best = candidate
                hi = mid
            } else {
                lo = mid
            }
        }
        return best
    }
}
