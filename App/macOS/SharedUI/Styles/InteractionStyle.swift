import SSHMonCore
import SwiftUI

/// Shared pointer/keyboard feedback for controls in the dock, monitor, and terminal.
/// Aligns with Apple HIG desktop hit targets (`accessibility.md › Mobility`: 28pt default, 20pt minimum).
struct MonitorControlStyle: ButtonStyle {
    static let defaultHitTarget: CGFloat = CGFloat(AirTTYHitTarget.macMinControl)
    static let compactHitTarget: CGFloat = 22

    var icon = false
    var compact = false

    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false
    @FocusState private var focused: Bool

    var minimumHitTarget: CGFloat {
        compact ? Self.compactHitTarget : Self.defaultHitTarget
    }

    func makeBody(configuration: Configuration) -> some View {
        let cornerRadius: CGFloat = compact ? 5 : 6
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let target = minimumHitTarget
        configuration.label
            .frame(minWidth: icon ? target : nil, minHeight: target)
            .padding(.horizontal, icon ? 0 : 4)
            .background(
                configuration.isPressed ? AirTTYPalette.Ink.secondary.opacity(0.22)
                    : hovered && enabled ? AirTTYPalette.Ink.secondary.opacity(0.11) : .clear,
                in: shape
            )
            .overlay {
                shape.strokeBorder(focused ? AirTTYPalette.Signal.mint : .clear, lineWidth: 1.5)
            }
            .focused($focused)
            .contentShape(shape)
            .opacity(enabled ? 1 : 0.4)
            .onHover { hovered = $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.08), value: configuration.isPressed)
    }
}
