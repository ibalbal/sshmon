import SwiftUI
import SSHMonShared

/// Demo-mode banner inviting the user to sign in or add an SSH host.
struct FleetDemoModeBanner: View {
    let onTap: () -> Void

    var body: some View {
        Button {
            onTap()
        } label: {
            HStack(spacing: 8) {
                Circle()
                    .fill(MobilePalette.accentText)
                    .frame(width: 6, height: 6)
                Text("当前为演示数据 · 登录账号或添加 SSH 主机")
                    .font(MobileType.captionMedium)
                    .foregroundStyle(MobilePalette.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(MobileType.micro)
                    .foregroundStyle(MobilePalette.muted)
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 40)
        }
        .buttonStyle(.plain)
    }
}
