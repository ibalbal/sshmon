import AppKit
import Foundation
import Observation
import SSHMonCore

extension SSHTerminalSession {
    // MARK: - Single-Source Read-Only Projections from `TerminalAppearanceStore`

    var fontFamily: String { SSHTerminalAppearance.normalizedFontFamily(appearanceStore.fontFamily) }
    var fontSize: CGFloat {
        SSHTerminalAppearance.effectiveFontSize(baseSize: appearanceStore.fontSize, delta: temporaryFontSizeDelta)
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

    func changeFont(by amount: CGFloat) {
        let baseSize = CGFloat(appearanceStore.fontSize)
        let currentEffective = SSHTerminalAppearance.effectiveFontSize(
            baseSize: appearanceStore.fontSize,
            delta: temporaryFontSizeDelta
        )
        let nextEffective = SSHTerminalAppearance.effectiveFontSize(
            baseSize: Double(currentEffective),
            delta: amount
        )
        let nextDelta = nextEffective - baseSize
        guard abs(nextDelta - temporaryFontSizeDelta) > 0.001 else { return }
        temporaryFontSizeDelta = nextDelta
        applyCurrentConfiguration(forceLayout: true)
    }

    func resetFont() {
        guard abs(temporaryFontSizeDelta) > 0.001 else { return }
        temporaryFontSizeDelta = 0
        applyCurrentConfiguration(forceLayout: true)
    }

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
        if appearanceStore.osc52Policy == .block, overlayState.pendingOSC52Clipboard != nil {
            overlayState.pendingOSC52Clipboard = nil
        }
        let nextTheme = SSHTerminalAppearance.resolvedTheme(from: appearanceStore, isDark: dark)
        if colorTheme != nextTheme { colorTheme = nextTheme }
        if canvasState.colorTheme != nextTheme { canvasState.colorTheme = nextTheme }

        applyCurrentConfiguration(isDark: dark, forceLayout: false)
    }

    func syncPlatformPreferences() {
        let savedShellHook = SSHTerminalAppearance.preferredShellIntegrationAutoInject(defaults: appearanceStore.defaults)
        let savedMeta = SSHTerminalAppearance.preferredOptionAsMeta(defaults: appearanceStore.defaults)
        let savedConfirmPaste = SSHTerminalAppearance.preferredConfirmMultilinePaste(defaults: appearanceStore.defaults)
        let savedCopyOnSelect = SSHTerminalAppearance.preferredCopyOnSelect(defaults: appearanceStore.defaults)
        let savedAllowMouseReporting = SSHTerminalAppearance.preferredAllowMouseReporting(defaults: appearanceStore.defaults)
        let savedRightClickMouseReporting = SSHTerminalAppearance.preferredRightClickMouseReporting(defaults: appearanceStore.defaults)
        if shellIntegrationAutoInject != savedShellHook { shellIntegrationAutoInject = savedShellHook }
        if optionAsMeta != savedMeta {
            optionAsMeta = savedMeta
            terminal.optionAsMetaKey = savedMeta
        }
        if confirmMultilinePaste != savedConfirmPaste {
            confirmMultilinePaste = savedConfirmPaste
            terminal.confirmMultilinePasteEnabled = savedConfirmPaste
        }
        if copyOnSelect != savedCopyOnSelect {
            copyOnSelect = savedCopyOnSelect
            terminal.copyOnSelectEnabled = savedCopyOnSelect
        }
        if allowMouseReporting != savedAllowMouseReporting {
            allowMouseReporting = savedAllowMouseReporting
            terminal.allowMouseReporting = savedAllowMouseReporting
        }
        if allowRightClickMouseReporting != savedRightClickMouseReporting {
            allowRightClickMouseReporting = savedRightClickMouseReporting
            terminal.allowRightClickMouseReporting = savedRightClickMouseReporting
        }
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

    private func applyCurrentConfiguration(isDark: Bool? = nil, forceLayout: Bool) {
        MacTerminalConfigurationSync.apply(
            to: terminal,
            store: appearanceStore,
            temporaryFontSizeDelta: temporaryFontSizeDelta,
            isDarkAppearance: isDark ?? resolvedAppIsDark(),
            forceLayout: forceLayout
        )
        refreshDimensions()
    }
}
