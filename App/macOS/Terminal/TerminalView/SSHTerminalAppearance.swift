import AppKit
import CoreText
import Foundation
import SSHMonCore
import SwiftTerm

enum SSHTerminalAppearance {
    static let defaultFontSize: CGFloat = 13
    static let minFontSize: CGFloat = 10
    static let maxFontSize: CGFloat = 22
    static let lineHeight: CGFloat = 1.12
    static let autoFontID = "auto"
    static let systemMonoID = "sf_mono"

    static let defaultScrollbackLimit = 10_000
    static let minScrollbackLimit = 1_000
    static let maxScrollbackLimit = 100_000
    static let scrollbackLimitOptions: [Int] = [5_000, 10_000, 25_000, 50_000, 100_000]

    private static let optionAsMetaKey = "terminal.optionAsMeta.v1"
    private static let confirmMultilinePasteKey = "terminal.confirmMultilinePaste.v1"
    private static let copyOnSelectKey = "terminal.copyOnSelect.v1"
    private static let allowMouseReportingKey = "terminal.allowMouseReporting.v1"
    private static let rightClickMouseReportingKey = "terminal.rightClickMouseReporting.v1"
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

    static func normalizedFontFamily(_ family: String) -> String {
        legacyNonMonoUpgrades[family] ?? family
    }

    static func effectiveFontSize(baseSize: Double, delta: CGFloat = 0) -> CGFloat {
        let base = baseSize.isFinite ? CGFloat(baseSize) : defaultFontSize
        let combined = delta.isFinite ? base + delta : base
        return min(maxFontSize, max(minFontSize, combined))
    }

    @MainActor static func resolvedTheme(from store: TerminalAppearanceStore, isDark: Bool) -> TerminalColorTheme {
        let raw = isDark ? store.themeIDDark : store.themeIDLight
        return TerminalColorTheme(rawValue: raw) ?? .adaptive
    }

    static func swiftTermCursorStyle(for style: TerminalCursorStyle) -> CursorStyle {
        switch style {
        case .blinkBlock: return .blinkBlock
        case .steadyBlock: return .steadyBlock
        case .blinkUnderline: return .blinkUnderline
        case .steadyUnderline: return .steadyUnderline
        case .blinkBar: return .blinkBar
        case .steadyBar: return .steadyBar
        }
    }

    @MainActor static func makeEphemeralDemoStore(
        tag: String = UUID().uuidString
    ) -> (store: TerminalAppearanceStore, suiteName: String) {
        let suiteName = "com.airtty.demo.terminalAppearance.\(tag)"
        let isolatedDefaults = UserDefaults(suiteName: suiteName) ?? UserDefaults()
        isolatedDefaults.removePersistentDomain(forName: suiteName)
        return (TerminalAppearanceStore(defaults: isolatedDefaults), suiteName)
    }

    nonisolated static func discardEphemeralDemoStore(suiteName: String?) {
        guard let suiteName, !suiteName.isEmpty else { return }
        UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
    }

    static func preferredShellIntegrationAutoInject(defaults: UserDefaults? = .standard) -> Bool {
        defaults?.object(forKey: shellIntegrationAutoInjectKey) as? Bool ?? false
    }

    static func savePreferredShellIntegrationAutoInject(_ enabled: Bool, defaults: UserDefaults? = .standard) {
        defaults?.set(enabled, forKey: shellIntegrationAutoInjectKey)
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
        lineHeightMultiplier: CGFloat = lineHeight,
        fontLigatures: Bool = true,
        scrollbackLimit: Int? = nil,
        cursorStyle: TerminalCursorStyle? = nil,
        theme: TerminalColorTheme = .adaptive,
        isDark: Bool = true
    ) {
        terminal.lineHeightMultiplier = lineHeightMultiplier.isFinite ? min(1.5, max(1.0, lineHeightMultiplier)) : lineHeight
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
        if let cursorStyle {
            terminal.getTerminal().setCursorStyle(swiftTermCursorStyle(for: cursorStyle))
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
