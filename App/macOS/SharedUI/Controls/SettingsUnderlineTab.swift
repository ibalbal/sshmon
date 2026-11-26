import SwiftUI

struct SettingsUnderlineTab: View {
    let title: String
    let active: Bool
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 12.5, weight: active ? .semibold : .regular))
                    .foregroundStyle(active ? MonitorColor.text : (hovered ? MonitorColor.text.opacity(0.85) : MonitorColor.secondary))
                    .lineLimit(1)
                Rectangle()
                    .fill(active ? MonitorColor.text : .clear)
                    .frame(height: 1.5)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onHover { hovered = $0 }
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}
