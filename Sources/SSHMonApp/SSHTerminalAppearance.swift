import AppKit
import CoreText
import SwiftTerm

enum TerminalColorTheme: String, CaseIterable, Identifiable {
    case adaptive = "adaptive"
    case p10kDark = "p10k_dark"
    case catppuccinMocha = "catppuccin_mocha"
    case tokyoNight = "tokyo_night"
    case dracula = "dracula"
    case solarizedDark = "solarized_dark"
    case catppuccinLatte = "catppuccin_latte"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .adaptive: return "跟随全局外观（默认）"
        case .p10kDark: return "Powerlevel10k 经典深色"
        case .catppuccinMocha: return "Catppuccin Mocha"
        case .tokyoNight: return "Tokyo Night"
        case .dracula: return "Dracula"
        case .solarizedDark: return "Solarized Dark"
        case .catppuccinLatte: return "Catppuccin Latte（浅色）"
        }
    }

    var shortTitle: String {
        switch self {
        case .adaptive: return "跟随全局"
        case .p10kDark: return "p10k 深色"
        case .catppuccinMocha: return "Catppuccin"
        case .tokyoNight: return "Tokyo Night"
        case .dracula: return "Dracula"
        case .solarizedDark: return "Solarized"
        case .catppuccinLatte: return "Latte 浅色"
        }
    }

    func resolvesDark(appIsDark: Bool) -> Bool {
        switch self {
        case .adaptive: return appIsDark
        case .catppuccinLatte: return false
        case .p10kDark, .catppuccinMocha, .tokyoNight, .dracula, .solarizedDark: return true
        }
    }

    struct Palette {
        let isDark: Bool
        let foreground: UInt32
        let background: UInt32
        let caret: UInt32
        let selection: UInt32
        let selectionAlpha: CGFloat
        let ansi: [UInt32] // 16 ANSI colors
    }

    func palette(appIsDark: Bool) -> Palette {
        switch self {
        case .adaptive:
            return appIsDark ? Self.graphiteDarkPalette : Self.quartzLightPalette
        case .p10kDark:
            // Calibrated for Oh My Zsh + Powerlevel10k rainbow/lean segments & Git status icons
            return Palette(
                isDark: true,
                foreground: 0xE6EDF3,
                background: 0x13161B,
                caret: 0x58D68D,
                selection: 0x388BFD,
                selectionAlpha: 0.34,
                ansi: [
                    0x484F58, 0xFF7B72, 0x3FB950, 0xD29922, 0x58A6FF, 0xBC8CFF, 0x39C5CF, 0xD0D7DE,
                    0x6E7681, 0xFFA198, 0x56D364, 0xE3B341, 0x79C0FF, 0xD2A8FF, 0x56D4DD, 0xFFFFFF
                ]
            )
        case .catppuccinMocha:
            return Palette(
                isDark: true,
                foreground: 0xCDD6F4,
                background: 0x1E1E2E,
                caret: 0xF5E0DC,
                selection: 0x585B70,
                selectionAlpha: 0.48,
                ansi: [
                    0x45475A, 0xF38BA8, 0xA6E3A1, 0xF9E2AF, 0x89B4FA, 0xF5C2E7, 0x94E2D5, 0xBAC2DE,
                    0x585B70, 0xF38BA8, 0xA6E3A1, 0xF9E2AF, 0x89B4FA, 0xF5C2E7, 0x94E2D5, 0xA6ADC8
                ]
            )
        case .tokyoNight:
            return Palette(
                isDark: true,
                foreground: 0xC0CAF5,
                background: 0x1A1B26,
                caret: 0x7AA2F7,
                selection: 0x33467C,
                selectionAlpha: 0.55,
                ansi: [
                    0x414868, 0xF7768E, 0x9ECE6A, 0xE0AF68, 0x7AA2F7, 0xBB9AF7, 0x7DCFFF, 0xA9B1D6,
                    0x565F89, 0xF7768E, 0x9ECE6A, 0xE0AF68, 0x7AA2F7, 0xBB9AF7, 0x7DCFFF, 0xC0CAF5
                ]
            )
        case .dracula:
            return Palette(
                isDark: true,
                foreground: 0xF8F8F2,
                background: 0x21222C,
                caret: 0xFF79C6,
                selection: 0x44475A,
                selectionAlpha: 0.55,
                ansi: [
                    0x21222C, 0xFF5555, 0x50FA7B, 0xF1FA8C, 0xBD93F9, 0xFF79C6, 0x8BE9FD, 0xF8F8F2,
                    0x6272A4, 0xFF6E6E, 0x69FF94, 0xFFFFA5, 0xD6ACFF, 0xFF92DF, 0xA4FFFF, 0xFFFFFF
                ]
            )
        case .solarizedDark:
            return Palette(
                isDark: true,
                foreground: 0x93A1A1,
                background: 0x002B36,
                caret: 0x2AA198,
                selection: 0x073642,
                selectionAlpha: 0.72,
                ansi: [
                    0x073642, 0xDC322F, 0x859900, 0xB58900, 0x268BD2, 0xD33682, 0x2AA198, 0xEEE8D5,
                    0x586E75, 0xCB4B16, 0x859900, 0xB58900, 0x268BD2, 0x6C71C4, 0x2AA198, 0xFDF6E3
                ]
            )
        case .catppuccinLatte:
            return Palette(
                isDark: false,
                foreground: 0x4C4F69,
                background: 0xEFF1F5,
                caret: 0xDC8A78,
                selection: 0xACB0BE,
                selectionAlpha: 0.42,
                ansi: [
                    0x5C5F77, 0xD20F39, 0x40A02B, 0xDF8E1D, 0x1E66F5, 0xEA76CB, 0x179299, 0x6C6F85,
                    0x7C7F93, 0xD20F39, 0x40A02B, 0xDF8E1D, 0x1E66F5, 0xEA76CB, 0x179299, 0x4C4F69
                ]
            )
        }
    }

    private static let graphiteDarkPalette = Palette(
        isDark: true,
        foreground: 0xDEE6ED,
        background: 0x111417,
        caret: 0xA6D9BA,
        selection: 0x5985A6,
        selectionAlpha: 0.42,
        ansi: [
            0x59636D, 0xE99991, 0xA2C8AA, 0xDCC28D, 0x96B7DA, 0xBFA8D6, 0x91C7C5, 0xD9E0E8,
            0x8995A2, 0xF0A49B, 0xB5D8BC, 0xE9D4A4, 0xADCBE9, 0xD0BDE3, 0xA8DAD5, 0xF0F4F8
        ]
    )

    private static let quartzLightPalette = Palette(
        isDark: false,
        foreground: 0x1C242B,
        background: 0xF8F9FB,
        caret: 0x148257,
        selection: 0x2166AD,
        selectionAlpha: 0.22,
        ansi: [
            0x24292F, 0xC83E3B, 0x1A7F37, 0x9A6700, 0x0969DA, 0x8250DF, 0x0D7A8A, 0x57606A,
            0x59636E, 0xD94845, 0x249144, 0xB07A09, 0x1F7AE8, 0x9462EE, 0x168E9E, 0x1F2328
        ]
    )
}

enum SSHTerminalAppearance {
    static let defaultFontSize: CGFloat = 13
    static let lineHeight: CGFloat = 1.12
    static let autoFontID = "auto"
    static let systemMonoID = "sf_mono"

    private static let fontSizeKey = "terminal.fontSize.v1"
    private static let optionAsMetaKey = "terminal.optionAsMeta.v1"
    private static let confirmMultilinePasteKey = "terminal.confirmMultilinePaste.v1"
    private static let copyOnSelectKey = "terminal.copyOnSelect.v1"
    private static let allowOSC52ClipboardKey = "terminal.allowOSC52Clipboard.v1"
    private static let allowMouseReportingKey = "terminal.allowMouseReporting.v1"
    private static let rightClickMouseReportingKey = "terminal.rightClickMouseReporting.v1"
    private static let autoReconnectKey = "terminal.autoReconnect.v1"
    private static let antiIdleEnabledKey = "terminal.antiIdle.v1"
    private static let themeKey = "terminal.colorTheme.v1"
    private static let fontFamilyKey = "terminal.fontFamily.v1"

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
        defaults?.object(forKey: allowOSC52ClipboardKey) as? Bool ?? true
    }

    static func savePreferredAllowOSC52Clipboard(_ enabled: Bool, defaults: UserDefaults? = .standard) {
        defaults?.set(enabled, forKey: allowOSC52ClipboardKey)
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

        // Attach fallback cascade so PUA Nerd Font v2/v3 glyphs & Chinese CJK characters always render cleanly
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
        theme: TerminalColorTheme = .adaptive,
        isDark: Bool = true
    ) {
        terminal.lineHeightMultiplier = lineHeight
        terminal.font = resolvedFont(family: fontFamily, size: fontSize)
        terminal.clearsDefaultBackground = false
        terminal.disableFullRedrawOnAnyChanges = true
        terminal.layerContentsPlacement = .topLeft
        terminal.layerContentsRedrawPolicy = .duringViewResize
        terminal.useBrightColors = true
        if terminal.getTerminal().options.scrollback < 10_000 {
            terminal.changeScrollback(10_000)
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
        terminal.setNeedsDisplay(terminal.bounds)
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
