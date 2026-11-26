import AppKit
import Foundation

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
