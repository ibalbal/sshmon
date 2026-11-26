import SwiftUI

/// Compact Apple HIG inset grouped card for contextual inspectors and dense preference panes.
struct SettingsInspectorGroup<Content: View>: View {
    let title: String?
    let badge: String?
    @ViewBuilder var content: Content

    init(_ title: String? = nil, badge: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.badge = badge
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if (title != nil && !(title?.isEmpty ?? true)) || (badge != nil && !(badge?.isEmpty ?? true)) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if let title, !title.isEmpty {
                        Text(title)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(MonitorColor.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if let badge, !badge.isEmpty {
                        Text(badge)
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(MonitorColor.secondary)
                            .lineLimit(1)
                            .fixedSize()
                    }
                }
                .padding(.horizontal, 2)
            }

            VStack(alignment: .leading, spacing: 5) {
                content
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: 9.5, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 9.5, style: .continuous)
                    .strokeBorder(SettingsPalette.cardBorder, lineWidth: 1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
