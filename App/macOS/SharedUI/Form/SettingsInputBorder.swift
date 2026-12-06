import SwiftUI

struct SettingsInputBorder: ViewModifier {
    var focused = false
    var invalid = false
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.settingsCreationLayout) private var layout
    @State private var hovered = false

    func body(content: Content) -> some View {
        content
            .font(.system(size: 12.5))
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .frame(minHeight: layout.isForm ? 32 : SettingsMetrics.fieldHeight)
            .background(
                SettingsPalette.field.opacity(enabled ? 1 : 0.55),
                in: RoundedRectangle(cornerRadius: SettingsMetrics.fieldRadius, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: SettingsMetrics.fieldRadius, style: .continuous)
                    .strokeBorder(
                        invalid ? MonitorColor.copper
                        : (focused ? MonitorColor.mint
                           : (contrast == .increased || hovered ? MonitorColor.secondary.opacity(0.65) : SettingsPalette.fieldBorder)),
                        lineWidth: focused || invalid ? 1.5 : 1
                    )
            }
            .opacity(enabled ? 1 : 0.55)
            .onHover { hovered = enabled && $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: focused)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hovered)
    }
}
