import SwiftUI

/// Compact inline label-left / control-right row (`minHeight: 36`) for inspector groups.
struct SettingsInspectorRow<Control: View>: View {
    let label: String
    let subtitle: String?
    @ViewBuilder var control: Control

    init(_ label: String, subtitle: String? = nil, @ViewBuilder control: () -> Control) {
        self.label = label
        self.subtitle = subtitle
        self.control = control()
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            if let subtitle, !subtitle.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text(label)
                        .font(.system(size: 12.5, weight: .regular))
                        .foregroundStyle(MonitorColor.text)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(MonitorColor.secondary)
                        .lineSpacing(1)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                control
                    .fixedSize(horizontal: true, vertical: false)
            } else {
                Text(label)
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
