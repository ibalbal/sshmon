import AppKit
import Foundation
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
        guard fontLigaturesEnabled != enabled || terminal.fontLigaturesEnabled != enabled else { return }
        fontLigaturesEnabled = enabled
        terminal.fontLigaturesEnabled = enabled
        terminal.performSurfaceActivationRefresh(forceFullRedraw: true)
        if let companions = _splitContainer?.companions {
            for companion in companions where companion.fontLigaturesEnabled != enabled {
                companion.fontLigaturesEnabled = enabled
                companion.terminal.fontLigaturesEnabled = enabled
                companion.terminal.performSurfaceActivationRefresh(forceFullRedraw: true)
            }
        }
        if !isDemo {
            SSHTerminalAppearance.savePreferredFontLigaturesEnabled(enabled)
            NotificationCenter.default.post(name: Self.preferencesDidChangeNotification, object: self)
        }
    }

    func toggleFontLigatures() {
        setFontLigaturesEnabled(!fontLigaturesEnabled)
    }

    func selectScrollbackLimit(_ nextLimit: Int) {
        let clamped = SSHTerminalAppearance.clampScrollbackLimit(nextLimit)
        guard scrollbackLimit != clamped || terminal.getTerminal().options.scrollback != clamped else { return }
        scrollbackLimit = clamped
        terminal.changeScrollback(clamped)
        if let companions = _splitContainer?.companions {
            for companion in companions where companion.scrollbackLimit != clamped {
                companion.scrollbackLimit = clamped
                companion.terminal.changeScrollback(clamped)
            }
        }
        if !isDemo {
            SSHTerminalAppearance.savePreferredScrollbackLimit(clamped)
            NotificationCenter.default.post(name: Self.preferencesDidChangeNotification, object: self)
        }
    }

    func setOSC52Policy(_ policy: TerminalOSC52Policy) {
        guard osc52Policy != policy || terminal.osc52Policy != policy else { return }
        osc52Policy = policy
        terminal.osc52Policy = policy
        if policy == .block {
            overlayState.pendingOSC52Clipboard = nil
        }
        if let companions = _splitContainer?.companions {
            for companion in companions where companion.osc52Policy != policy {
                companion.osc52Policy = policy
                companion.terminal.osc52Policy = policy
                if policy == .block {
                    companion.overlayState.pendingOSC52Clipboard = nil
                }
            }
        }
        if !isDemo {
            SSHTerminalAppearance.savePreferredOSC52Policy(policy)
            NotificationCenter.default.post(name: Self.preferencesDidChangeNotification, object: self)
        }
    }

    func setVisualBellEnabled(_ enabled: Bool) {
        guard visualBellEnabled != enabled || terminal.visualBellEnabled != enabled else { return }
        visualBellEnabled = enabled
        terminal.visualBellEnabled = enabled
        if let companions = _splitContainer?.companions {
            for companion in companions where companion.visualBellEnabled != enabled {
                companion.visualBellEnabled = enabled
                companion.terminal.visualBellEnabled = enabled
            }
        }
        if !isDemo {
            SSHTerminalAppearance.savePreferredVisualBellEnabled(enabled)
            NotificationCenter.default.post(name: Self.preferencesDidChangeNotification, object: self)
        }
    }

    func toggleVisualBell() {
        setVisualBellEnabled(!visualBellEnabled)
    }

    func setShellIntegrationAutoInject(_ enabled: Bool) {
        guard shellIntegrationAutoInject != enabled else { return }
        shellIntegrationAutoInject = enabled
        if enabled && status == .connected && !hasReceivedNativeOSC133 && !hasInjectedShellIntegration {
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
        let next = min(22, max(10, fontSize + amount))
        guard next != fontSize else { return }
        fontSize = next
        terminal.font = SSHTerminalAppearance.resolvedFont(family: fontFamily, size: fontSize)
        if let companions = _splitContainer?.companions {
            for companion in companions where companion.fontSize != next {
                companion.fontSize = next
                companion.terminal.font = SSHTerminalAppearance.resolvedFont(family: companion.fontFamily, size: next)
                companion.refreshDimensions()
            }
        }
        if !isDemo {
            SSHTerminalAppearance.savePreferredFontSize(fontSize)
            NotificationCenter.default.post(name: Self.preferencesDidChangeNotification, object: self)
        }
        refreshDimensions()
    }

    func resetFont() {
        changeFont(by: SSHTerminalAppearance.defaultFontSize - fontSize)
    }

    func selectTheme(_ next: TerminalColorTheme) {
        guard colorTheme != next else { return }
        colorTheme = next
        if let companions = _splitContainer?.companions {
            for companion in companions where companion.colorTheme != next {
                companion.colorTheme = next
                companion.refreshAppearance()
            }
        }
        if !isDemo {
            SSHTerminalAppearance.savePreferredTheme(next)
            NotificationCenter.default.post(name: Self.preferencesDidChangeNotification, object: self)
        }
        refreshAppearance()
    }

    func selectFontFamily(_ next: String) {
        guard fontFamily != next else { return }
        fontFamily = next
        terminal.font = SSHTerminalAppearance.resolvedFont(family: next, size: fontSize)
        if let companions = _splitContainer?.companions {
            for companion in companions where companion.fontFamily != next {
                companion.fontFamily = next
                companion.terminal.font = SSHTerminalAppearance.resolvedFont(family: next, size: companion.fontSize)
                companion.refreshDimensions()
            }
        }
        if !isDemo {
            SSHTerminalAppearance.savePreferredFontFamily(next)
            NotificationCenter.default.post(name: Self.preferencesDidChangeNotification, object: self)
        }
        refreshDimensions()
    }

    func syncSharedPreferences() {
        let savedSize = SSHTerminalAppearance.preferredFontSize()
        let savedTheme = SSHTerminalAppearance.preferredTheme()
        let savedFamily = SSHTerminalAppearance.preferredFontFamily()
        let savedLigatures = SSHTerminalAppearance.preferredFontLigaturesEnabled()
        let savedScrollback = SSHTerminalAppearance.preferredScrollbackLimit()
        let savedVisualBell = SSHTerminalAppearance.preferredVisualBellEnabled()
        let savedShellHook = SSHTerminalAppearance.preferredShellIntegrationAutoInject()
        let savedOSC52Policy = SSHTerminalAppearance.preferredOSC52Policy()
        let savedMeta = SSHTerminalAppearance.preferredOptionAsMeta()
        let savedConfirmPaste = SSHTerminalAppearance.preferredConfirmMultilinePaste()
        let savedCopyOnSelect = SSHTerminalAppearance.preferredCopyOnSelect()
        let savedAllowMouseReporting = SSHTerminalAppearance.preferredAllowMouseReporting()
        let savedRightClickMouseReporting = SSHTerminalAppearance.preferredRightClickMouseReporting()
        let savedAutoReconnect = SSHTerminalAppearance.preferredAutoReconnect()
        let savedAntiIdle = SSHTerminalAppearance.preferredAntiIdleEnabled()
        let savedMetal = Self.preferredMetalRendererEnabled(
            hardwareSupported: metalDeviceAvailableOverrideForTesting ?? Self.isMetalHardwareSupported
        )
        var fontChanged = false
        if fontSize != savedSize { fontSize = savedSize; fontChanged = true }
        if fontFamily != savedFamily { fontFamily = savedFamily; fontChanged = true }
        if fontLigaturesEnabled != savedLigatures {
            fontLigaturesEnabled = savedLigatures
            terminal.fontLigaturesEnabled = savedLigatures
            fontChanged = true
        }
        if fontChanged {
            terminal.font = SSHTerminalAppearance.resolvedFont(family: fontFamily, size: fontSize)
            refreshDimensions()
        }
        if scrollbackLimit != savedScrollback {
            scrollbackLimit = savedScrollback
            terminal.changeScrollback(savedScrollback)
        }
        if visualBellEnabled != savedVisualBell {
            visualBellEnabled = savedVisualBell
            terminal.visualBellEnabled = savedVisualBell
        }
        if shellIntegrationAutoInject != savedShellHook {
            shellIntegrationAutoInject = savedShellHook
        }
        if osc52Policy != savedOSC52Policy {
            osc52Policy = savedOSC52Policy
            terminal.osc52Policy = savedOSC52Policy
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
        if autoReconnectEnabled != savedAutoReconnect {
            autoReconnectEnabled = savedAutoReconnect
            if !savedAutoReconnect { cancelAutoReconnectState() }
        }
        if antiIdleEnabled != savedAntiIdle {
            antiIdleEnabled = savedAntiIdle
            if savedAntiIdle { startAntiIdleIfNeeded() } else { stopAntiIdle() }
        }
        if metalRendererEnabled != savedMetal {
            metalRendererEnabled = savedMetal
            terminal.metalRendererEnabled = savedMetal
            applyMetalRendererPreference()
        }
        if colorTheme != savedTheme {
            colorTheme = savedTheme
            refreshAppearance()
        }
    }

    func refreshAppearance(isDark: Bool? = nil) {
        let dark = isDark ?? AppAppearanceStore.shared.resolvedIsDark(for: terminal)
        SSHTerminalAppearance.applyColors(to: terminal, theme: colorTheme, isDark: dark)
        if let companions = _splitContainer?.companions {
            for companion in companions {
                companion.refreshAppearance(isDark: dark)
            }
        }
    }
}
