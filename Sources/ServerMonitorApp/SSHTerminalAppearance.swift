import AppKit
import SwiftTerm

enum SSHTerminalAppearance {
    static let defaultFontSize: CGFloat = 13
    static let lineHeight: CGFloat = 1.12

    @MainActor static func apply(to terminal: SSHShellView) {
        terminal.lineHeightMultiplier = lineHeight
        terminal.font = .monospacedSystemFont(ofSize: defaultFontSize, weight: .regular)
        terminal.nativeForegroundColor = NSColor(srgbRed: 0.87, green: 0.90, blue: 0.93, alpha: 1)
        terminal.nativeBackgroundColor = .clear
        terminal.layer?.backgroundColor = NSColor.clear.cgColor
        terminal.caretColor = NSColor(srgbRed: 0.65, green: 0.85, blue: 0.73, alpha: 1)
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
