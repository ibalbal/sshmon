import SSHMonShared
import AppKit
import Observation
import SwiftUI
import SSHMonCore

extension PanelAppearance {
    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .dark: return .dark
        case .light: return .light
        }
    }

    var nativeAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .dark: return NSAppearance(named: .darkAqua)
        case .light: return NSAppearance(named: .aqua)
        }
    }
}

extension NSAppearance {
    var isDark: Bool {
        switch bestMatch(from: [.accessibilityHighContrastDarkAqua, .accessibilityHighContrastAqua, .darkAqua, .aqua]) {
        case .darkAqua, .accessibilityHighContrastDarkAqua:
            return true
        default:
            return false
        }
    }

    var isHighContrast: Bool {
        switch bestMatch(from: [.accessibilityHighContrastDarkAqua, .accessibilityHighContrastAqua, .darkAqua, .aqua]) {
        case .accessibilityHighContrastDarkAqua, .accessibilityHighContrastAqua:
            return true
        default:
            return false
        }
    }
}

/// One theme for every surface: settings, dock, hover detail, detached panels
/// and the terminal. Windows never override their own appearance; they all
/// inherit `NSApp.appearance`, so a single change re-resolves everything.
@MainActor
@Observable
final class AppAppearanceStore {
    static let shared = AppAppearanceStore(defaults: AirTTYDataRoot.process.defaults)
    private static let key = "app.appearance.v1"
    private(set) var value: PanelAppearance
    private let persists: Bool

    private let defaults: AirTTYPreferences

    init(defaults: AirTTYPreferences) {
        persists = !SSHMonMacApp.demoMode && !CommandLine.arguments.contains("--render-settings")
        self.defaults = defaults
        let saved = persists ? (defaults.string(forKey: Self.key) ?? defaults.string(forKey: "strip.appearance.v1")) : nil
        value = saved.flatMap(PanelAppearance.init(rawValue:)) ?? .dark
    }

    var colorScheme: ColorScheme? { value.colorScheme }

    func set(_ next: PanelAppearance) {
        guard next != value else { apply(); return }
        value = next
        if persists { defaults.set(next.rawValue, forKey: Self.key) }
        apply()
    }

    /// Installs the theme app-wide. Safe to call before any window exists.
    func apply() { NSApp?.appearance = value.nativeAppearance }

    /// Resolves whether the effective appearance is currently dark.
    func resolvedIsDark(for view: NSView? = nil) -> Bool {
        switch value {
        case .dark: return true
        case .light: return false
        case .system:
            if let view { return view.effectiveAppearance.isDark }
            if let app = NSApp { return app.effectiveAppearance.isDark }
            return true
        }
    }
}
