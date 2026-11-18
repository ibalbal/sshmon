import AppKit
import SwiftUI
import SSHMonCore

extension PanelAppearance {
    var colorScheme: ColorScheme? {
        switch self { case .system: return nil; case .dark: return .dark; case .light: return .light }
    }
    var nativeAppearance: NSAppearance? {
        switch self { case .system: return nil; case .dark: return NSAppearance(named: .darkAqua); case .light: return NSAppearance(named: .aqua) }
    }
}

/// Semantic colors resolve again when the system appearance changes.
enum MonitorColor {
    private static func adaptive(_ dark: NSColor, _ light: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        })
    }
    static let background = adaptive(NSColor(srgbRed: 0.10, green: 0.115, blue: 0.13, alpha: 1), NSColor(srgbRed: 0.96, green: 0.97, blue: 0.98, alpha: 1))
    static let text = adaptive(.white.withAlphaComponent(0.93), NSColor(srgbRed: 0.12, green: 0.15, blue: 0.18, alpha: 1))
    static let secondary = adaptive(NSColor(srgbRed: 0.68, green: 0.71, blue: 0.74, alpha: 1), NSColor(srgbRed: 0.35, green: 0.39, blue: 0.42, alpha: 1))
    static let mint = adaptive(
        NSColor(srgbRed: 0.49, green: 0.89, blue: 0.68, alpha: 1),
        NSColor(srgbRed: 0.08, green: 0.51, blue: 0.34, alpha: 1)
    )
    static let blue = adaptive(NSColor(srgbRed: 0.46, green: 0.71, blue: 0.94, alpha: 1), NSColor(srgbRed: 0.13, green: 0.40, blue: 0.68, alpha: 1))
    static let copper = adaptive(NSColor(srgbRed: 0.91, green: 0.66, blue: 0.40, alpha: 1), NSColor(srgbRed: 0.60, green: 0.32, blue: 0.10, alpha: 1))
    static let line = adaptive(.white.withAlphaComponent(0.10), .black.withAlphaComponent(0.12))
    static let border = adaptive(.white.withAlphaComponent(0.18), .black.withAlphaComponent(0.18))
}
