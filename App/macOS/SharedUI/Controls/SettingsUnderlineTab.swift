import SwiftUI

struct SettingsUnderlineTab: View {
    private let titleText: Text
    let active: Bool
    let action: () -> Void
    @State private var hovered = false

    init(title: LocalizedStringKey, active: Bool, action: @escaping () -> Void) {
        self.titleText = Text(title)
        self.active = active
        self.action = action
    }

    @_disfavoredOverload
    init(title: String, active: Bool, action: @escaping () -> Void) {
        self.titleText = Text(LocalizedStringKey(title))
        self.active = active
        self.action = action
    }

    init(verbatim title: String, active: Bool, action: @escaping () -> Void) {
        self.titleText = Text(verbatim: title)
        self.active = active
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                titleText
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
