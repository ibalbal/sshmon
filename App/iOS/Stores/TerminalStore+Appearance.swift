import CoreGraphics
import CoreText
import Foundation
import SSHMonCore
import SwiftTerm
import SwiftUI
import UIKit

public enum IsolatedTerminalAppearanceDefaultsError: Error, Equatable {
    case invalidSuiteName(String)
}

extension TerminalAppearanceStore {
    /// Single throwing implementation that creates and resets an isolated `UserDefaults` suite.
    public static func makeIsolatedDefaults(
        suiteName: String = "com.airtty.ios.ephemeral.terminalAppearance.\(UUID().uuidString)"
    ) throws -> UserDefaults {
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            throw IsolatedTerminalAppearanceDefaultsError.invalidSuiteName(suiteName)
        }
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    #if DEBUG
    /// Preview / Demo convenience entry delegating to `makeIsolatedDefaults(suiteName:)`
    /// with explicit failure handling (never silently swallows errors).
    @MainActor
    public static func makeIsolated(
        suiteName: String = "com.airtty.ios.ephemeral.terminalAppearance.\(UUID().uuidString)"
    ) -> TerminalAppearanceStore {
        do {
            return TerminalAppearanceStore(defaults: try makeIsolatedDefaults(suiteName: suiteName))
        } catch {
            preconditionFailure("Unable to create isolated UserDefaults suite '\(suiteName)': \(error)")
        }
    }
    #endif
}

/// Centralized iOS platform appearance policy: base font bounds (11–22 pt, User Ruling F),
/// Dynamic Type scaling, half-point quantization, value-typed Metal presentation/palette
/// builders, and cursor mapping (P2-00 §5.2.1, §13.4).
public enum MobileTerminalAppearancePolicy {
    public static let defaultBaseFontSize: CGFloat = 13.0
    public static let minBaseFontSize: CGFloat = 11.0
    public static let maxBaseFontSize: CGFloat = 22.0
    public static let minDisplayFontSize: CGFloat = 9.0
    public static let maxDisplayFontSize: CGFloat = 24.0

    public struct ResolvedThemePalette: Equatable, Sendable {
        public let isDark: Bool
        public let foreground: TerminalFrameColor
        public let background: TerminalFrameColor
        public let cursor: TerminalFrameColor
        public let selection: TerminalFrameColor
        public let selectionAlpha: Float
        public let searchHighlight: TerminalFrameColor
        public let searchHighlightAlpha: Float
        public let currentSearchHighlight: TerminalFrameColor
        public let currentSearchHighlightAlpha: Float
        public let currentSearchBorder: TerminalFrameColor
        public let link: TerminalFrameColor
        public let accent: TerminalFrameColor
        public let ansi16: [TerminalFrameColor]
    }

    public static func clampBaseFontSize(_ size: CGFloat) -> CGFloat {
        guard size.isFinite else { return defaultBaseFontSize }
        return min(maxBaseFontSize, max(minBaseFontSize, size))
    }

    @MainActor
    public static func resolvedBaseFontSize(from store: TerminalAppearanceStore) -> CGFloat {
        clampBaseFontSize(CGFloat(store.fontSize))
    }

    @MainActor
    public static func setBaseFontSize(_ size: CGFloat, in store: TerminalAppearanceStore) {
        store.fontSize = Double(clampBaseFontSize(size))
    }

    public static func quantizeHalfPoint(_ size: CGFloat) -> CGFloat {
        guard size.isFinite else { return defaultBaseFontSize }
        return (size * 2).rounded() / 2
    }

    public static func clampDisplayFontSize(
        _ size: CGFloat,
        minSize: CGFloat = minDisplayFontSize,
        maxSize: CGFloat = maxDisplayFontSize
    ) -> CGFloat {
        let safe = size.isFinite ? size : defaultBaseFontSize
        return min(maxSize, max(minSize, quantizeHalfPoint(safe)))
    }

    public static func scaledBaseFontSize(
        baseSize: CGFloat,
        dynamicTypeSize: DynamicTypeSize,
        minDisplaySize: CGFloat = minDisplayFontSize,
        maxDisplaySize: CGFloat = maxDisplayFontSize
    ) -> CGFloat {
        let base = clampBaseFontSize(baseSize)
        let rawScaled: CGFloat
        if dynamicTypeSize == .large {
            rawScaled = base
        } else {
            let category = UIContentSizeCategory(dynamicTypeSize)
            let traits = UITraitCollection(preferredContentSizeCategory: category)
            rawScaled = UIFontMetrics(forTextStyle: .body).scaledValue(for: base, compatibleWith: traits)
        }
        return clampDisplayFontSize(rawScaled, minSize: minDisplaySize, maxSize: maxDisplaySize)
    }

    public static func effectiveDisplayFontSize(
        baseSize: CGFloat,
        dynamicTypeSize: DynamicTypeSize,
        temporaryOffset: CGFloat = 0,
        minDisplaySize: CGFloat = minDisplayFontSize,
        maxDisplaySize: CGFloat = maxDisplayFontSize
    ) -> CGFloat {
        let baseline = scaledBaseFontSize(
            baseSize: baseSize,
            dynamicTypeSize: dynamicTypeSize,
            minDisplaySize: minDisplaySize,
            maxDisplaySize: maxDisplaySize
        )
        let offset = temporaryOffset.isFinite ? temporaryOffset : 0
        return clampDisplayFontSize(baseline + offset, minSize: minDisplaySize, maxSize: maxDisplaySize)
    }

    public static func formattedFontSize(_ size: CGFloat) -> String {
        let safe = size.isFinite ? size : defaultBaseFontSize
        if abs(safe - safe.rounded()) < 0.05 {
            return "\(Int(safe.rounded()))"
        }
        return String(format: "%.1f", safe)
    }

    @MainActor
    public static func activeThemeID(from store: TerminalAppearanceStore, isDark: Bool) -> String {
        let raw = (isDark ? store.themeIDDark : store.themeIDLight)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? "adaptive" : raw
    }

    public static func resolvedDarkAppearance(forThemeID themeID: String, appIsDark: Bool) -> Bool {
        let normalized = themeID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized.isEmpty || normalized == "adaptive" {
            return appIsDark
        }
        switch normalized {
        case "light", "quartz_light", "catppuccin_latte", "solarized_light", "solarizedlight":
            return false
        case "dark", "obsidian_dark", "p10k_dark", "catppuccin_mocha", "tokyo_night", "dracula", "solarized_dark", "solarizeddark":
            return true
        default:
            if normalized.hasSuffix("_light") || normalized.hasSuffix("-light") { return false }
            if normalized.hasSuffix("_dark") || normalized.hasSuffix("-dark") { return true }
            return appIsDark
        }
    }

    public static func swiftTermCursorStyle(for style: TerminalCursorStyle) -> CursorStyle {
        switch style {
        case .blinkBlock: return .blinkBlock
        case .steadyBlock: return .steadyBlock
        case .blinkUnderline: return .blinkUnderline
        case .steadyUnderline: return .steadyUnderline
        case .blinkBar: return .blinkBar
        case .steadyBar: return .steadyBar
        }
    }

    // MARK: - Value-Typed Font, Palette & Presentation Builders

    public static func fontDescription(
        family: String,
        pointSize: CGFloat,
        lineHeightMultiplier: Double
    ) -> TerminalFontDescription {
        let trimmed = family.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedFamily: String
        let postScript: String?
        if trimmed.isEmpty || trimmed == "auto" || trimmed == "sf_mono" {
            resolvedFamily = "Menlo"
            postScript = "Menlo-Regular"
        } else {
            resolvedFamily = trimmed
            postScript = nil
        }
        let safeSize = Double(clampDisplayFontSize(pointSize))
        let safeLineHeight = lineHeightMultiplier.isFinite ? min(1.5, max(1.0, lineHeightMultiplier)) : 1.12
        return TerminalFontDescription(
            familyName: resolvedFamily,
            postScriptName: postScript,
            pointSize: safeSize,
            lineHeightMultiplier: safeLineHeight,
            fallbackFamilies: ["PingFang SC", "Apple Symbols", "Apple Color Emoji"]
        )
    }

    public static func fallbackCellMetrics(
        for font: TerminalFontDescription,
        scale: Double
    ) -> TerminalCellMetrics {
        let safeScale = max(1.0, scale.isFinite ? scale : 2.0)
        let name = (font.postScriptName ?? font.familyName) as CFString
        let ctFont = CTFontCreateWithName(name, CGFloat(font.pointSize), nil)
        let ascent = Double(CTFontGetAscent(ctFont))
        let descent = Double(CTFontGetDescent(ctFont))
        let leading = Double(CTFontGetLeading(ctFont))
        var glyph = CGGlyph()
        var uniChar: UniChar = 0x004D // 'M'
        let advance: Double
        if CTFontGetGlyphsForCharacters(ctFont, &uniChar, &glyph, 1) {
            var adv = CGSize.zero
            CTFontGetAdvancesForGlyphs(ctFont, .horizontal, &glyph, &adv, 1)
            advance = max(4.0, Double(adv.width))
        } else {
            advance = max(4.0, font.pointSize * 0.6)
        }
        let naturalHeight = max(font.pointSize, ascent + descent + max(0, leading))
        let height = max(8.0, naturalHeight * font.lineHeightMultiplier)
        let underlineThickness = max(1.0, Double(CTFontGetUnderlineThickness(ctFont)))
        let underlineOffset = Double(-CTFontGetUnderlinePosition(ctFont))
        return TerminalCellMetrics(
            widthPoints: advance,
            heightPoints: height,
            scale: safeScale,
            baselinePoints: max(0, ascent + (height - naturalHeight) * 0.5),
            underlineThicknessPoints: underlineThickness,
            underlineOffsetPoints: underlineOffset
        )
    }

    public static func resolvedPalette(forThemeID themeID: String, appIsDark: Bool) -> ResolvedThemePalette {
        let normalized = themeID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "p10k_dark":
            return makePalette(
                isDark: true, fg: 0xE6EDF3, bg: 0x13161B, cursor: 0x58D68D, selection: 0x388BFD, selectionAlpha: 0.34,
                ansi: [0x484F58, 0xFF7B72, 0x3FB950, 0xD29922, 0x58A6FF, 0xBC8CFF, 0x39C5CF, 0xD0D7DE,
                       0x6E7681, 0xFFA198, 0x56D364, 0xE3B341, 0x79C0FF, 0xD2A8FF, 0x56D4DD, 0xFFFFFF]
            )
        case "catppuccin_mocha":
            return makePalette(
                isDark: true, fg: 0xCDD6F4, bg: 0x1E1E2E, cursor: 0xF5E0DC, selection: 0x585B70, selectionAlpha: 0.48,
                ansi: [0x45475A, 0xF38BA8, 0xA6E3A1, 0xF9E2AF, 0x89B4FA, 0xF5C2E7, 0x94E2D5, 0xBAC2DE,
                       0x585B70, 0xF38BA8, 0xA6E3A1, 0xF9E2AF, 0x89B4FA, 0xF5C2E7, 0x94E2D5, 0xA6ADC8]
            )
        case "tokyo_night":
            return makePalette(
                isDark: true, fg: 0xC0CAF5, bg: 0x1A1B26, cursor: 0x7AA2F7, selection: 0x33467C, selectionAlpha: 0.55,
                ansi: [0x414868, 0xF7768E, 0x9ECE6A, 0xE0AF68, 0x7AA2F7, 0xBB9AF7, 0x7DCFFF, 0xA9B1D6,
                       0x565F89, 0xF7768E, 0x9ECE6A, 0xE0AF68, 0x7AA2F7, 0xBB9AF7, 0x7DCFFF, 0xC0CAF5]
            )
        case "dracula":
            return makePalette(
                isDark: true, fg: 0xF8F8F2, bg: 0x21222C, cursor: 0xFF79C6, selection: 0x44475A, selectionAlpha: 0.55,
                ansi: [0x21222C, 0xFF5555, 0x50FA7B, 0xF1FA8C, 0xBD93F9, 0xFF79C6, 0x8BE9FD, 0xF8F8F2,
                       0x6272A4, 0xFF6E6E, 0x69FF94, 0xFFFFA5, 0xD6ACFF, 0xFF92DF, 0xA4FFFF, 0xFFFFFF]
            )
        case "solarized_dark", "solarizeddark":
            return makePalette(
                isDark: true, fg: 0x93A1A1, bg: 0x002B36, cursor: 0x2AA198, selection: 0x073642, selectionAlpha: 0.72,
                ansi: [0x073642, 0xDC322F, 0x859900, 0xB58900, 0x268BD2, 0xD33682, 0x2AA198, 0xEEE8D5,
                       0x586E75, 0xCB4B16, 0x859900, 0xB58900, 0x268BD2, 0x6C71C4, 0x2AA198, 0xFDF6E3]
            )
        case "catppuccin_latte":
            return makePalette(
                isDark: false, fg: 0x4C4F69, bg: 0xEFF1F5, cursor: 0xDC8A78, selection: 0xACB0BE, selectionAlpha: 0.42,
                ansi: [0x5C5F77, 0xD20F39, 0x40A02B, 0xDF8E1D, 0x1E66F5, 0xEA76CB, 0x179299, 0x6C6F85,
                       0x7C7F93, 0xD20F39, 0x40A02B, 0xDF8E1D, 0x1E66F5, 0xEA76CB, 0x179299, 0x4C4F69]
            )
        case "solarized_light", "solarizedlight":
            return makePalette(
                isDark: false, fg: 0x586E75, bg: 0xFDF6E3, cursor: 0x2AA198, selection: 0xEEE8D5, selectionAlpha: 0.65,
                ansi: [0x073642, 0xDC322F, 0x859900, 0xB58900, 0x268BD2, 0xD33682, 0x2AA198, 0xEEE8D5,
                       0x002B36, 0xCB4B16, 0x586E75, 0x657B83, 0x839496, 0x6C71C4, 0x93A1A1, 0xFDF6E3]
            )
        default:
            if resolvedDarkAppearance(forThemeID: normalized, appIsDark: appIsDark) {
                return makePalette(
                    isDark: true, fg: 0xEDF2F0, bg: 0x0A0C0E, cursor: 0xC7F06B, selection: 0x80CFDB, selectionAlpha: 0.28,
                    ansi: [0x1C2126, 0xEB5C5C, 0x73DB9E, 0xF2B84D, 0x61ADF5, 0xC28AF5, 0x59D1E6, 0xD9E0DE,
                           0x6B757D, 0xFF7373, 0xC7F06B, 0xFFCC61, 0x7AC2FF, 0xD9A8FF, 0x80CFDB, 0xF7FAF7]
                )
            }
            return makePalette(
                isDark: false, fg: 0x131920, bg: 0xF7F8FA, cursor: 0x1E7A38, selection: 0x0E7591, selectionAlpha: 0.22,
                ansi: [0x141A21, 0xC72930, 0x178040, 0xAD6605, 0x1461C2, 0x8A33BD, 0x0A738F, 0x576373,
                       0x707D8C, 0xD63038, 0x1F7A38, 0xC26B05, 0x1A70D9, 0x9E3DD1, 0x0D7A99, 0x0F141C]
            )
        }
    }

    public static func enginePalette(forThemeID themeID: String, appIsDark: Bool) -> TerminalEnginePalette {
        let p = resolvedPalette(forThemeID: themeID, appIsDark: appIsDark)
        return TerminalEnginePalette(
            ansi16: p.ansi16,
            foreground: p.foreground,
            background: p.background,
            cursor: p.cursor
        )
    }

    public static func appearancePresentation(
        revision: UInt64,
        themeID: String,
        appIsDark: Bool
    ) -> TerminalAppearancePresentation {
        let p = resolvedPalette(forThemeID: themeID, appIsDark: appIsDark)
        return TerminalAppearancePresentation(
            appearanceRevision: revision,
            defaultForeground: p.foreground,
            defaultBackground: p.background,
            cursorColor: p.cursor,
            cursorTextColor: p.background,
            selectionColor: p.selection,
            selectionAlpha: p.selectionAlpha,
            searchHighlightColor: p.searchHighlight,
            searchHighlightAlpha: p.searchHighlightAlpha,
            currentSearchHighlightColor: p.currentSearchHighlight,
            currentSearchHighlightAlpha: p.currentSearchHighlightAlpha,
            currentSearchBorderColor: p.currentSearchBorder,
            linkColor: p.link,
            linkPolicy: .always,
            accentColor: p.accent,
            clearsDefaultBackground: false,
            backgroundOpacity: 1.0,
            boldBrightensAnsi: true,
            isDarkAppearance: p.isDark
        )
    }

    public static func clearColor(forThemeID themeID: String, appIsDark: Bool) -> TerminalLinearColor {
        let bg = resolvedPalette(forThemeID: themeID, appIsDark: appIsDark).background
        return TerminalLinearColor(
            r: srgbToLinear(bg.redUnit),
            g: srgbToLinear(bg.greenUnit),
            b: srgbToLinear(bg.blueUnit),
            a: 1.0
        )
    }

    private static func makePalette(
        isDark: Bool,
        fg: UInt32,
        bg: UInt32,
        cursor: UInt32,
        selection: UInt32,
        selectionAlpha: Float,
        ansi: [UInt32]
    ) -> ResolvedThemePalette {
        ResolvedThemePalette(
            isDark: isDark,
            foreground: frameColor(fg),
            background: frameColor(bg),
            cursor: frameColor(cursor),
            selection: frameColor(selection),
            selectionAlpha: selectionAlpha,
            searchHighlight: frameColor(isDark ? 0xFAC23D : 0xEBA60D),
            searchHighlightAlpha: isDark ? 0.28 : 0.25,
            currentSearchHighlight: frameColor(isDark ? 0xFA9E29 : 0xEB7A0A),
            currentSearchHighlightAlpha: isDark ? 0.62 : 0.50,
            currentSearchBorder: frameColor(isDark ? 0xFFFFFF : 0x131920),
            link: frameColor(isDark ? 0x60A5FA : 0x1D4ED8),
            accent: frameColor(isDark ? 0x3B82F6 : 0x2563EB),
            ansi16: ansi.map(frameColor)
        )
    }

    private static func frameColor(_ rgb: UInt32) -> TerminalFrameColor {
        TerminalFrameColor(
            red8: UInt8((rgb >> 16) & 0xFF),
            green8: UInt8((rgb >> 8) & 0xFF),
            blue8: UInt8(rgb & 0xFF)
        )
    }

    private static func srgbToLinear(_ srgb: Float) -> Float {
        let clamped = min(1.0, max(0.0, srgb))
        return clamped <= 0.04045 ? (clamped / 12.92) : powf((clamped + 0.055) / 1.055, 2.4)
    }
}

// MARK: - Session Appearance & Environment Synchronization (Zero Live Terminal Access)

extension MobileTerminalSessionController {
    var currentBaselineDisplayFontSize: CGFloat {
        MobileTerminalAppearancePolicy.scaledBaseFontSize(
            baseSize: MobileTerminalAppearancePolicy.resolvedBaseFontSize(from: appearanceStore),
            dynamicTypeSize: dynamicTypeSize
        )
    }

    public var effectiveFontSize: CGFloat {
        MobileTerminalAppearancePolicy.clampDisplayFontSize(
            currentBaselineDisplayFontSize + temporaryFontSizeOffset
        )
    }

    public var resolvedTerminalThemeID: String {
        MobileTerminalAppearancePolicy.activeThemeID(from: appearanceStore, isDark: isDarkAppearance)
    }

    public func syncPresentation(
        isDark: Bool,
        dynamicTypeSize: DynamicTypeSize,
        accessibility: TerminalAccessibilityPreferences = .default
    ) {
        let changed = (isDarkAppearance != isDark)
            || (self.dynamicTypeSize != dynamicTypeSize)
            || (accessibilityPreferences != accessibility)
        isDarkAppearance = isDark
        self.dynamicTypeSize = dynamicTypeSize
        accessibilityPreferences = accessibility
        if changed {
            syncPresentationAndEngineConfiguration(emitHUDIfFontChanged: false)
        }
    }

    func observeAppearanceStore() {
        let store = appearanceStore
        withObservationTracking {
            _ = store.version
        } onChange: { [weak self] in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.handleAppearanceStoreDidChange()
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.handleAppearanceStoreDidChange()
                }
            }
        }
    }

    private func handleAppearanceStoreDidChange() {
        observeAppearanceStore()
        syncPresentationAndEngineConfiguration(emitHUDIfFontChanged: true)
    }
}
