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

    @MainActor static func apply(to terminal: SSHShellView, fontSize: CGFloat = defaultFontSize) {
        let resolvedFontSize = fontSize.isFinite ? min(22, max(10, fontSize)) : defaultFontSize
        terminal.appearance = NSAppearance(named: .darkAqua)
        terminal.lineHeightMultiplier = lineHeight
        terminal.font = .monospacedSystemFont(ofSize: resolvedFontSize, weight: .regular)
        terminal.nativeForegroundColor = NSColor(srgbRed: 0.87, green: 0.90, blue: 0.93, alpha: 1)
        terminal.nativeBackgroundColor = NSColor(srgbRed: 0.067, green: 0.078, blue: 0.09, alpha: 1)
        terminal.clearsDefaultBackground = true
        terminal.caretColor = NSColor(srgbRed: 0.65, green: 0.85, blue: 0.73, alpha: 1)
        terminal.caretTextColor = terminal.nativeBackgroundColor
        terminal.selectedTextBackgroundColor = NSColor(srgbRed: 0.35, green: 0.52, blue: 0.65, alpha: 0.42)
        terminal.useBrightColors = true
        let palette: [UInt32] = [0x59636D, 0xE99991, 0xA2C8AA, 0xDCC28D, 0x96B7DA, 0xBFA8D6, 0x91C7C5, 0xD9E0E8,
                                 0x8995A2, 0xF0A49B, 0xB5D8BC, 0xE9D4A4, 0xADCBE9, 0xD0BDE3, 0xA8DAD5, 0xF0F4F8]
        terminal.installColors(palette.map { value in
            SwiftTerm.Color(red: UInt16((value >> 16) & 255) * 257,
                green: UInt16((value >> 8) & 255) * 257, blue: UInt16(value & 255) * 257)
        })
        terminal.configureScrollIndicator()
    }
}
