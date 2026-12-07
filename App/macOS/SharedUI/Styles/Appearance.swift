import AppKit
import SwiftUI

/// Single canonical semantic palette shared across Workbench, Terminal, Monitor, and Settings.
/// Every color resolves dynamically across light, dark, and Increase Contrast system appearances.
enum AirTTYPalette {
    static func adaptive(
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

    enum Surface {
        static let background = AirTTYPalette.adaptive(
            dark: NSColor(srgbRed: 0.10, green: 0.115, blue: 0.13, alpha: 1),
            light: NSColor(srgbRed: 0.96, green: 0.97, blue: 0.98, alpha: 1),
            highContrastDark: NSColor(srgbRed: 0.06, green: 0.07, blue: 0.085, alpha: 1),
            highContrastLight: .white
        )
        static let sidebar = AirTTYPalette.adaptive(
            dark: NSColor(srgbRed: 0.105, green: 0.116, blue: 0.134, alpha: 1),
            light: NSColor(srgbRed: 0.935, green: 0.942, blue: 0.955, alpha: 1),
            highContrastDark: NSColor(srgbRed: 0.075, green: 0.085, blue: 0.100, alpha: 1),
            highContrastLight: NSColor(srgbRed: 0.910, green: 0.920, blue: 0.936, alpha: 1)
        )
        static let canvas = AirTTYPalette.adaptive(
            dark: NSColor(srgbRed: 0.078, green: 0.086, blue: 0.100, alpha: 1),
            light: NSColor(srgbRed: 0.968, green: 0.972, blue: 0.980, alpha: 1),
            highContrastDark: NSColor(srgbRed: 0.048, green: 0.054, blue: 0.064, alpha: 1),
            highContrastLight: .white
        )
        static let inspector = AirTTYPalette.adaptive(
            dark: NSColor(srgbRed: 0.092, green: 0.102, blue: 0.118, alpha: 1),
            light: NSColor(srgbRed: 0.948, green: 0.954, blue: 0.966, alpha: 1)
        )
        static let toolbar = AirTTYPalette.adaptive(
            dark: NSColor(srgbRed: 0.088, green: 0.098, blue: 0.114, alpha: 1),
            light: NSColor(srgbRed: 0.968, green: 0.972, blue: 0.980, alpha: 1)
        )
        static let headerBar = toolbar
        static let card = AirTTYPalette.adaptive(
            dark: NSColor(srgbRed: 0.112, green: 0.124, blue: 0.144, alpha: 1),
            light: .white,
            highContrastDark: NSColor(srgbRed: 0.105, green: 0.116, blue: 0.136, alpha: 1),
            highContrastLight: .white
        )
        static let elevatedControl = AirTTYPalette.adaptive(
            dark: NSColor(srgbRed: 0.155, green: 0.170, blue: 0.196, alpha: 1),
            light: .white
        )
        static let subtleFill = AirTTYPalette.adaptive(
            dark: NSColor.white.withAlphaComponent(0.045),
            light: NSColor.black.withAlphaComponent(0.038),
            highContrastDark: NSColor.white.withAlphaComponent(0.09),
            highContrastLight: NSColor.black.withAlphaComponent(0.075)
        )
        static let field = AirTTYPalette.adaptive(
            dark: NSColor(srgbRed: 0.074, green: 0.082, blue: 0.096, alpha: 1),
            light: NSColor(srgbRed: 0.948, green: 0.954, blue: 0.966, alpha: 1)
        )
        static let segmentThumb = AirTTYPalette.adaptive(
            dark: NSColor(srgbRed: 0.172, green: 0.190, blue: 0.220, alpha: 1),
            light: .white
        )
        static let selectedRow = AirTTYPalette.adaptive(
            dark: NSColor.white.withAlphaComponent(0.06),
            light: NSColor.black.withAlphaComponent(0.045),
            highContrastDark: NSColor.white.withAlphaComponent(0.12),
            highContrastLight: NSColor.black.withAlphaComponent(0.09)
        )
        static let hover = AirTTYPalette.adaptive(
            dark: NSColor.white.withAlphaComponent(0.05),
            light: NSColor.black.withAlphaComponent(0.038),
            highContrastDark: NSColor.white.withAlphaComponent(0.10),
            highContrastLight: NSColor.black.withAlphaComponent(0.08)
        )
        static let selectedSidebar = AirTTYPalette.adaptive(
            dark: NSColor.white.withAlphaComponent(0.075),
            light: NSColor.black.withAlphaComponent(0.065),
            highContrastDark: NSColor.white.withAlphaComponent(0.15),
            highContrastLight: NSColor.black.withAlphaComponent(0.12)
        )
    }

    enum Ink {
        static let primary = AirTTYPalette.adaptive(
            dark: .white.withAlphaComponent(0.93),
            light: NSColor(srgbRed: 0.12, green: 0.15, blue: 0.18, alpha: 1),
            highContrastDark: .white,
            highContrastLight: NSColor(srgbRed: 0.04, green: 0.05, blue: 0.07, alpha: 1)
        )
        static let secondary = AirTTYPalette.adaptive(
            dark: NSColor(srgbRed: 0.68, green: 0.71, blue: 0.74, alpha: 1),
            light: NSColor(srgbRed: 0.35, green: 0.39, blue: 0.42, alpha: 1),
            highContrastDark: NSColor(srgbRed: 0.82, green: 0.85, blue: 0.88, alpha: 1),
            highContrastLight: NSColor(srgbRed: 0.20, green: 0.23, blue: 0.27, alpha: 1)
        )
        static let tertiary = AirTTYPalette.adaptive(
            dark: NSColor(srgbRed: 0.52, green: 0.57, blue: 0.63, alpha: 1),
            light: NSColor(srgbRed: 0.37, green: 0.41, blue: 0.47, alpha: 1),
            highContrastDark: NSColor(srgbRed: 0.72, green: 0.77, blue: 0.84, alpha: 1),
            highContrastLight: NSColor(srgbRed: 0.25, green: 0.29, blue: 0.35, alpha: 1)
        )
        /// High-contrast ink on `Signal.mint` (`11.33:1` dark, `6.55:1` light on `#0A6B47`).
        static let onAccent = AirTTYPalette.adaptive(
            dark: NSColor(srgbRed: 0.04, green: 0.11, blue: 0.07, alpha: 1),
            light: .white
        )
        /// High-contrast ink on `Signal.coral` (`>= 6.7:1` dark, `5.65:1` light).
        static let onCoral = AirTTYPalette.adaptive(
            dark: NSColor(srgbRed: 0.086, green: 0.035, blue: 0.035, alpha: 1),
            light: .white
        )
        /// High-contrast ink on `Signal.copper` (`>= 8.5:1` dark, `5.89:1` light).
        static let onCopper = AirTTYPalette.adaptive(
            dark: NSColor(srgbRed: 0.08, green: 0.045, blue: 0.015, alpha: 1),
            light: .white
        )
        /// High-contrast ink on `Signal.blue` (`>= 8.2:1` dark, `5.88:1` light).
        static let onBlue = AirTTYPalette.adaptive(
            dark: NSColor(srgbRed: 0.03, green: 0.07, blue: 0.12, alpha: 1),
            light: .white
        )
    }

    enum Border {
        static let line = AirTTYPalette.adaptive(
            dark: .white.withAlphaComponent(0.10),
            light: .black.withAlphaComponent(0.12),
            highContrastDark: .white.withAlphaComponent(0.24),
            highContrastLight: .black.withAlphaComponent(0.26)
        )
        static let strong = AirTTYPalette.adaptive(
            dark: .white.withAlphaComponent(0.18),
            light: .black.withAlphaComponent(0.18),
            highContrastDark: .white.withAlphaComponent(0.38),
            highContrastLight: .black.withAlphaComponent(0.36)
        )
        static let card = AirTTYPalette.adaptive(
            dark: NSColor.white.withAlphaComponent(0.075),
            light: NSColor.black.withAlphaComponent(0.075),
            highContrastDark: NSColor.white.withAlphaComponent(0.24),
            highContrastLight: NSColor.black.withAlphaComponent(0.24)
        )
        static let field = AirTTYPalette.adaptive(
            dark: NSColor.white.withAlphaComponent(0.11),
            light: NSColor.black.withAlphaComponent(0.11),
            highContrastDark: NSColor.white.withAlphaComponent(0.30),
            highContrastLight: NSColor.black.withAlphaComponent(0.30)
        )
        static let selectedRow = Color.clear
        static let divider = AirTTYPalette.adaptive(
            dark: NSColor.white.withAlphaComponent(0.06),
            light: NSColor.black.withAlphaComponent(0.065),
            highContrastDark: NSColor.white.withAlphaComponent(0.20),
            highContrastLight: NSColor.black.withAlphaComponent(0.22)
        )
    }

    enum Signal {
        static let mintLightNSColor = NSColor(srgbRed: 10.0 / 255.0, green: 107.0 / 255.0, blue: 71.0 / 255.0, alpha: 1)
        static let mintHighContrastLightNSColor = NSColor(srgbRed: 6.0 / 255.0, green: 78.0 / 255.0, blue: 52.0 / 255.0, alpha: 1)

        /// Primary brand/healthy accent (`#0A6B47` light: `6.15:1` on canvas, `6.10:1` on `#F5F7FA` terminal,
        /// `6.55:1` with white ink; `#064E34` Increase Contrast light: `9.19:1` on canvas, `9.78:1` with white ink).
        static let mint = AirTTYPalette.adaptive(
            dark: NSColor(srgbRed: 0.49, green: 0.89, blue: 0.68, alpha: 1),
            light: mintLightNSColor,
            highContrastDark: NSColor(srgbRed: 0.58, green: 0.95, blue: 0.76, alpha: 1),
            highContrastLight: mintHighContrastLightNSColor
        )
        /// Informational / interactive-idle / TUI accent (`5.49:1` light on monitor bg, `8.31:1` dark on canvas).
        static let blue = AirTTYPalette.adaptive(
            dark: NSColor(srgbRed: 0.46, green: 0.71, blue: 0.94, alpha: 1),
            light: NSColor(srgbRed: 0.13, green: 0.40, blue: 0.68, alpha: 1),
            highContrastDark: NSColor(srgbRed: 0.58, green: 0.80, blue: 0.99, alpha: 1),
            highContrastLight: NSColor(srgbRed: 0.06, green: 0.31, blue: 0.58, alpha: 1)
        )
        /// Attention / active / broadcast accent (`5.50:1` light on monitor bg, `8.85:1` dark on canvas).
        static let copper = AirTTYPalette.adaptive(
            dark: NSColor(srgbRed: 0.91, green: 0.66, blue: 0.40, alpha: 1),
            light: NSColor(srgbRed: 0.60, green: 0.32, blue: 0.10, alpha: 1),
            highContrastDark: NSColor(srgbRed: 0.98, green: 0.75, blue: 0.48, alpha: 1),
            highContrastLight: NSColor(srgbRed: 0.50, green: 0.24, blue: 0.04, alpha: 1)
        )
        /// Error / destructive accent (`5.27:1` light on monitor bg, `6.25:1` dark on canvas).
        static let coral = AirTTYPalette.adaptive(
            dark: NSColor(srgbRed: 0.94, green: 0.44, blue: 0.42, alpha: 1),
            light: NSColor(srgbRed: 0.76, green: 0.18, blue: 0.18, alpha: 1),
            highContrastDark: NSColor(srgbRed: 1.00, green: 0.54, blue: 0.52, alpha: 1),
            highContrastLight: NSColor(srgbRed: 0.64, green: 0.10, blue: 0.10, alpha: 1)
        )
        /// Unified link-tier accent for `This Mac` (matches iOS `badgePurple`).
        static let tierLocalIndigo = AirTTYPalette.adaptive(
            dark: NSColor(srgbRed: 0.56, green: 0.58, blue: 0.97, alpha: 1),
            light: NSColor(srgbRed: 0.31, green: 0.27, blue: 0.82, alpha: 1),
            highContrastDark: NSColor(srgbRed: 0.68, green: 0.70, blue: 1.00, alpha: 1),
            highContrastLight: NSColor(srgbRed: 0.22, green: 0.18, blue: 0.70, alpha: 1)
        )
        /// Unified link-tier accent for `T2 SMLD` LAN link (`>= 4.86:1` light, `>= 9.18:1` dark).
        static let tier2Teal = AirTTYPalette.adaptive(
            dark: NSColor(srgbRed: 0.33, green: 0.82, blue: 0.84, alpha: 1),
            light: NSColor(srgbRed: 0.05, green: 0.45, blue: 0.52, alpha: 1),
            highContrastDark: NSColor(srgbRed: 0.48, green: 0.91, blue: 0.93, alpha: 1),
            highContrastLight: NSColor(srgbRed: 0.02, green: 0.36, blue: 0.42, alpha: 1)
        )
    }
}

/// Semantic colors forwarded from `AirTTYPalette` so existing call sites stay on the single source of truth.
enum MonitorColor {
    static let background = AirTTYPalette.Surface.background
    static let text = AirTTYPalette.Ink.primary
    static let secondary = AirTTYPalette.Ink.secondary
    static let mint = AirTTYPalette.Signal.mint
    static let blue = AirTTYPalette.Signal.blue
    static let copper = AirTTYPalette.Signal.copper
    static let coral = AirTTYPalette.Signal.coral
    static let line = AirTTYPalette.Border.line
    static let border = AirTTYPalette.Border.strong
}
