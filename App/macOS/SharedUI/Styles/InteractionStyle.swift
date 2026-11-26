import SwiftUI

/// Shared feedback for compact controls in the dock, monitor and terminal.
struct MonitorControlStyle: ButtonStyle {
    var icon = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false
    @FocusState private var focused: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(minWidth: icon ? 24 : nil, minHeight: 24)
            .padding(.horizontal, icon ? 0 : 3)
            .background(configuration.isPressed ? MonitorColor.secondary.opacity(0.22)
                        : hovered && enabled ? MonitorColor.secondary.opacity(0.11) : .clear,
                        in: RoundedRectangle(cornerRadius: 5))
            .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(focused ? MonitorColor.mint : .clear, lineWidth: 1.5) }
            .focused($focused)
            .contentShape(RoundedRectangle(cornerRadius: 5))
            .opacity(enabled ? 1 : 0.4)
            .onHover { hovered = $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.08), value: configuration.isPressed)
    }
}
