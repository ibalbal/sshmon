import SwiftUI

struct SettingsNeutralButtonStyle: ButtonStyle {
    var compact: Bool = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: compact ? 11.5 : 12, weight: .medium))
            .lineLimit(1)
            .foregroundStyle(MonitorColor.text)
            .padding(.horizontal, compact ? 9.5 : 12)
            .frame(height: compact ? 26 : 30)
            .background(
                SettingsPalette.elevatedControl.opacity(configuration.isPressed ? 0.78 : (hovered ? 0.94 : 1.0)),
                in: RoundedRectangle(cornerRadius: compact ? 6 : 7, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: compact ? 6 : 7, style: .continuous)
                    .strokeBorder(hovered && enabled ? SettingsPalette.fieldBorder.opacity(1.3) : SettingsPalette.fieldBorder, lineWidth: 1)
            }
            .opacity(enabled ? 1 : 0.45)
            .onHover { hovered = enabled && $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
    }
}
