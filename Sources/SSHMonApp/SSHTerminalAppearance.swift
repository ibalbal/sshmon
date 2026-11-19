import AppKit
import SwiftTerm

enum SSHTerminalAppearance {
    static let defaultFontSize: CGFloat = 13
    static let lineHeight: CGFloat = 1.12
    private static let fontSizeKey = "terminal.fontSize.v1"
    private static let optionAsMetaKey = "terminal.optionAsMeta.v1"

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

    @MainActor static func apply(to terminal: SSHShellView, fontSize: CGFloat = defaultFontSize, isDark: Bool = true) {
        let resolvedFontSize = fontSize.isFinite ? min(22, max(10, fontSize)) : defaultFontSize
        terminal.lineHeightMultiplier = lineHeight
        terminal.font = .monospacedSystemFont(ofSize: resolvedFontSize, weight: .regular)
        terminal.clearsDefaultBackground = true
        terminal.useBrightColors = true
        applyColors(to: terminal, isDark: isDark)
        terminal.configureScrollIndicator()
    }

    @MainActor static func applyColors(to terminal: SSHShellView, isDark: Bool) {
        let desiredName: NSAppearance.Name = isDark ? .darkAqua : .aqua
        if terminal.appearance?.name != desiredName {
            terminal.appearance = NSAppearance(named: desiredName)
        }
        if isDark {
            terminal.nativeForegroundColor = NSColor(srgbRed: 0.87, green: 0.90, blue: 0.93, alpha: 1)
            terminal.nativeBackgroundColor = NSColor(srgbRed: 0.067, green: 0.078, blue: 0.09, alpha: 1)
            terminal.caretColor = NSColor(srgbRed: 0.65, green: 0.85, blue: 0.73, alpha: 1)
            terminal.caretTextColor = terminal.nativeBackgroundColor
            terminal.selectedTextBackgroundColor = NSColor(srgbRed: 0.35, green: 0.52, blue: 0.65, alpha: 0.42)
            let darkPalette: [UInt32] = [
                0x59636D, 0xE99991, 0xA2C8AA, 0xDCC28D, 0x96B7DA, 0xBFA8D6, 0x91C7C5, 0xD9E0E8,
                0x8995A2, 0xF0A49B, 0xB5D8BC, 0xE9D4A4, 0xADCBE9, 0xD0BDE3, 0xA8DAD5, 0xF0F4F8
            ]
            terminal.installColors(darkPalette.map(ansiColor))
        } else {
            terminal.nativeForegroundColor = NSColor(srgbRed: 0.11, green: 0.14, blue: 0.17, alpha: 1)
            terminal.nativeBackgroundColor = NSColor(srgbRed: 0.973, green: 0.976, blue: 0.984, alpha: 1)
            terminal.caretColor = NSColor(srgbRed: 0.08, green: 0.51, blue: 0.34, alpha: 1)
            terminal.caretTextColor = terminal.nativeBackgroundColor
            terminal.selectedTextBackgroundColor = NSColor(srgbRed: 0.13, green: 0.40, blue: 0.68, alpha: 0.22)
            let lightPalette: [UInt32] = [
                0x24292F, 0xC83E3B, 0x1A7F37, 0x9A6700, 0x0969DA, 0x8250DF, 0x0D7A8A, 0x57606A,
                0x59636E, 0xD94845, 0x249144, 0xB07A09, 0x1F7AE8, 0x9462EE, 0x168E9E, 0x1F2328
            ]
            terminal.installColors(lightPalette.map(ansiColor))
        }
        terminal.setNeedsDisplay(terminal.bounds)
    }

    private static func ansiColor(_ value: UInt32) -> SwiftTerm.Color {
        SwiftTerm.Color(
            red: UInt16((value >> 16) & 255) * 257,
            green: UInt16((value >> 8) & 255) * 257,
            blue: UInt16(value & 255) * 257
        )
    }
}
