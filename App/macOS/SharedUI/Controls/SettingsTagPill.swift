import SwiftUI

struct SettingsTagPill: View {
    let text: String
    var tint: Color = MonitorColor.secondary

    var body: some View {
        Text(text)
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
