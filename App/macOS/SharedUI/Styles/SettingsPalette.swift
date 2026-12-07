import AppKit
import SwiftUI

/// Precision macOS HIG settings design system: elevated vibrancy sidebar, recessed canvas,
/// contextual inspector surface, inset continuous-corner grouped cards, and calibrated semantic accents.
enum SettingsPalette {
    static let sidebar = adaptive(
        dark: NSColor(srgbRed: 0.105, green: 0.116, blue: 0.134, alpha: 1),
        light: NSColor(srgbRed: 0.935, green: 0.942, blue: 0.955, alpha: 1),
        highContrastDark: NSColor(srgbRed: 0.075, green: 0.085, blue: 0.100, alpha: 1),
        highContrastLight: NSColor(srgbRed: 0.910, green: 0.920, blue: 0.936, alpha: 1)
    )
    static let canvas = adaptive(
        dark: NSColor(srgbRed: 0.078, green: 0.086, blue: 0.100, alpha: 1),
        light: NSColor(srgbRed: 0.968, green: 0.972, blue: 0.980, alpha: 1),
        highContrastDark: NSColor(srgbRed: 0.048, green: 0.054, blue: 0.064, alpha: 1),
        highContrastLight: .white
    )
    static let inspector = adaptive(
        dark: NSColor(srgbRed: 0.092, green: 0.102, blue: 0.118, alpha: 1),
        light: NSColor(srgbRed: 0.948, green: 0.954, blue: 0.966, alpha: 1)
    )
    static let toolbar = adaptive(
        dark: NSColor(srgbRed: 0.088, green: 0.098, blue: 0.114, alpha: 1),
        light: NSColor(srgbRed: 0.968, green: 0.972, blue: 0.980, alpha: 1)
    )
    static let headerBar = toolbar
    static let card = adaptive(
        dark: NSColor(srgbRed: 0.112, green: 0.124, blue: 0.144, alpha: 1),
        light: NSColor.white,
        highContrastDark: NSColor(srgbRed: 0.105, green: 0.116, blue: 0.136, alpha: 1),
        highContrastLight: NSColor.white
    )
    static let elevatedControl = adaptive(
        dark: NSColor(srgbRed: 0.155, green: 0.170, blue: 0.196, alpha: 1),
        light: NSColor.white
    )
    static let cardBorder = adaptive(
        dark: NSColor.white.withAlphaComponent(0.075),
        light: NSColor.black.withAlphaComponent(0.075),
        highContrastDark: NSColor.white.withAlphaComponent(0.24),
        highContrastLight: NSColor.black.withAlphaComponent(0.24)
    )
    static let subtleFill = adaptive(
        dark: NSColor.white.withAlphaComponent(0.045),
        light: NSColor.black.withAlphaComponent(0.038),
        highContrastDark: NSColor.white.withAlphaComponent(0.09),
        highContrastLight: NSColor.black.withAlphaComponent(0.075)
    )
    static let field = adaptive(
        dark: NSColor(srgbRed: 0.074, green: 0.082, blue: 0.096, alpha: 1),
        light: NSColor(srgbRed: 0.948, green: 0.954, blue: 0.966, alpha: 1)
    )
    static let fieldBorder = adaptive(
        dark: NSColor.white.withAlphaComponent(0.11),
        light: NSColor.black.withAlphaComponent(0.11),
        highContrastDark: NSColor.white.withAlphaComponent(0.30),
        highContrastLight: NSColor.black.withAlphaComponent(0.30)
    )
    static let segmentThumb = adaptive(
        dark: NSColor(srgbRed: 0.172, green: 0.190, blue: 0.220, alpha: 1),
        light: NSColor.white
    )
    static let selectedRow = adaptive(
        dark: NSColor.white.withAlphaComponent(0.06),
        light: NSColor.black.withAlphaComponent(0.045),
        highContrastDark: NSColor.white.withAlphaComponent(0.12),
        highContrastLight: NSColor.black.withAlphaComponent(0.09)
    )
    static let selectedRowBorder = Color.clear
    static let hover = adaptive(
        dark: NSColor.white.withAlphaComponent(0.05),
        light: NSColor.black.withAlphaComponent(0.038),
        highContrastDark: NSColor.white.withAlphaComponent(0.10),
        highContrastLight: NSColor.black.withAlphaComponent(0.08)
    )
    static let selectedSidebar = adaptive(
        dark: NSColor.white.withAlphaComponent(0.075),
        light: NSColor.black.withAlphaComponent(0.065),
        highContrastDark: NSColor.white.withAlphaComponent(0.15),
        highContrastLight: NSColor.black.withAlphaComponent(0.12)
    )
    static let divider = adaptive(
        dark: NSColor.white.withAlphaComponent(0.06),
        light: NSColor.black.withAlphaComponent(0.065),
        highContrastDark: NSColor.white.withAlphaComponent(0.20),
        highContrastLight: NSColor.black.withAlphaComponent(0.22)
    )
    static let tertiaryText = adaptive(
        dark: NSColor(srgbRed: 0.52, green: 0.57, blue: 0.63, alpha: 1),
        light: NSColor(srgbRed: 0.37, green: 0.41, blue: 0.47, alpha: 1),
        highContrastDark: NSColor(srgbRed: 0.72, green: 0.77, blue: 0.84, alpha: 1),
        highContrastLight: NSColor(srgbRed: 0.25, green: 0.29, blue: 0.35, alpha: 1)
    )
    /// High-contrast ink on `MonitorColor.mint` (`>= 11.3:1` dark, `>= 4.8:1` light).
    static let onAccent = adaptive(
        dark: NSColor(srgbRed: 0.04, green: 0.11, blue: 0.07, alpha: 1),
        light: NSColor.white
    )
    /// High-contrast ink on `MonitorColor.coral` (`>= 6.7:1` dark, `>= 5.6:1` light).
    static let onCoral = adaptive(
        dark: NSColor(srgbRed: 0.086, green: 0.035, blue: 0.035, alpha: 1),
        light: NSColor.white
    )
    /// High-contrast ink on `MonitorColor.copper` (`>= 8.5:1` dark, `>= 6.0:1` light).
    static let onCopper = adaptive(
        dark: NSColor(srgbRed: 0.08, green: 0.045, blue: 0.015, alpha: 1),
        light: NSColor.white
    )
    /// High-contrast ink on `MonitorColor.blue` (`>= 8.2:1` dark, `>= 6.5:1` light).
    static let onBlue = adaptive(
        dark: NSColor(srgbRed: 0.03, green: 0.07, blue: 0.12, alpha: 1),
        light: NSColor.white
    )
    /// Unified link-tier accent for `This Mac` (matches iOS `badgePurple`).
    static let tierLocalIndigo = adaptive(
        dark: NSColor(srgbRed: 0.56, green: 0.58, blue: 0.97, alpha: 1),
        light: NSColor(srgbRed: 0.31, green: 0.27, blue: 0.82, alpha: 1),
        highContrastDark: NSColor(srgbRed: 0.68, green: 0.70, blue: 1.00, alpha: 1),
        highContrastLight: NSColor(srgbRed: 0.22, green: 0.18, blue: 0.70, alpha: 1)
    )
    /// Unified link-tier accent for `T2 SMLD` LAN link (`>= 4.86:1` light, `>= 9.18:1` dark).
    static let tier2Teal = adaptive(
        dark: NSColor(srgbRed: 0.33, green: 0.82, blue: 0.84, alpha: 1),
        light: NSColor(srgbRed: 0.05, green: 0.45, blue: 0.52, alpha: 1),
        highContrastDark: NSColor(srgbRed: 0.48, green: 0.91, blue: 0.93, alpha: 1),
        highContrastLight: NSColor(srgbRed: 0.02, green: 0.36, blue: 0.42, alpha: 1)
    )

    private static func adaptive(
        dark: NSColor,
        light: NSColor,
        highContrastDark: NSColor? = nil,
        highContrastLight: NSColor? = nil
    ) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            switch appearance.bestMatch(from: [
                .accessibilityHighContrastDarkAqua,
                .accessibilityHighContrastAqua,
                .darkAqua,
                .aqua
            ]) {
            case .accessibilityHighContrastDarkAqua:
                return highContrastDark ?? dark
            case .accessibilityHighContrastAqua:
                return highContrastLight ?? light
            case .darkAqua:
                return dark
            default:
                return light
            }
        })
    }
}
