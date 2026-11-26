import SwiftUI

// MARK: - 5. Quiet Apple Footer Link

struct MobileSettingsAboutFooterLink: View {
    let versionText: String

    var body: some View {
        NavigationLink {
            AboutSettingsSubpage(versionText: versionText)
        } label: {
            HStack(spacing: 6) {
                Text("关于 SSH Mon")
                Text("·")
                Text("v\(versionText)")
                    .font(MobileType.monoCaption)
                Text("·")
                Text("端到端加密")
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
            }
            .font(MobileType.caption)
            .foregroundStyle(MobilePalette.muted)
            .frame(maxWidth: .infinity, minHeight: 36)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
