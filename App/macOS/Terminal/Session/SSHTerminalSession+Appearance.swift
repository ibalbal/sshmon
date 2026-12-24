import AppKit
import Foundation
import Observation
import SSHMonCore

extension SSHTerminalSession {
    // MARK: - Single-Source Read-Only Projections from `TerminalAppearanceStore`

    var fontFamily: String { SSHTerminalAppearance.normalizedFontFamily(appearanceStore.fontFamily) }
    var fontSize: CGFloat {
        SSHTerminalAppearance.effectiveFontSize(baseSize: appearanceStore.fontSize, delta: host.temporaryFontSizeDelta)
    }
    var lineHeightMultiplier: CGFloat { CGFloat(appearanceStore.lineHeightMultiplier) }
    var fontLigaturesEnabled: Bool { appearanceStore.ligaturesEnabled }
    var scrollbackLimit: Int { appearanceStore.scrollbackLines }
    var visualBellEnabled: Bool { appearanceStore.visualBell }
    var osc52Policy: TerminalOSC52Policy { appearanceStore.osc52Policy }
    var cursorStyle: TerminalCursorStyle { appearanceStore.cursorStyle }

    // MARK: - Unified Appearance & Configuration Sync (`MacTerminalConfigurationSync`)

    func setFontLigaturesEnabled(_ enabled: Bool) {
        appearanceStore.ligaturesEnabled = enabled
        syncAppearanceFromStore()
    }

    func toggleFontLigatures() {
        setFontLigaturesEnabled(!appearanceStore.ligaturesEnabled)
    }

    func selectScrollbackLimit(_ nextLimit: Int) {
        appearanceStore.scrollbackLines = nextLimit
        syncAppearanceFromStore()
    }

    func setOSC52Policy(_ policy: TerminalOSC52Policy) {
        appearanceStore.osc52Policy = policy
        syncAppearanceFromStore()
    }

    func setVisualBellEnabled(_ enabled: Bool) {
        appearanceStore.visualBell = enabled
        syncAppearanceFromStore()
    }

    func toggleVisualBell() {
        setVisualBellEnabled(!appearanceStore.visualBell)
    }

    func setShellIntegrationAutoInject(_ enabled: Bool) {
        guard shellIntegrationAutoInject != enabled else { return }
        shellIntegrationAutoInject = enabled
        if enabled && canSubmitShellCommand && !hasInjectedShellIntegration {
            injectShellIntegrationHook(silentToast: false)
        }
        if let companions = _splitContainer?.companions {
            for companion in companions where companion.shellIntegrationAutoInject != enabled {
                companion.shellIntegrationAutoInject = enabled
            }
        }
        if !isDemo {
            SSHTerminalAppearance.savePreferredShellIntegrationAutoInject(enabled, defaults: appearanceStore.defaults)
            NotificationCenter.default.post(name: Self.preferencesDidChangeNotification, object: self)
        }
    }

    func toggleShellIntegrationAutoInject() {
        setShellIntegrationAutoInject(!shellIntegrationAutoInject)
    }

    func selectPersistentSessionMode(_ mode: TerminalPersistentSessionMode, saveAsServerDefault: Bool = true) {
        if persistentSessionMode != mode {
            persistentSessionMode = mode
        }
        if let companions = _splitContainer?.companions {
            for companion in companions where companion.server.id == server.id && companion.persistentSessionMode != mode {
                companion.persistentSessionMode = mode
            }
        }
        if !isDemo && saveAsServerDefault {
            TerminalShellIntegration.savePreferredPersistentSessionMode(mode, for: server.id, defaults: appearanceStore.defaults)
        }
    }

    func changeFont(by amount: CGFloat) { host.changeFont(by: amount) }

    func resetFont() { host.resetFont() }

    func selectTheme(_ next: TerminalColorTheme) {
        appearanceStore.themeIDLight = next.rawValue
        appearanceStore.themeIDDark = next.rawValue
        syncAppearanceFromStore()
    }

    func selectFontFamily(_ next: String) {
        appearanceStore.fontFamily = SSHTerminalAppearance.normalizedFontFamily(next)
        syncAppearanceFromStore()
    }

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
        syncAppearanceFromStore()
    }

    func syncAppearanceFromStore() {
        let dark = resolvedAppIsDark()
        if appearanceStore.osc52Policy == .block, host.overlay.pendingOSC52Clipboard != nil {
            host.overlay.pendingOSC52Clipboard = nil
        }
        let nextTheme = SSHTerminalAppearance.resolvedTheme(from: appearanceStore, isDark: dark)
        if colorTheme != nextTheme { colorTheme = nextTheme }
        if canvasState.colorTheme != nextTheme { canvasState.colorTheme = nextTheme }

        applyCurrentConfiguration(isDark: dark, forceLayout: false)
    }

    /// Shell-integration injection is SSH-only. The shared input flags live on the host.
    func syncPlatformPreferences() {
        let savedShellHook = SSHTerminalAppearance.preferredShellIntegrationAutoInject(defaults: appearanceStore.defaults)
        if shellIntegrationAutoInject != savedShellHook { shellIntegrationAutoInject = savedShellHook }
    }

    func resolvedAppIsDark() -> Bool {
        if let explicit = lastExplicitIsDarkAppearance {
            return explicit
        }
        return AppAppearanceStore.shared.resolvedIsDark(for: terminal.window?.contentView)
    }

    func refreshAppearance(isDark: Bool? = nil) {
        if let isDark {
            lastExplicitIsDarkAppearance = isDark
        }
        let dark = isDark ?? resolvedAppIsDark()
        let resolvedTheme = SSHTerminalAppearance.resolvedTheme(from: appearanceStore, isDark: dark)
        if colorTheme != resolvedTheme { colorTheme = resolvedTheme }
        if canvasState.colorTheme != resolvedTheme { canvasState.colorTheme = resolvedTheme }
        applyCurrentConfiguration(isDark: dark, forceLayout: false)
        if let companions = _splitContainer?.companions {
            for companion in companions {
                companion.refreshAppearance(isDark: isDark)
            }
        }
    }

    func applyCurrentConfiguration(isDark: Bool? = nil, forceLayout: Bool) {
        MacTerminalConfigurationSync.apply(
            to: terminal,
            store: appearanceStore,
            temporaryFontSizeDelta: host.temporaryFontSizeDelta,
            isDarkAppearance: isDark ?? resolvedAppIsDark(),
            forceLayout: forceLayout
        )
        refreshDimensions()
    }
}
