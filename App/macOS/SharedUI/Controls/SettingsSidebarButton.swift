import SwiftUI

struct SettingsSidebarButton<Content: View>: View {
    private struct SidebarStyle: ButtonStyle {
        let selected: Bool
        let focused: Bool
        @Environment(\.isEnabled) private var enabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var hovered = false

        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .padding(.horizontal, 9)
                .padding(.vertical, 6.5)
                .background(
                    selected ? SettingsPalette.selectedSidebar
                    : (configuration.isPressed ? SettingsPalette.hover.opacity(1.4) : (hovered ? SettingsPalette.hover : .clear)),
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(focused ? MonitorColor.mint : (selected ? SettingsPalette.cardBorder : .clear), lineWidth: focused ? 1.5 : 1)
                }
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .opacity(enabled ? 1 : 0.5)
                .onHover { hovered = enabled && $0 }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.13), value: hovered)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.10), value: configuration.isPressed)
        }
    }

    var selected: Bool
    let action: () -> Void
    @ViewBuilder var content: Content
    @FocusState private var focused: Bool

    var body: some View {
        Button(action: action) {
            content.frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(SidebarStyle(selected: selected, focused: focused))
        .focused($focused)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
