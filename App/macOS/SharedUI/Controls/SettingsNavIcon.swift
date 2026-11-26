import SwiftUI

/// Calm monochrome SF Symbol glyph (removes colorful app-store badge boxes).
struct SettingsNavIcon: View {
    let symbol: String
    var tint: Color = MonitorColor.secondary
    var active: Bool = false
    var size: CGFloat = 18

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: min(14, max(12, size * 0.62)), weight: active ? .semibold : .regular))
            .foregroundStyle(active ? MonitorColor.text : MonitorColor.secondary)
            .frame(width: max(18, size * 0.85), height: max(18, size * 0.85))
            .accessibilityHidden(true)
    }
}
