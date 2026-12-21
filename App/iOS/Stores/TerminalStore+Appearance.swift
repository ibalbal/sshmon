import Foundation
import ObjectiveC
import SSHMonCore
import SwiftTerm
import SwiftUI
import UIKit

/// Owns an isolated ephemeral `TerminalAppearanceStore` backed by a unique `UserDefaults` suite
/// and removes its persistent domain automatically when deallocated.
@MainActor
public final class MobileIsolatedTerminalAppearanceStore {
    public let store: TerminalAppearanceStore
    public let suiteName: String

    init(tag: String = UUID().uuidString) {
        let suite = "com.airtty.ios.ephemeral.terminalAppearance.\(tag)"
        let defaults = UserDefaults(suiteName: suite) ?? UserDefaults()
        defaults.removePersistentDomain(forName: suite)
        self.suiteName = suite
        self.store = TerminalAppearanceStore(defaults: defaults)
    }

    deinit {
        UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
    }
}

/// Single composition entry point for iOS `TerminalAppearanceStore` instances.
/// Production creates exactly one `@MainActor` store; Demo, Preview, and Tests receive isolated ephemeral domains.
@MainActor
public enum MobileTerminalAppearanceAssembly {
    public static let productionStore = TerminalAppearanceStore(defaults: .standard)

    static var isPreviewProcess: Bool {
        ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1"
    }

    public static func makeIsolatedStore(tag: String = UUID().uuidString) -> MobileIsolatedTerminalAppearanceStore {
        MobileIsolatedTerminalAppearanceStore(tag: tag)
    }

    static func resolveStore(
        explicit: TerminalAppearanceStore?,
        autoBootstrap: Bool
    ) -> (store: TerminalAppearanceStore, isolatedHandle: MobileIsolatedTerminalAppearanceStore?) {
        if let explicit {
            return (explicit, nil)
        }
        if autoBootstrap && !isPreviewProcess {
            return (productionStore, nil)
        }
        let isolated = makeIsolatedStore()
        return (isolated.store, isolated)
    }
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

private enum TerminalStoreAppearanceAssociationKey {
    nonisolated(unsafe) static var holder: UInt8 = 0
}

@MainActor
private final class TerminalStoreAppearanceHolder {
    let store: TerminalAppearanceStore
    let isolatedHandle: MobileIsolatedTerminalAppearanceStore?

    init(store: TerminalAppearanceStore, isolatedHandle: MobileIsolatedTerminalAppearanceStore?) {
        self.store = store
        self.isolatedHandle = isolatedHandle
    }
}

extension TerminalStore {
    public var terminalAppearanceStore: TerminalAppearanceStore {
        if let holder = objc_getAssociatedObject(self, &TerminalStoreAppearanceAssociationKey.holder) as? TerminalStoreAppearanceHolder {
            return holder.store
        }
        if MobileTerminalAppearanceAssembly.isPreviewProcess {
            let isolated = MobileTerminalAppearanceAssembly.makeIsolatedStore(tag: "terminal-store-preview")
            attachTerminalAppearanceStore(isolated.store, isolatedHandle: isolated)
            return isolated.store
        }
        return MobileTerminalAppearanceAssembly.productionStore
    }

    public func attachTerminalAppearanceStore(
        _ store: TerminalAppearanceStore,
        isolatedHandle: MobileIsolatedTerminalAppearanceStore? = nil
    ) {
        let holder = TerminalStoreAppearanceHolder(store: store, isolatedHandle: isolatedHandle)
        objc_setAssociatedObject(
            self,
            &TerminalStoreAppearanceAssociationKey.holder,
            holder,
            .OBJC_ASSOCIATION_RETAIN_NONATOMIC
        )
        for session in sessions {
            bindTerminalAppearance(to: session)
        }
    }

    public func bindTerminalAppearance(to session: MobileTerminalSessionController) {
        session.bindAppearanceStore(terminalAppearanceStore)
    }
}

extension MobileTerminalSessionController {
    var currentBaselineDisplayFontSize: CGFloat {
        let base = appearanceStore.map { MobileTerminalAppearancePolicy.resolvedBaseFontSize(from: $0) }
            ?? MobileTerminalAppearancePolicy.defaultBaseFontSize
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
        applyDisplayFontSize(expectedDisplayFontSize, emitHUD: false, forceHUD: false, checkBoundary: false)
        applyResolvedTheme(appIsDark: isDark)
    }

    func needsPresentationSync(isDark: Bool, dynamicTypeSize: DynamicTypeSize) -> Bool {
        let expectedThemeID = appearanceStore.map {
            MobileTerminalAppearancePolicy.activeThemeID(from: $0, isDark: isDark)
        } ?? "adaptive"
        return lastAppliedColorSchemeIsDark != isDark
            || self.dynamicTypeSize != dynamicTypeSize
            || resolvedTerminalThemeID != expectedThemeID
    }

    func applyTerminalViewThemeOnly(appIsDark: Bool) {
        let themeID = appearanceStore.map {
            MobileTerminalAppearancePolicy.activeThemeID(from: $0, isDark: appIsDark)
        } ?? "adaptive"
        let effectiveDark = MobileTerminalAppearancePolicy.resolvedDarkAppearance(
            forThemeID: themeID,
            appIsDark: appIsDark
        )
        terminalView.applyAppearance(isDark: effectiveDark)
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
        temporaryFontSizeOffset = MobileTerminalAppearancePolicy.quantizeHalfPoint(
            quantized - currentBaselineDisplayFontSize
        )
        fontSize = quantized
        fontHUDRevision &+= 1
        if quantized <= terminalView.minFontSize || quantized >= terminalView.maxFontSize {
            fontBoundaryHitCount &+= 1
        }
    }

    func observeAppearanceStore(generation: UInt64) {
        guard appearanceObservationGeneration == generation, let store = appearanceStore else { return }
        withObservationTracking {
            _ = store.version
        } onChange: { [weak self] in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.handleAppearanceStoreDidChange(generation: generation)
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.handleAppearanceStoreDidChange(generation: generation)
                }
            }
        }
    }

    private func handleAppearanceStoreDidChange(generation: UInt64) {
        guard appearanceObservationGeneration == generation else { return }
        observeAppearanceStore(generation: generation)
        syncAppearanceFromStore(emitHUDOnFontChange: true)
    }

    func syncAppearanceFromStore(emitHUDOnFontChange: Bool) {
        applyDisplayFontSize(expectedDisplayFontSize, emitHUD: emitHUDOnFontChange, forceHUD: false, checkBoundary: false)
        applyResolvedTheme(appIsDark: lastAppliedColorSchemeIsDark)
        if let store = appearanceStore, store.cursorStyle != lastAppliedStoreCursorStyle {
            lastAppliedStoreCursorStyle = store.cursorStyle
            let nextCursor = MobileTerminalAppearancePolicy.swiftTermCursorStyle(for: store.cursorStyle)
            if terminalView.terminal.options.cursorStyle != nextCursor {
                terminalView.terminal.setCursorStyle(nextCursor)
                terminalView.setNeedsDisplay()
            }
        }
    }

    func applyDisplayFontSize(_ target: CGFloat, emitHUD: Bool, forceHUD: Bool, checkBoundary: Bool) {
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
        if checkBoundary && (quantized <= terminalView.minFontSize || quantized >= terminalView.maxFontSize) {
            fontBoundaryHitCount &+= 1
        }
    }

    private func applyResolvedTheme(appIsDark: Bool) {
        let themeID = appearanceStore.map {
            MobileTerminalAppearancePolicy.activeThemeID(from: $0, isDark: appIsDark)
        } ?? "adaptive"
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
