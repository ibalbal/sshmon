import SwiftUI

public enum MobileAppearanceMode: String, CaseIterable, Identifiable, Sendable {
    case system = "system"
    case dark = "dark"
    case light = "light"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .system: return "跟随系统"
        case .dark: return "深色"
        case .light: return "浅色"
        }
    }

    public var subtitle: String {
        switch self {
        case .system: return "随系统深浅色自动切换"
        case .dark: return "深色界面"
        case .light: return "浅色界面"
        }
    }

    public var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .dark: return .dark
        case .light: return .light
        }
    }
}
