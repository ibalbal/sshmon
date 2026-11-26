import AppKit
import SwiftUI

/// Semantic colors resolve again when the system appearance or accessibility contrast changes.
enum MonitorColor {
    private static func adaptive(
        _ dark: NSColor,
        _ light: NSColor,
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

    static let background = adaptive(
        NSColor(srgbRed: 0.10, green: 0.115, blue: 0.13, alpha: 1),
        NSColor(srgbRed: 0.96, green: 0.97, blue: 0.98, alpha: 1),
        highContrastDark: NSColor(srgbRed: 0.06, green: 0.07, blue: 0.085, alpha: 1),
        highContrastLight: .white
    )
    static let text = adaptive(
        .white.withAlphaComponent(0.93),
        NSColor(srgbRed: 0.12, green: 0.15, blue: 0.18, alpha: 1),
        highContrastDark: .white,
        highContrastLight: NSColor(srgbRed: 0.04, green: 0.05, blue: 0.07, alpha: 1)
    )
    static let secondary = adaptive(
        NSColor(srgbRed: 0.68, green: 0.71, blue: 0.74, alpha: 1),
        NSColor(srgbRed: 0.35, green: 0.39, blue: 0.42, alpha: 1),
        highContrastDark: NSColor(srgbRed: 0.82, green: 0.85, blue: 0.88, alpha: 1),
        highContrastLight: NSColor(srgbRed: 0.20, green: 0.23, blue: 0.27, alpha: 1)
    )
    static let mint = adaptive(
        NSColor(srgbRed: 0.49, green: 0.89, blue: 0.68, alpha: 1),
        NSColor(srgbRed: 0.08, green: 0.51, blue: 0.34, alpha: 1),
        highContrastDark: NSColor(srgbRed: 0.58, green: 0.95, blue: 0.76, alpha: 1),
        highContrastLight: NSColor(srgbRed: 0.04, green: 0.43, blue: 0.28, alpha: 1)
    )
    static let blue = adaptive(
        NSColor(srgbRed: 0.46, green: 0.71, blue: 0.94, alpha: 1),
        NSColor(srgbRed: 0.13, green: 0.40, blue: 0.68, alpha: 1),
        highContrastDark: NSColor(srgbRed: 0.58, green: 0.80, blue: 0.99, alpha: 1),
        highContrastLight: NSColor(srgbRed: 0.06, green: 0.31, blue: 0.58, alpha: 1)
    )
    static let copper = adaptive(
        NSColor(srgbRed: 0.91, green: 0.66, blue: 0.40, alpha: 1),
        NSColor(srgbRed: 0.60, green: 0.32, blue: 0.10, alpha: 1),
        highContrastDark: NSColor(srgbRed: 0.98, green: 0.75, blue: 0.48, alpha: 1),
        highContrastLight: NSColor(srgbRed: 0.50, green: 0.24, blue: 0.04, alpha: 1)
    )
    static let coral = adaptive(
        NSColor(srgbRed: 0.94, green: 0.44, blue: 0.42, alpha: 1),
        NSColor(srgbRed: 0.76, green: 0.18, blue: 0.18, alpha: 1),
        highContrastDark: NSColor(srgbRed: 1.00, green: 0.54, blue: 0.52, alpha: 1),
        highContrastLight: NSColor(srgbRed: 0.64, green: 0.10, blue: 0.10, alpha: 1)
    )
    static let line = adaptive(
        .white.withAlphaComponent(0.10),
        .black.withAlphaComponent(0.12),
        highContrastDark: .white.withAlphaComponent(0.24),
        highContrastLight: .black.withAlphaComponent(0.26)
    )
    static let border = adaptive(
        .white.withAlphaComponent(0.18),
        .black.withAlphaComponent(0.18),
        highContrastDark: .white.withAlphaComponent(0.38),
        highContrastLight: .black.withAlphaComponent(0.36)
    )
}
