import SwiftUI
import SSHMonShared

// MARK: - S0 Insecure HTTP Warning

struct MobileSettingsInsecureHTTPBanner: View {
    let onRelogin: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(MobileType.footnoteStrong)
                    .foregroundStyle(MobilePalette.amber)
                    .padding(.top, 1)
                Text("当前服务器使用明文 HTTP，Apple Watch 与小组件云端同步不可用")
                    .font(MobileType.footnoteMedium)
                    .foregroundStyle(MobilePalette.text)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button {
                onRelogin()
            } label: {
                Text("改用 HTTPS 重新登录")
                    .font(MobileType.footnoteStrong)
                    .frame(maxWidth: .infinity, minHeight: 40)
                    .background(MobilePalette.amber.opacity(0.16), in: Capsule())
                    .foregroundStyle(MobilePalette.amber)
            }
            .buttonStyle(PressableButtonStyle())
        }
        .padding(14)
        .serverCard(fill: MobilePalette.surface, border: MobilePalette.amber.opacity(0.32))
    }
}
