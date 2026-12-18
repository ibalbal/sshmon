import AppKit
import Foundation
import Observation
import SSHMonCore

extension SSHTerminalSession {
    // MARK: - Font, Theme, Metal, Ligatures, Scrollback, OSC 52 Policy & Visual Bell

    func setMetalRendererEnabled(_ enabled: Bool) {
        let hwSupported = metalDeviceAvailableOverrideForTesting ?? Self.isMetalHardwareSupported
        let effective = enabled && hwSupported
        if metalRendererEnabled != effective {
            metalRendererEnabled = effective
        }
        terminal.metalRendererEnabled = effective
        if enabled && !hwSupported && message.isEmpty {
            message = "Metal 硬件渲染不可用，已自动回退 CoreGraphics。"
        }
        applyMetalRendererPreference()
        if let companions = _splitContainer?.companions {
            for companion in companions {
                companion.metalDeviceAvailableOverrideForTesting = metalDeviceAvailableOverrideForTesting
                if companion.metalRendererEnabled != effective {
                    companion.metalRendererEnabled = effective
                }
                companion.terminal.metalRendererEnabled = effective
                companion.applyMetalRendererPreference()
            }
        }
        if !isDemo {
            Self.savePreferredMetalRendererEnabled(effective)
            NotificationCenter.default.post(name: Self.preferencesDidChangeNotification, object: self)
        }
    }

    func toggleMetalRenderer() {
        setMetalRendererEnabled(!metalRendererEnabled)
    }

    func applyMetalRendererPreference() {
        let hwSupported = metalDeviceAvailableOverrideForTesting ?? Self.isMetalHardwareSupported
        if metalRendererEnabled && !hwSupported {
            metalRendererEnabled = false
            terminal.metalRendererEnabled = false
            #if canImport(MetalKit)
            try? terminal.setUseMetal(false)
            terminal.performSurfaceActivationRefresh(forceFullRedraw: true)
            #endif
            if message.isEmpty {
                message = "Metal 硬件渲染不可用，已自动回退 CoreGraphics。"
            }
            return
        }

        terminal.metalRendererEnabled = metalRendererEnabled
        #if canImport(MetalKit)
        if metalRendererEnabled {
            guard terminal.window != nil else { return }
            if isDemo && SSHMonMacApp.demoMode && CommandLine.arguments.contains("--snapshot") {
                return
            }
            do {
                try terminal.setUseMetal(true)
                terminal.performSurfaceActivationRefresh(forceFullRedraw: true)
            } catch {
                metalRendererEnabled = false
                terminal.metalRendererEnabled = false
                try? terminal.setUseMetal(false)
                terminal.performSurfaceActivationRefresh(forceFullRedraw: true)
                if message.isEmpty {
                    message = "Metal 硬件渲染不可用，已自动回退 CoreGraphics。"
                }
            }
        } else if terminal.isUsingMetalRenderer {
            do {
                try terminal.setUseMetal(false)
                terminal.performSurfaceActivationRefresh(forceFullRedraw: true)
            } catch {
                // Already using CoreGraphics fallback
            }
        }
        #endif
    }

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
        if enabled && canSubmitShellCommand && !hasReceivedNativeOSC133 && !hasInjectedShellIntegration {
            injectShellIntegrationHook(silentToast: false)
        }
        if let companions = _splitContainer?.companions {
            for companion in companions where companion.shellIntegrationAutoInject != enabled {
                companion.shellIntegrationAutoInject = enabled
            }
        }
        if !isDemo {
            SSHTerminalAppearance.savePreferredShellIntegrationAutoInject(enabled)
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
            TerminalShellIntegration.savePreferredPersistentSessionMode(mode, for: server.id)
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
        guard nextEffective != fontSize || nextDelta != temporaryFontSizeDelta else { return }
        temporaryFontSizeDelta = nextDelta
        fontSize = nextEffective
        terminal.font = SSHTerminalAppearance.resolvedFont(family: fontFamily, size: fontSize)
        refreshDimensions()
    }

    func resetFont() {
        let target = SSHTerminalAppearance.effectiveFontSize(baseSize: appearanceStore.fontSize, delta: 0)
        guard temporaryFontSizeDelta != 0 || fontSize != target else { return }
        temporaryFontSizeDelta = 0
        fontSize = target
        terminal.font = SSHTerminalAppearance.resolvedFont(family: fontFamily, size: fontSize)
        refreshDimensions()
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
        syncAppearanceFromStore()
    }

    func syncAppearanceFromStore() {
        var needsFontUpdate = false
        var needsDimensionsRefresh = false

        let nextFamily = appearanceStore.fontFamily
        if fontFamily != nextFamily {
            fontFamily = nextFamily
            needsFontUpdate = true
        }

        let nextFontSize = SSHTerminalAppearance.effectiveFontSize(
            baseSize: appearanceStore.fontSize,
            delta: temporaryFontSizeDelta
        )
        if fontSize != nextFontSize {
            fontSize = nextFontSize
            needsFontUpdate = true
        }

        if needsFontUpdate {
            terminal.font = SSHTerminalAppearance.resolvedFont(family: fontFamily, size: fontSize)
            needsDimensionsRefresh = true
        }

        let nextStoreLineHeight = appearanceStore.lineHeightMultiplier
        if nextStoreLineHeight != lastAppliedStoreLineHeight {
            lastAppliedStoreLineHeight = nextStoreLineHeight
            let nextCGLineHeight = CGFloat(nextStoreLineHeight)
            if lineHeightMultiplier != nextCGLineHeight {
                lineHeightMultiplier = nextCGLineHeight
            }
            if abs(terminal.lineHeightMultiplier - nextCGLineHeight) > 0.0001 {
                terminal.lineHeightMultiplier = nextCGLineHeight
                needsDimensionsRefresh = true
            }
        }

        let nextLigatures = appearanceStore.ligaturesEnabled
        if fontLigaturesEnabled != nextLigatures || terminal.fontLigaturesEnabled != nextLigatures {
            fontLigaturesEnabled = nextLigatures
            terminal.fontLigaturesEnabled = nextLigatures
            terminal.performSurfaceActivationRefresh(forceFullRedraw: true)
        }

        let nextScrollback = appearanceStore.scrollbackLines
        if scrollbackLimit != nextScrollback || terminal.getTerminal().options.scrollback != nextScrollback {
            scrollbackLimit = nextScrollback
            terminal.changeScrollback(nextScrollback)
        }

        let nextVisualBell = appearanceStore.visualBell
        if visualBellEnabled != nextVisualBell {
            visualBellEnabled = nextVisualBell
        }
        if terminal.visualBellEnabled != nextVisualBell {
            terminal.visualBellEnabled = nextVisualBell
        }

        let nextOSC52 = appearanceStore.osc52Policy
        if osc52Policy != nextOSC52 {
            osc52Policy = nextOSC52
        }
        if terminal.osc52Policy != nextOSC52 {
            terminal.osc52Policy = nextOSC52
        }
        if nextOSC52 == .block, overlayState.pendingOSC52Clipboard != nil {
            overlayState.pendingOSC52Clipboard = nil
        }

        let nextCursorStyle = appearanceStore.cursorStyle
        if nextCursorStyle != lastAppliedStoreCursorStyle {
            lastAppliedStoreCursorStyle = nextCursorStyle
            if cursorStyle != nextCursorStyle {
                cursorStyle = nextCursorStyle
            }
            terminal.getTerminal().setCursorStyle(SSHTerminalAppearance.swiftTermCursorStyle(for: nextCursorStyle))
        }

        let dark = resolvedAppIsDark()
        let nextTheme = SSHTerminalAppearance.resolvedTheme(from: appearanceStore, isDark: dark)
        if colorTheme != nextTheme || terminal.appliedColorKey?.theme != nextTheme {
            if colorTheme != nextTheme {
                colorTheme = nextTheme
            }
            SSHTerminalAppearance.applyColors(to: terminal, theme: nextTheme, isDark: dark)
        }

        if needsDimensionsRefresh {
            refreshDimensions()
        }
    }

    func syncPlatformPreferences() {
        let savedShellHook = SSHTerminalAppearance.preferredShellIntegrationAutoInject()
        let savedMeta = SSHTerminalAppearance.preferredOptionAsMeta()
        let savedConfirmPaste = SSHTerminalAppearance.preferredConfirmMultilinePaste()
        let savedCopyOnSelect = SSHTerminalAppearance.preferredCopyOnSelect()
        let savedAllowMouseReporting = SSHTerminalAppearance.preferredAllowMouseReporting()
        let savedRightClickMouseReporting = SSHTerminalAppearance.preferredRightClickMouseReporting()
        let savedMetal = Self.preferredMetalRendererEnabled(
            hardwareSupported: metalDeviceAvailableOverrideForTesting ?? Self.isMetalHardwareSupported
        )
        if shellIntegrationAutoInject != savedShellHook {
            shellIntegrationAutoInject = savedShellHook
        }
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
        if metalRendererEnabled != savedMetal {
            metalRendererEnabled = savedMetal
            terminal.metalRendererEnabled = savedMetal
            applyMetalRendererPreference()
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
        if colorTheme != resolvedTheme {
            colorTheme = resolvedTheme
        }
        SSHTerminalAppearance.applyColors(to: terminal, theme: resolvedTheme, isDark: dark)
        if let companions = _splitContainer?.companions {
            for companion in companions {
                companion.refreshAppearance(isDark: isDark)
            }
        }
    }
}
