import AppKit
import CoreText
import Foundation
import SwiftTerm

enum SSHTerminalAppearance {
    static let defaultFontSize: CGFloat = 13
    static let lineHeight: CGFloat = 1.12
    static let autoFontID = "auto"
    static let systemMonoID = "sf_mono"

    static let defaultScrollbackLimit = 10_000
    static let minScrollbackLimit = 5_000
    static let maxScrollbackLimit = 100_000
    static let scrollbackLimitOptions: [Int] = [5_000, 10_000, 25_000, 50_000, 100_000]

    private static let fontSizeKey = "terminal.fontSize.v1"
    private static let optionAsMetaKey = "terminal.optionAsMeta.v1"
    private static let confirmMultilinePasteKey = "terminal.confirmMultilinePaste.v1"
    private static let copyOnSelectKey = "terminal.copyOnSelect.v1"
    private static let allowOSC52ClipboardKey = "terminal.allowOSC52Clipboard.v1"
    private static let osc52PolicyKey = "terminal.osc52Policy.v1"
    private static let allowMouseReportingKey = "terminal.allowMouseReporting.v1"
    private static let rightClickMouseReportingKey = "terminal.rightClickMouseReporting.v1"
    private static let autoReconnectKey = "terminal.autoReconnect.v1"
    private static let antiIdleEnabledKey = "terminal.antiIdle.v1"
    private static let themeKey = "terminal.colorTheme.v1"
    private static let fontFamilyKey = "terminal.fontFamily.v1"
    private static let fontLigaturesKey = "terminal.fontLigatures.v1"
    private static let scrollbackLimitKey = "terminal.scrollbackLimit.v1"
    private static let visualBellKey = "terminal.visualBell.v1"
    private static let shellIntegrationAutoInjectKey = "terminal.shellIntegrationAutoInject.v1"

    /// Strictly 1-cell monospace Nerd Fonts for Powerlevel10k / Oh My Zsh / modern CLIs.
    /// Non-Mono Nerd Font families (e.g. "MesloLGS Nerd Font", "Hack Nerd Font") use 2-cell
    /// wide proportional icons (`isFixedPitch == false`) that overflow adjacent terminal columns,
    /// so they must never be used as primary or fallback cascade fonts.
    private static let preferredNerdFontCandidates: [String] = [
        "MesloLGS NF",
        "MesloLGS Nerd Font Mono",
        "JetBrainsMono Nerd Font Mono",
        "Hack Nerd Font Mono",
        "FiraCode Nerd Font Mono",
        "CaskaydiaCove Nerd Font Mono",
        "Maple Mono NF",
        "Sarasa Term SC Nerd",
        "Symbols Nerd Font Mono"
    ]

    private static let legacyNonMonoUpgrades: [String: String] = [
        "MesloLGS Nerd Font": "MesloLGS NF",
        "JetBrainsMono Nerd Font": "JetBrainsMono Nerd Font Mono",
        "Hack Nerd Font": "Hack Nerd Font Mono",
        "FiraCode Nerd Font": "FiraCode Nerd Font Mono",
        "CaskaydiaCove Nerd Font": "CaskaydiaCove Nerd Font Mono"
    ]

    struct FontOption: Identifiable, Equatable {
        let id: String
        let title: String
    }

    @MainActor private static var cachedFontOptions: [FontOption]?

    @MainActor static func availableFontOptions() -> [FontOption] {
        if let cachedFontOptions {
            return cachedFontOptions
        }
        var options: [FontOption] = [
            FontOption(id: autoFontID, title: "自动适配（优先 p10k / Nerd Font）"),
            FontOption(id: systemMonoID, title: "SF Mono（系统等宽）")
        ]
        let availableFamilies = Set(NSFontManager.shared.availableFontFamilies)
        var seen = Set<String>()
        for candidate in preferredNerdFontCandidates where availableFamilies.contains(candidate) && seen.insert(candidate).inserted {
            options.append(FontOption(id: candidate, title: "\(candidate)（适配 p10k 图标）"))
        }
        for builtin in ["Menlo", "Monaco"] where availableFamilies.contains(builtin) && seen.insert(builtin).inserted {
            options.append(FontOption(id: builtin, title: builtin))
        }
        cachedFontOptions = options
        return options
    }

    static func clampScrollbackLimit(_ raw: Int) -> Int {
        min(maxScrollbackLimit, max(minScrollbackLimit, raw))
    }

    static func preferredScrollbackLimit(defaults: UserDefaults? = .standard) -> Int {
        guard let raw = defaults?.object(forKey: scrollbackLimitKey) as? Int else {
            return defaultScrollbackLimit
        }
        return clampScrollbackLimit(raw)
    }

    static func savePreferredScrollbackLimit(_ limit: Int, defaults: UserDefaults? = .standard) {
        defaults?.set(clampScrollbackLimit(limit), forKey: scrollbackLimitKey)
    }

    static func preferredFontLigaturesEnabled(defaults: UserDefaults? = .standard) -> Bool {
        defaults?.object(forKey: fontLigaturesKey) as? Bool ?? true
    }

    static func savePreferredFontLigaturesEnabled(_ enabled: Bool, defaults: UserDefaults? = .standard) {
        defaults?.set(enabled, forKey: fontLigaturesKey)
    }

    static func preferredVisualBellEnabled(defaults: UserDefaults? = .standard) -> Bool {
        defaults?.object(forKey: visualBellKey) as? Bool ?? true
    }

    static func savePreferredVisualBellEnabled(_ enabled: Bool, defaults: UserDefaults? = .standard) {
        defaults?.set(enabled, forKey: visualBellKey)
    }

    static func preferredShellIntegrationAutoInject(defaults: UserDefaults? = .standard) -> Bool {
        defaults?.object(forKey: shellIntegrationAutoInjectKey) as? Bool ?? false
    }

    static func savePreferredShellIntegrationAutoInject(_ enabled: Bool, defaults: UserDefaults? = .standard) {
        defaults?.set(enabled, forKey: shellIntegrationAutoInjectKey)
    }

    static func preferredOSC52Policy(defaults: UserDefaults? = .standard) -> SSHTerminalSession.TerminalOSC52Policy {
        if let raw = defaults?.string(forKey: osc52PolicyKey),
           let policy = SSHTerminalSession.TerminalOSC52Policy(rawValue: raw) {
            return policy
        }
        if let legacyBool = defaults?.object(forKey: allowOSC52ClipboardKey) as? Bool {
            return legacyBool ? .allow : .block
        }
        return .allow
    }

    static func savePreferredOSC52Policy(
        _ policy: SSHTerminalSession.TerminalOSC52Policy,
        defaults: UserDefaults? = .standard
    ) {
        defaults?.set(policy.rawValue, forKey: osc52PolicyKey)
        defaults?.set(policy != .block, forKey: allowOSC52ClipboardKey)
    }

    static func preferredFontSize(defaults: UserDefaults? = .standard) -> CGFloat {
        guard let defaults, let raw = defaults.object(forKey: fontSizeKey) as? Double, raw.isFinite else {
            return defaultFontSize
        }
        return min(22, max(10, CGFloat(raw)))
    }

    static func savePreferredFontSize(_ size: CGFloat, defaults: UserDefaults? = .standard) {
        let clamped = size.isFinite ? min(22, max(10, size)) : defaultFontSize
        defaults?.set(Double(clamped), forKey: fontSizeKey)
    }

    static func preferredOptionAsMeta(defaults: UserDefaults? = .standard) -> Bool {
        defaults?.object(forKey: optionAsMetaKey) as? Bool ?? false
    }

    static func savePreferredOptionAsMeta(_ enabled: Bool, defaults: UserDefaults? = .standard) {
        defaults?.set(enabled, forKey: optionAsMetaKey)
    }

    static func preferredConfirmMultilinePaste(defaults: UserDefaults? = .standard) -> Bool {
        defaults?.object(forKey: confirmMultilinePasteKey) as? Bool ?? true
    }

    static func savePreferredConfirmMultilinePaste(_ enabled: Bool, defaults: UserDefaults? = .standard) {
        defaults?.set(enabled, forKey: confirmMultilinePasteKey)
    }

    static func preferredCopyOnSelect(defaults: UserDefaults? = .standard) -> Bool {
        defaults?.object(forKey: copyOnSelectKey) as? Bool ?? true
    }

    static func savePreferredCopyOnSelect(_ enabled: Bool, defaults: UserDefaults? = .standard) {
        defaults?.set(enabled, forKey: copyOnSelectKey)
    }

    static func preferredAllowOSC52Clipboard(defaults: UserDefaults? = .standard) -> Bool {
        preferredOSC52Policy(defaults: defaults) != .block
    }

    static func savePreferredAllowOSC52Clipboard(_ enabled: Bool, defaults: UserDefaults? = .standard) {
        savePreferredOSC52Policy(enabled ? .allow : .block, defaults: defaults)
    }

    static func preferredAllowMouseReporting(defaults: UserDefaults? = .standard) -> Bool {
        defaults?.object(forKey: allowMouseReportingKey) as? Bool ?? true
    }

    static func savePreferredAllowMouseReporting(_ enabled: Bool, defaults: UserDefaults? = .standard) {
        defaults?.set(enabled, forKey: allowMouseReportingKey)
    }

    static func preferredRightClickMouseReporting(defaults: UserDefaults? = .standard) -> Bool {
        defaults?.object(forKey: rightClickMouseReportingKey) as? Bool ?? false
    }

    static func savePreferredRightClickMouseReporting(_ enabled: Bool, defaults: UserDefaults? = .standard) {
        defaults?.set(enabled, forKey: rightClickMouseReportingKey)
    }

    static func preferredAutoReconnect(defaults: UserDefaults? = .standard) -> Bool {
        defaults?.object(forKey: autoReconnectKey) as? Bool ?? true
    }

    static func savePreferredAutoReconnect(_ enabled: Bool, defaults: UserDefaults? = .standard) {
        defaults?.set(enabled, forKey: autoReconnectKey)
    }

    static func preferredAntiIdleEnabled(defaults: UserDefaults? = .standard) -> Bool {
        defaults?.object(forKey: antiIdleEnabledKey) as? Bool ?? false
    }

    static func savePreferredAntiIdleEnabled(_ enabled: Bool, defaults: UserDefaults? = .standard) {
        defaults?.set(enabled, forKey: antiIdleEnabledKey)
    }

    static func preferredTheme(defaults: UserDefaults? = .standard) -> TerminalColorTheme {
        guard let raw = defaults?.string(forKey: themeKey), let theme = TerminalColorTheme(rawValue: raw) else {
            return .adaptive
        }
        return theme
    }

    static func savePreferredTheme(_ theme: TerminalColorTheme, defaults: UserDefaults? = .standard) {
        defaults?.set(theme.rawValue, forKey: themeKey)
    }

    static func preferredFontFamily(defaults: UserDefaults? = .standard) -> String {
        guard let saved = defaults?.string(forKey: fontFamilyKey) else {
            return autoFontID
        }
        return legacyNonMonoUpgrades[saved] ?? saved
    }

    static func savePreferredFontFamily(_ family: String, defaults: UserDefaults? = .standard) {
        defaults?.set(legacyNonMonoUpgrades[family] ?? family, forKey: fontFamilyKey)
    }

    @MainActor private static func instantiateMonospaceFont(family: String, size: CGFloat) -> NSFont? {
        if let managed = NSFontManager.shared.font(withFamily: family, traits: [], weight: 5, size: size),
           managed.isFixedPitch || family == "Symbols Nerd Font Mono" {
            return managed
        }
        if let named = NSFont(name: family, size: size),
           named.isFixedPitch || family == "Symbols Nerd Font Mono" {
            return named
        }
        return nil
    }

    @MainActor private static var resolvedFontCache: [String: NSFont] = [:]

    /// Builds a terminal font with a CoreText cascade list that includes installed
    /// 1-cell monospace Nerd Fonts (for Powerlevel10k / Oh My Zsh / CLI glyphs) and PingFang SC (for crisp Chinese).
    @MainActor static func resolvedFont(family: String, size: CGFloat) -> NSFont {
        let clampedSize = size.isFinite ? min(22, max(10, size)) : defaultFontSize
        let normalizedFamily = legacyNonMonoUpgrades[family] ?? family
        let cacheKey = "\(normalizedFamily)|\(Int(round(clampedSize * 100)))"
        if let cached = resolvedFontCache[cacheKey] {
            return cached
        }
        let availableFamilies = Set(NSFontManager.shared.availableFontFamilies)

        let baseFont: NSFont
        if normalizedFamily == systemMonoID {
            baseFont = .monospacedSystemFont(ofSize: clampedSize, weight: .regular)
        } else if normalizedFamily != autoFontID,
                  let explicit = instantiateMonospaceFont(family: normalizedFamily, size: clampedSize) {
            baseFont = explicit
        } else if let detectedNerd = preferredNerdFontCandidates.first(where: {
            $0 != "Symbols Nerd Font Mono"
                && availableFamilies.contains($0)
                && instantiateMonospaceFont(family: $0, size: clampedSize) != nil
        }), let nerdFont = instantiateMonospaceFont(family: detectedNerd, size: clampedSize) {
            baseFont = nerdFont
        } else {
            baseFont = .monospacedSystemFont(ofSize: clampedSize, weight: .regular)
        }

        var cascadeDescriptors: [NSFontDescriptor] = []
        for candidate in preferredNerdFontCandidates where availableFamilies.contains(candidate) && candidate != baseFont.familyName {
            if instantiateMonospaceFont(family: candidate, size: clampedSize) != nil {
                cascadeDescriptors.append(NSFontDescriptor(fontAttributes: [.family: candidate]))
            }
        }
        for cjkFamily in ["PingFang SC", "Hiragino Sans GB", "Heiti SC"] where availableFamilies.contains(cjkFamily) {
            cascadeDescriptors.append(NSFontDescriptor(fontAttributes: [.family: cjkFamily]))
        }
        let resolved: NSFont
        if cascadeDescriptors.isEmpty {
            resolved = baseFont
        } else {
            let descriptor = baseFont.fontDescriptor.addingAttributes([.cascadeList: cascadeDescriptors])
            resolved = NSFont(descriptor: descriptor, size: clampedSize) ?? baseFont
        }
        resolvedFontCache[cacheKey] = resolved
        return resolved
    }

    @MainActor static func apply(
        to terminal: SSHShellView,
        fontSize: CGFloat = defaultFontSize,
        fontFamily: String = autoFontID,
        fontLigatures: Bool = true,
        scrollbackLimit: Int? = nil,
        theme: TerminalColorTheme = .adaptive,
        isDark: Bool = true
    ) {
        terminal.lineHeightMultiplier = lineHeight
        terminal.fontLigaturesEnabled = fontLigatures
        terminal.font = resolvedFont(family: fontFamily, size: fontSize)
        terminal.clearsDefaultBackground = false
        terminal.disableFullRedrawOnAnyChanges = true
        terminal.layerContentsPlacement = .topLeft
        terminal.layerContentsRedrawPolicy = .duringViewResize
        terminal.useBrightColors = true
        let currentScrollback = terminal.getTerminal().options.scrollback
        let targetScrollback: Int
        if let scrollbackLimit {
            targetScrollback = clampScrollbackLimit(scrollbackLimit)
        } else {
            targetScrollback = max(currentScrollback, defaultScrollbackLimit)
        }
        if currentScrollback != targetScrollback {
            terminal.changeScrollback(targetScrollback)
        }
        applyColors(to: terminal, theme: theme, isDark: isDark)
        terminal.configureScrollIndicator()
    }

    @MainActor static func applyColors(to terminal: SSHShellView, theme: TerminalColorTheme = .adaptive, isDark: Bool) {
        let palette = theme.palette(appIsDark: isDark)
        let desiredName: NSAppearance.Name = palette.isDark ? .darkAqua : .aqua
        let nextKey = SSHShellView.AppliedColorKey(theme: theme, paletteIsDark: palette.isDark)
        if terminal.appliedColorKey == nextKey, terminal.appearance?.name == desiredName {
            (terminal.superview as? TerminalContainer)?.syncBackgroundColor()
            return
        }
        terminal.appliedColorKey = nextKey
        if terminal.appearance?.name != desiredName {
            terminal.appearance = NSAppearance(named: desiredName)
        }
        terminal.nativeForegroundColor = nsColor(palette.foreground)
        terminal.nativeBackgroundColor = nsColor(palette.background)
        terminal.caretColor = nsColor(palette.caret)
        terminal.caretTextColor = terminal.nativeBackgroundColor
        terminal.selectedTextBackgroundColor = nsColor(palette.selection, alpha: palette.selectionAlpha)
        terminal.installColors(palette.ansi.map(ansiColor))
        (terminal.superview as? TerminalContainer)?.syncBackgroundColor()
        terminal.refreshDisplayForSurfaceActivation(forceFullRedraw: true)
    }

    static func swiftUICanvasColor(theme: TerminalColorTheme, appIsDark: Bool) -> NSColor {
        nsColor(theme.palette(appIsDark: appIsDark).background)
    }

    private static func nsColor(_ hex: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255.0,
            green: CGFloat((hex >> 8) & 0xFF) / 255.0,
            blue: CGFloat(hex & 0xFF) / 255.0,
            alpha: alpha
        )
    }

    private static func ansiColor(_ value: UInt32) -> SwiftTerm.Color {
        SwiftTerm.Color(
            red: UInt16((value >> 16) & 255) * 257,
            green: UInt16((value >> 8) & 255) * 257,
            blue: UInt16(value & 255) * 257
        )
    }
}
