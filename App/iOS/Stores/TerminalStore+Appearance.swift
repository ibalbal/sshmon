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
    /// with explicit failure handling (never silently falls back via `try?`).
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

/// Centralized iOS platform appearance policy: base font bounds (11–22 pt), Dynamic Type scaling,
/// half-point quantization matching SwiftTerm's host range, light/dark theme resolution, and cursor mapping.
public enum MobileTerminalAppearancePolicy {
    public static let defaultBaseFontSize: CGFloat = 13.0
    public static let minBaseFontSize: CGFloat = 11.0
    public static let maxBaseFontSize: CGFloat = 22.0
    public static let minDisplayFontSize: CGFloat = 9.0
    public static let maxDisplayFontSize: CGFloat = 24.0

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
            if normalized.hasSuffix("_light") || normalized.hasSuffix("-light") {
                return false
            }
            if normalized.hasSuffix("_dark") || normalized.hasSuffix("-dark") {
                return true
            }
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
}

extension MobileTerminalSessionController {
    var currentBaselineDisplayFontSize: CGFloat {
        let base = MobileTerminalAppearancePolicy.resolvedBaseFontSize(from: appearanceStore)
        return MobileTerminalAppearancePolicy.scaledBaseFontSize(
            baseSize: base,
            dynamicTypeSize: dynamicTypeSize,
            minDisplaySize: terminalView.minFontSize,
            maxDisplaySize: terminalView.maxFontSize
        )
    }

    var expectedDisplayFontSize: CGFloat {
        MobileTerminalAppearancePolicy.clampDisplayFontSize(
            currentBaselineDisplayFontSize + temporaryFontSizeOffset,
            minSize: terminalView.minFontSize,
            maxSize: terminalView.maxFontSize
        )
    }

    public func syncPresentation(isDark: Bool, dynamicTypeSize: DynamicTypeSize) {
        lastAppliedColorSchemeIsDark = isDark
        if self.dynamicTypeSize != dynamicTypeSize {
            self.dynamicTypeSize = dynamicTypeSize
        }
        applyDisplayFontSize(expectedDisplayFontSize, emitHUD: false, forceHUD: false)
        applyResolvedTheme(appIsDark: isDark)
    }

    func handleTerminalViewFontSizeChanged(_ reportedSize: CGFloat) {
        let quantized = MobileTerminalAppearancePolicy.clampDisplayFontSize(
            reportedSize,
            minSize: terminalView.minFontSize,
            maxSize: terminalView.maxFontSize
        )
        if abs(quantized - expectedDisplayFontSize) < 0.25, abs(quantized - fontSize) < 0.25 {
            return
        }
        if abs(quantized - fontSize) >= 0.25 {
            temporaryFontSizeOffset = MobileTerminalAppearancePolicy.quantizeHalfPoint(
                quantized - currentBaselineDisplayFontSize
            )
            fontSize = quantized
        }
        fontHUDRevision &+= 1
        if quantized <= terminalView.minFontSize || quantized >= terminalView.maxFontSize {
            fontBoundaryHitCount &+= 1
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
        syncAppearanceFromStore(emitHUDOnFontChange: true)
    }

    func syncAppearanceFromStore(emitHUDOnFontChange: Bool) {
        applyDisplayFontSize(expectedDisplayFontSize, emitHUD: emitHUDOnFontChange, forceHUD: false)
        applyResolvedTheme(appIsDark: lastAppliedColorSchemeIsDark)
        if appearanceStore.cursorStyle != lastAppliedStoreCursorStyle {
            lastAppliedStoreCursorStyle = appearanceStore.cursorStyle
            let nextCursor = MobileTerminalAppearancePolicy.swiftTermCursorStyle(for: appearanceStore.cursorStyle)
            if terminalView.terminal.options.cursorStyle != nextCursor {
                terminalView.terminal.setCursorStyle(nextCursor)
                terminalView.setNeedsDisplay()
            }
        }
    }

    func applyDisplayFontSize(_ target: CGFloat, emitHUD: Bool, forceHUD: Bool) {
        let quantized = MobileTerminalAppearancePolicy.clampDisplayFontSize(
            target,
            minSize: terminalView.minFontSize,
            maxSize: terminalView.maxFontSize
        )
        let changed = abs(fontSize - quantized) >= 0.25
        if changed {
            fontSize = quantized
        }
        if abs(terminalView.fontSize - quantized) >= 0.25 {
            terminalView.setFontSize(quantized)
        }
        if emitHUD && (changed || forceHUD) {
            fontHUDRevision &+= 1
        }
    }

    private func applyResolvedTheme(appIsDark: Bool) {
        let themeID = MobileTerminalAppearancePolicy.activeThemeID(from: appearanceStore, isDark: appIsDark)
        if resolvedTerminalThemeID != themeID {
            resolvedTerminalThemeID = themeID
        }
        let effectiveDark = MobileTerminalAppearancePolicy.resolvedDarkAppearance(
            forThemeID: themeID,
            appIsDark: appIsDark
        )
        terminalView.applyAppearance(isDark: effectiveDark)
    }
}
