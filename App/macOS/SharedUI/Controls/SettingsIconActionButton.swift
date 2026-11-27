import SwiftUI

/// Compact 26 × 25 pt inline rounded-rect icon action button.
struct SettingsIconActionButton: View {
    private struct ActionButtonStyle: ButtonStyle {
        let active: Bool
        let tint: Color
        @Environment(\.isEnabled) private var enabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var hovered = false
        @FocusState private var focused: Bool

        func makeBody(configuration: Configuration) -> some View {
            let fill: Color = if active {
                tint.opacity(configuration.isPressed ? 0.24 : (hovered && enabled ? 0.19 : 0.14))
            } else if configuration.isPressed {
                SettingsPalette.hover.opacity(1.5)
            } else if hovered && enabled {
                SettingsPalette.hover
            } else {
                SettingsPalette.subtleFill
            }

            let border: Color = if focused {
                MonitorColor.mint
            } else if active {
                tint.opacity(0.38)
            } else if hovered && enabled {
                SettingsPalette.fieldBorder
            } else {
                SettingsPalette.cardBorder
            }

            return configuration.label
                .foregroundStyle(active ? tint : (hovered && enabled ? MonitorColor.text : MonitorColor.secondary))
                .background(fill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(border, lineWidth: focused ? 1.5 : 1)
                }
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .focused($focused)
                .opacity(enabled ? 1 : 0.42)
                .onHover { hovered = enabled && $0 }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.08), value: configuration.isPressed)
        }
    }

    let symbol: String
    private let helpLabel: Text
    var active: Bool = false
    var tint: Color = MonitorColor.mint
    var disabled: Bool = false
    let action: () -> Void

    init(
        symbol: String,
        helpText: LocalizedStringKey,
        active: Bool = false,
        tint: Color = MonitorColor.mint,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) {
        self.symbol = symbol
        self.helpLabel = Text(helpText)
        self.active = active
        self.tint = tint
        self.disabled = disabled
        self.action = action
    }

    @_disfavoredOverload
    init(
        symbol: String,
        helpText: String,
        active: Bool = false,
        tint: Color = MonitorColor.mint,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) {
        self.symbol = symbol
        self.helpLabel = Text(LocalizedStringKey(helpText))
        self.active = active
        self.tint = tint
        self.disabled = disabled
        self.action = action
    }

    init(
        symbol: String,
        verbatimHelpText helpText: String,
        active: Bool = false,
        tint: Color = MonitorColor.mint,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) {
        self.symbol = symbol
        self.helpLabel = Text(verbatim: helpText)
        self.active = active
        self.tint = tint
        self.disabled = disabled
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11.5, weight: active ? .semibold : .medium))
                .frame(width: 26, height: 25)
        }
        .buttonStyle(ActionButtonStyle(active: active, tint: tint))
        .disabled(disabled)
        .help(helpLabel)
        .accessibilityLabel(helpLabel)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}
