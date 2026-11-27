import SwiftUI

/// Compact inline label-left / control-right row (`minHeight: 36`) for inspector groups.
struct SettingsInspectorRow<Control: View>: View {
    private let labelText: Text
    private let subtitleText: Text?
    @ViewBuilder var control: Control

    init(_ label: LocalizedStringKey, subtitle: LocalizedStringKey? = nil, @ViewBuilder control: () -> Control) {
        self.labelText = Text(label)
        self.subtitleText = subtitle.map { Text($0) }
        self.control = control()
    }

    @_disfavoredOverload
    init(_ label: String, subtitle: String? = nil, @ViewBuilder control: () -> Control) {
        self.labelText = Text(LocalizedStringKey(label))
        self.subtitleText = (subtitle?.isEmpty == false) ? subtitle.map { Text(LocalizedStringKey($0)) } : nil
        self.control = control()
    }

    init(verbatim label: String, subtitle: String? = nil, @ViewBuilder control: () -> Control) {
        self.labelText = Text(verbatim: label)
        self.subtitleText = (subtitle?.isEmpty == false) ? subtitle.map { Text(verbatim: $0) } : nil
        self.control = control()
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            if let subtitleText {
                VStack(alignment: .leading, spacing: 2) {
                    labelText
                        .font(.system(size: 12.5, weight: .regular))
                        .foregroundStyle(MonitorColor.text)
                        .lineLimit(1)
                    subtitleText
                        .font(.system(size: 11))
                        .foregroundStyle(MonitorColor.secondary)
                        .lineSpacing(1)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                control
                    .fixedSize(horizontal: true, vertical: false)
            } else {
                labelText
                    .font(.system(size: 12.5, weight: .regular))
                    .foregroundStyle(MonitorColor.text)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(minWidth: 84, alignment: .leading)

                Spacer(minLength: 6)

                control
            }
        }
        .frame(minHeight: SettingsMetrics.compactRowHeight)
    }
}
