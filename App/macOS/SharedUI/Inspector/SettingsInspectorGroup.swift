import SwiftUI

/// Compact Apple HIG inset grouped card for contextual inspectors and dense preference panes.
struct SettingsInspectorGroup<Content: View>: View {
    private let titleText: Text?
    private let badgeText: Text?
    @ViewBuilder var content: Content
    @Environment(\.settingsCreationLayout) private var layout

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
        let radius: CGFloat = layout.isForm ? 12 : 9.5
        return VStack(alignment: .leading, spacing: 6) {
            if !layout.isForm {
                heading.padding(.horizontal, 2)
            }
            VStack(alignment: .leading, spacing: layout.isForm ? 11 : 5) {
                if layout.isForm { heading }
                content
            }
            .padding(.horizontal, layout.isForm ? 15 : 12)
            .padding(.vertical, layout.isForm ? 14 : 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(SettingsPalette.cardBorder, lineWidth: 1)
                    .allowsHitTesting(false)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var heading: some View {
        if titleText != nil || badgeText != nil {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if let titleText {
                    titleText
                        .font(.system(size: layout.isForm ? 14 : 11.5, weight: .semibold))
                        .foregroundStyle(layout.isForm ? MonitorColor.text : MonitorColor.secondary)
                        .lineLimit(layout.isForm ? 2 : 1)
                        .accessibilityAddTraits(.isHeader)
                        .layoutPriority(1)
                }
                Spacer(minLength: 4)
                if let badgeText {
                    badgeText
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(MonitorColor.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: !layout.isForm, vertical: false)
                }
            }
        }
    }
}
