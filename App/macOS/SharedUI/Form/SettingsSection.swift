import SwiftUI

/// Apple System Settings inset grouped card container.
struct SettingsSection<Content: View>: View {
    private let titleText: Text
    private let subtitleText: Text?
    private let badgeText: Text?
    @ViewBuilder var content: Content

    init(
        title: LocalizedStringKey,
        subtitle: LocalizedStringKey? = nil,
        badge: LocalizedStringKey? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.titleText = Text(title)
        self.subtitleText = subtitle.map { Text($0) }
        self.badgeText = badge.map { Text($0) }
        self.content = content()
    }

    @_disfavoredOverload
    init(
        title: String,
        subtitle: String? = nil,
        badge: String? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.titleText = Text(LocalizedStringKey(title))
        self.subtitleText = (subtitle?.isEmpty == false) ? subtitle.map { Text(LocalizedStringKey($0)) } : nil
        self.badgeText = (badge?.isEmpty == false) ? badge.map { Text(LocalizedStringKey($0)) } : nil
        self.content = content()
    }

    init(
        verbatim title: String,
        subtitle: String? = nil,
        badge: String? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.titleText = Text(verbatim: title)
        self.subtitleText = (subtitle?.isEmpty == false) ? subtitle.map { Text(verbatim: $0) } : nil
        self.badgeText = (badge?.isEmpty == false) ? badge.map { Text(verbatim: $0) } : nil
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                VStack(alignment: .leading, spacing: 2.5) {
                    titleText
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(MonitorColor.text)
                    if let subtitleText {
                        subtitleText
                            .font(.system(size: 11))
                            .foregroundStyle(MonitorColor.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
                if let badgeText {
                    badgeText
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(MonitorColor.secondary)
                        .lineLimit(1)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(SettingsPalette.subtleFill, in: Capsule())
                        .fixedSize()
                }
            }
            .padding(.horizontal, 2)

            VStack(alignment: .leading, spacing: 11) {
                content
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous)
                    .strokeBorder(SettingsPalette.cardBorder, lineWidth: 1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
