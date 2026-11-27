import SwiftUI

/// Subtle inset callout banner for route topology, status notices, and security hints.
struct SettingsCallout: View {
    private let messageText: Text
    var icon = "info.circle.fill"
    var tint: Color = MonitorColor.blue

    init(text: LocalizedStringKey, icon: String = "info.circle.fill", tint: Color = MonitorColor.blue) {
        self.messageText = Text(text)
        self.icon = icon
        self.tint = tint
    }

    @_disfavoredOverload
    init(text: String, icon: String = "info.circle.fill", tint: Color = MonitorColor.blue) {
        self.messageText = Text(LocalizedStringKey(text))
        self.icon = icon
        self.tint = tint
    }

    init(verbatim text: String, icon: String = "info.circle.fill", tint: Color = MonitorColor.blue) {
        self.messageText = Text(verbatim: text)
        self.icon = icon
        self.tint = tint
    }

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 15)
                .padding(.top, 1)
                .accessibilityHidden(true)
            messageText
                .font(.system(size: 11.5))
                .foregroundStyle(MonitorColor.text.opacity(0.88))
                .fixedSize(horizontal: false, vertical: true)
                .lineSpacing(1.5)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8.5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(tint.opacity(0.22), lineWidth: 1)
        }
    }
}
