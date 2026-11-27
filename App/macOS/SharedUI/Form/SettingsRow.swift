import SwiftUI

struct SettingsRow<Control: View>: View {
    private let titleText: Text
    private let subtitleText: Text?
    var icon: String? = nil
    @ViewBuilder var control: Control

    init(
        title: LocalizedStringKey,
        subtitle: LocalizedStringKey? = nil,
        icon: String? = nil,
        @ViewBuilder control: () -> Control
    ) {
        self.titleText = Text(title)
        self.subtitleText = subtitle.map { Text($0) }
        self.icon = icon
        self.control = control()
    }

    @_disfavoredOverload
    init(
        title: String,
        subtitle: String? = nil,
        icon: String? = nil,
        @ViewBuilder control: () -> Control
    ) {
        self.titleText = Text(LocalizedStringKey(title))
        self.subtitleText = (subtitle?.isEmpty == false) ? subtitle.map { Text(LocalizedStringKey($0)) } : nil
        self.icon = icon
        self.control = control()
    }

    init(
        verbatim title: String,
        subtitle: String? = nil,
        icon: String? = nil,
        @ViewBuilder control: () -> Control
    ) {
        self.titleText = Text(verbatim: title)
        self.subtitleText = (subtitle?.isEmpty == false) ? subtitle.map { Text(verbatim: $0) } : nil
        self.icon = icon
        self.control = control()
    }

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(MonitorColor.secondary)
                    .frame(width: 16)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                titleText
                    .font(.system(size: 12.5, weight: .regular))
                    .foregroundStyle(MonitorColor.text)
                if let subtitleText {
                    subtitleText
                        .font(.system(size: 11))
                        .foregroundStyle(MonitorColor.secondary)
                        .lineSpacing(1.2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            control.fixedSize(horizontal: true, vertical: false)
        }
        .frame(minHeight: 28)
    }
}
