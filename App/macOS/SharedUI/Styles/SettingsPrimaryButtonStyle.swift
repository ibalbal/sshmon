import SwiftUI

struct SettingsPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .semibold))
            .lineLimit(1)
            .foregroundStyle(SettingsPalette.onAccent)
            .padding(.horizontal, 12)
            .frame(height: SettingsMetrics.fieldHeight)
            .background(
                MonitorColor.mint.opacity(configuration.isPressed ? 0.82 : (hovered ? 0.92 : 1.0)),
                in: RoundedRectangle(cornerRadius: SettingsMetrics.fieldRadius, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: SettingsMetrics.fieldRadius, style: .continuous)
                    .strokeBorder(.white.opacity(0.18), lineWidth: 0.5)
            }
            .opacity(enabled ? 1 : 0.45)
            .onHover { hovered = enabled && $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.08), value: configuration.isPressed)
    }
}
