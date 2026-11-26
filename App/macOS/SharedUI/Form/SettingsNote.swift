import SwiftUI

struct SettingsNote: View {
    let text: String
    var icon = "info.circle"
    var tone: Color = MonitorColor.secondary

    var body: some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .medium))
                .frame(width: 14)
                .padding(.top, 1.5)
                .foregroundStyle(tone)
                .accessibilityHidden(true)
            Text(text)
                .font(.system(size: 11))
                .foregroundStyle(MonitorColor.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .lineSpacing(1.5)
        }
    }
}
