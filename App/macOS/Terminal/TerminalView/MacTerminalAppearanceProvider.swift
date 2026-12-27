import AppKit
import CoreGraphics
import Foundation
import SSHMonCore
import SwiftTerm

/// Stateless macOS terminal layout-metrics and presentation builder conforming to
/// `MacTerminalLayoutMetrics` and `MacTerminalPresentationBuilder` (P2-00 §5.2.1, §13.4).
/// Delegates cell-metrics and layout-snapshot calculations directly to `SwiftTerm`'s single
/// authoritative `MacTerminalSurfaceView.computeCellMetrics` / `computeLayoutSnapshot` owner.
@MainActor
struct MacTerminalAppearanceProvider: MacTerminalLayoutMetrics, MacTerminalPresentationBuilder {
    func cellMetrics(
        for font: TerminalFontDescription,
        backingScale: Double
    ) -> TerminalCellMetrics {
        MacTerminalSurfaceView.computeCellMetrics(for: font, backingScale: backingScale)
    }

    func layoutSnapshot(
        revision: UInt64,
        boundsSize: CGSize,
        backingScale: Double,
        font: TerminalFontDescription,
        contentInsets: TerminalEdgeInsets,
        subrowOffset: Double
    ) -> TerminalLayoutSnapshot {
        MacTerminalSurfaceView.computeLayoutSnapshot(
            revision: revision,
            boundsSize: boundsSize,
            backingScale: backingScale,
            font: font,
            contentInsets: contentInsets,
            subrowOffset: subrowOffset
        )
    }

    func fontDescription(for input: MacTerminalAppearanceInput) -> TerminalFontDescription {
        let effectiveSize = input.effectiveFontSize
        let lineMult = input.lineHeightMultiplier.isFinite
            ? min(1.5, max(1.0, input.lineHeightMultiplier))
            : Double(SSHTerminalAppearance.lineHeight)
        let resolved = SSHTerminalAppearance.resolveFontDescriptorInfo(
            family: input.fontFamily,
            size: CGFloat(effectiveSize)
        )
        return TerminalFontDescription(
            familyName: resolved.familyName,
            postScriptName: resolved.postScriptName,
            pointSize: effectiveSize,
            lineHeightMultiplier: lineMult,
            fallbackFamilies: resolved.fallbackFamilies
        )
    }

    func enginePalette(for input: MacTerminalAppearanceInput) -> TerminalEnginePalette {
        let palette = resolvedPalette(for: input)
        let fgHex: UInt32
        let bgHex: UInt32
        let caretHex: UInt32
        if input.accessibility.increasedContrast {
            if palette.isDark {
                fgHex = 0xFFFFFF
                bgHex = 0x080A0D
                caretHex = 0x7CF2A8
            } else {
                fgHex = 0x0B0F14
                bgHex = 0xFFFFFF
                caretHex = 0x0A6640
            }
        } else {
            fgHex = palette.foreground
            bgHex = palette.background
            caretHex = palette.caret
        }
        // ANSI 0..15 are NEVER rewritten by increasedContrast (P2-00 §5.2.1, §13.4).
        let ansi16 = palette.ansi.prefix(16).map(Self.frameColor(hex:))
        return TerminalEnginePalette(
            ansi16: ansi16,
            foreground: Self.frameColor(hex: fgHex),
            background: Self.frameColor(hex: bgHex),
            cursor: Self.frameColor(hex: caretHex)
        )
    }

    func engineConfiguration(
        revision: UInt64,
        layout: TerminalLayoutSnapshot,
        input: MacTerminalAppearanceInput
    ) -> TerminalEngineConfiguration {
        TerminalEngineConfiguration(
            revision: revision,
            layout: layout,
            palette: enginePalette(for: input),
            scrollbackLines: SSHTerminalAppearance.clampScrollbackLimit(input.scrollbackLines),
            cursorStyle: input.cursorStyle,
            osc52Policy: input.osc52Policy
        )
    }

    func appearancePresentation(
        revision: UInt64,
        input: MacTerminalAppearanceInput
    ) -> TerminalAppearancePresentation {
        let palette = resolvedPalette(for: input)
        let enginePal = enginePalette(for: input)
        let highContrast = input.accessibility.increasedContrast
        let selectionAlpha = Float(highContrast ? max(palette.selectionAlpha, 0.58) : palette.selectionAlpha)
        let linkColor = palette.isDark
            ? Self.frameColor(hex: highContrast ? 0x99CCFF : 0x58A6FF)
            : Self.frameColor(hex: highContrast ? 0x0044AA : 0x0969DA)
        let accentColor = palette.isDark
            ? Self.frameColor(hex: highContrast ? 0x80BDFF : 0x388BFD)
            : Self.frameColor(hex: highContrast ? 0x0044AA : 0x0969DA)
        let searchColor = Self.frameColor(hex: palette.isDark ? 0xFFD60A : 0xE6A100)
        let currentSearchColor = Self.frameColor(hex: palette.isDark ? 0xFF9F0A : 0xCC5500)
        let currentSearchBorder = palette.isDark ? TerminalFrameColor.white : TerminalFrameColor.black

        return TerminalAppearancePresentation(
            appearanceRevision: revision,
            defaultForeground: enginePal.foreground,
            defaultBackground: enginePal.background,
            cursorColor: enginePal.cursor ?? Self.frameColor(hex: palette.caret),
            cursorTextColor: enginePal.background,
            selectionColor: Self.frameColor(hex: palette.selection),
            selectionAlpha: selectionAlpha,
            searchHighlightColor: searchColor,
            searchHighlightAlpha: highContrast ? 0.70 : 0.50,
            currentSearchHighlightColor: currentSearchColor,
            currentSearchHighlightAlpha: highContrast ? 1.0 : 0.90,
            currentSearchBorderColor: currentSearchBorder,
            linkColor: linkColor,
            linkPolicy: .hoverWithModifier,
            accentColor: accentColor,
            clearsDefaultBackground: false,
            backgroundOpacity: 1.0,
            boldBrightensAnsi: true,
            isDarkAppearance: palette.isDark
        )
    }

    func presentationState(
        revisions: MacTerminalPresentationRevisions,
        layout: TerminalLayoutSnapshot,
        input: MacTerminalAppearanceInput,
        interaction: TerminalInteractionPresentation,
        transform: TerminalTransformPresentation
    ) -> TerminalPresentationState {
        let layoutPresentation = TerminalLayoutPresentation(
            layoutRevision: revisions.layoutRevision,
            layout: layout,
            font: fontDescription(for: input),
            ligaturesEnabled: input.ligaturesEnabled,
            customProceduralGlyphsEnabled: true,
            antiAliasCustomBlockGlyphs: false
        )
        let appearance = appearancePresentation(revision: revisions.appearanceRevision, input: input)
        var stampedInteraction = interaction
        stampedInteraction.interactionRevision = revisions.interactionRevision
        var stampedTransform = transform
        stampedTransform.transformRevision = revisions.transformRevision
        return TerminalPresentationState(
            layout: layoutPresentation,
            appearance: appearance,
            interaction: stampedInteraction,
            transform: stampedTransform,
            accessibility: input.accessibility
        )
    }

    func clearColor(for input: MacTerminalAppearanceInput) -> TerminalLinearColor {
        let bg = enginePalette(for: input).background
        return Self.linearColor(from: bg)
    }

    private func resolvedPalette(for input: MacTerminalAppearanceInput) -> TerminalColorTheme.Palette {
        let raw = input.isDarkAppearance ? input.themeIDDark : input.themeIDLight
        let theme = TerminalColorTheme(rawValue: raw) ?? .adaptive
        return theme.palette(appIsDark: input.isDarkAppearance)
    }

    static func frameColor(hex: UInt32) -> TerminalFrameColor {
        TerminalFrameColor(
            red8: UInt8((hex >> 16) & 0xFF),
            green8: UInt8((hex >> 8) & 0xFF),
            blue8: UInt8(hex & 0xFF)
        )
    }

    static func linearColor(from frame: TerminalFrameColor, alpha: Float = 1.0) -> TerminalLinearColor {
        func sRGBToLinear(_ c: Float) -> Float {
            c <= 0.04045 ? (c / 12.92) : pow((c + 0.055) / 1.055, 2.4)
        }
        return TerminalLinearColor(
            r: sRGBToLinear(frame.redUnit),
            g: sRGBToLinear(frame.greenUnit),
            b: sRGBToLinear(frame.blueUnit),
            a: alpha
        )
    }
}
