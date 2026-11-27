import SwiftUI

struct SettingsTagPill: View {
    private let labelText: Text
    var tint: Color = MonitorColor.secondary

    init(text: LocalizedStringKey, tint: Color = MonitorColor.secondary) {
        self.labelText = Text(text)
        self.tint = tint
    }

    @_disfavoredOverload
    init(text: String, tint: Color = MonitorColor.secondary) {
        self.labelText = Text(LocalizedStringKey(text))
        self.tint = tint
    }

    init(verbatim text: String, tint: Color = MonitorColor.secondary) {
        self.labelText = Text(verbatim: text)
        self.tint = tint
    }

    var body: some View {
        labelText
            .font(.system(size: 10.5, weight: .medium))
            .lineLimit(1)
            .foregroundStyle(tint)
            .padding(.horizontal, 6.5)
            .padding(.vertical, 2)
            .background(tint.opacity(0.12), in: Capsule())
            .overlay {
                Capsule().strokeBorder(tint.opacity(0.22), lineWidth: 0.75)
            }
            .fixedSize()
    }
}
