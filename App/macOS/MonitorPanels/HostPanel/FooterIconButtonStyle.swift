import SwiftUI

struct FooterIconButtonStyle: ButtonStyle {
    var active = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false
    @FocusState private var focused: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(width: 22, height: 22)
            .background(
                configuration.isPressed
                    ? (active ? MonitorColor.mint.opacity(0.24) : MonitorColor.secondary.opacity(0.22))
                    : hovered && enabled
                        ? (active ? MonitorColor.mint.opacity(0.20) : MonitorColor.secondary.opacity(0.11))
                        : (active ? MonitorColor.mint.opacity(0.14) : .clear),
                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(focused ? MonitorColor.mint : .clear, lineWidth: 1.5)
            }
            .focused($focused)
            .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            .opacity(enabled ? 1 : 0.4)
            .onHover { hovered = $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.08), value: configuration.isPressed)
    }
}
