import AppKit
import Foundation
import Observation
import SSHMonCore

extension LocalPTYSession {
    // MARK: - Single-Source Appearance Controls

    var colorTheme: TerminalColorTheme {
        SSHTerminalAppearance.resolvedTheme(from: appearanceStore, isDark: isDarkAppearance)
    }
    var fontFamily: String { SSHTerminalAppearance.normalizedFontFamily(appearanceStore.fontFamily) }
    var fontSize: CGFloat { SSHTerminalAppearance.effectiveFontSize(baseSize: appearanceStore.fontSize, delta: temporaryFontSizeDelta) }
    var fontLigaturesEnabled: Bool { appearanceStore.ligaturesEnabled }
    var scrollbackLimit: Int { appearanceStore.scrollbackLines }
    var visualBellEnabled: Bool { appearanceStore.visualBell }
    var osc52Policy: TerminalOSC52Policy { appearanceStore.osc52Policy }
    var lineHeightMultiplier: CGFloat { CGFloat(appearanceStore.lineHeightMultiplier) }
    var cursorStyle: TerminalCursorStyle { appearanceStore.cursorStyle }

    func refreshAppearance(isDark: Bool) {
        isDarkAppearance = isDark
        applyAppearanceToSurface()
    }

    func selectTheme(_ next: TerminalColorTheme) {
        appearanceStore.themeIDLight = next.rawValue
        appearanceStore.themeIDDark = next.rawValue
        applyAppearanceToSurface()
    }

    func selectFontFamily(_ family: String) {
        appearanceStore.fontFamily = SSHTerminalAppearance.normalizedFontFamily(family)
        applyAppearanceToSurface()
    }

    func changeFont(by delta: CGFloat) {
        let base = CGFloat(appearanceStore.fontSize)
        let current = SSHTerminalAppearance.effectiveFontSize(baseSize: appearanceStore.fontSize, delta: temporaryFontSizeDelta)
        let next = min(SSHTerminalAppearance.maxFontSize, max(SSHTerminalAppearance.minFontSize, current + delta))
        let nextDelta = next - base
        guard abs(nextDelta - temporaryFontSizeDelta) > 0.001 else { return }
        temporaryFontSizeDelta = nextDelta
        applyAppearanceToSurface(forceLayout: true)
    }

    func resetFont() {
        guard abs(temporaryFontSizeDelta) > 0.001 else { return }
        temporaryFontSizeDelta = 0
        applyAppearanceToSurface(forceLayout: true)
    }

    func setFontLigaturesEnabled(_ enabled: Bool) { appearanceStore.ligaturesEnabled = enabled; applyAppearanceToSurface(forceLayout: true) }
    func toggleFontLigatures() { setFontLigaturesEnabled(!appearanceStore.ligaturesEnabled) }
    func setVisualBellEnabled(_ enabled: Bool) { appearanceStore.visualBell = enabled; applyAppearanceToSurface() }
    func toggleVisualBell() { setVisualBellEnabled(!appearanceStore.visualBell) }
    func setOSC52Policy(_ policy: TerminalOSC52Policy) { appearanceStore.osc52Policy = policy; applyAppearanceToSurface() }
    func toggleAllowOSC52Clipboard() { setOSC52Policy(appearanceStore.osc52Policy == .block ? .allow : .block) }

    func observeAppearanceStore() {
        withObservationTracking {
            _ = appearanceStore.version
        } onChange: { [weak self] in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.handleAppearanceStoreDidChange() }
            } else {
                Task { @MainActor [weak self] in self?.handleAppearanceStoreDidChange() }
            }
        }
    }

    private func handleAppearanceStoreDidChange() {
        observeAppearanceStore()
        applyAppearanceToSurface()
    }

    func applyAppearanceToSurface(forceLayout: Bool = false) {
        MacTerminalConfigurationSync.apply(
            to: terminal,
            store: appearanceStore,
            temporaryFontSizeDelta: temporaryFontSizeDelta,
            isDarkAppearance: isDarkAppearance,
            forceLayout: forceLayout
        )
    }
}
