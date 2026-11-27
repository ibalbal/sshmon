import SwiftUI

/// Compact Apple HIG inset grouped card for contextual inspectors and dense preference panes.
struct SettingsInspectorGroup<Content: View>: View {
    private let titleText: Text?
    private let badgeText: Text?
    @ViewBuilder var content: Content

    init(_ title: LocalizedStringKey? = nil, badge: LocalizedStringKey? = nil, @ViewBuilder content: () -> Content) {
        self.titleText = title.map { Text($0) }
        self.badgeText = badge.map { Text($0) }
        self.content = content()
    }

    @_disfavoredOverload
    init(_ title: String?, badge: String? = nil, @ViewBuilder content: () -> Content) {
        self.titleText = (title?.isEmpty == false) ? title.map { Text(LocalizedStringKey($0)) } : nil
        self.badgeText = (badge?.isEmpty == false) ? badge.map { Text(LocalizedStringKey($0)) } : nil
        self.content = content()
    }

    @_disfavoredOverload
    init(badge: String, @ViewBuilder content: () -> Content) {
        self.titleText = nil
        self.badgeText = badge.isEmpty ? nil : Text(LocalizedStringKey(badge))
        self.content = content()
    }

    init(verbatim title: String?, badge: String? = nil, @ViewBuilder content: () -> Content) {
        self.titleText = (title?.isEmpty == false) ? title.map { Text(verbatim: $0) } : nil
        self.badgeText = (badge?.isEmpty == false) ? badge.map { Text(verbatim: $0) } : nil
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if titleText != nil || badgeText != nil {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if let titleText {
                        titleText
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(MonitorColor.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if let badgeText {
                        badgeText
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
