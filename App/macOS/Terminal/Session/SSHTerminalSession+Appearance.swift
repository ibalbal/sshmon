import AppKit
import Foundation

extension SSHTerminalSession {
    // MARK: - Font, Theme, Metal & Shared Preferences

    func setMetalRendererEnabled(_ enabled: Bool) {
        if metalRendererEnabled != enabled {
            metalRendererEnabled = enabled
        }
        terminal.metalRendererEnabled = enabled
        applyMetalRendererPreference()
        if let companions = _splitContainer?.companions {
            for companion in companions {
                if companion.metalRendererEnabled != enabled {
                    companion.metalRendererEnabled = enabled
                }
                companion.terminal.metalRendererEnabled = enabled
                companion.applyMetalRendererPreference()
            }
        }
        if !isDemo {
            Self.savePreferredMetalRendererEnabled(enabled)
            NotificationCenter.default.post(name: Self.preferencesDidChangeNotification, object: self)
        }
    }

    func toggleMetalRenderer() {
        setMetalRendererEnabled(!metalRendererEnabled)
    }

    func applyMetalRendererPreference() {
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
        let savedMeta = SSHTerminalAppearance.preferredOptionAsMeta()
        let savedConfirmPaste = SSHTerminalAppearance.preferredConfirmMultilinePaste()
        let savedCopyOnSelect = SSHTerminalAppearance.preferredCopyOnSelect()
        let savedAllowOSC52 = SSHTerminalAppearance.preferredAllowOSC52Clipboard()
        let savedAllowMouseReporting = SSHTerminalAppearance.preferredAllowMouseReporting()
        let savedRightClickMouseReporting = SSHTerminalAppearance.preferredRightClickMouseReporting()
        let savedAutoReconnect = SSHTerminalAppearance.preferredAutoReconnect()
        let savedAntiIdle = SSHTerminalAppearance.preferredAntiIdleEnabled()
        let savedMetal = Self.preferredMetalRendererEnabled()
        var fontChanged = false
        if fontSize != savedSize { fontSize = savedSize; fontChanged = true }
        if fontFamily != savedFamily { fontFamily = savedFamily; fontChanged = true }
        if fontChanged {
            terminal.font = SSHTerminalAppearance.resolvedFont(family: fontFamily, size: fontSize)
            refreshDimensions()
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
        if allowOSC52Clipboard != savedAllowOSC52 {
            allowOSC52Clipboard = savedAllowOSC52
            terminal.allowOSC52ClipboardEnabled = savedAllowOSC52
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
