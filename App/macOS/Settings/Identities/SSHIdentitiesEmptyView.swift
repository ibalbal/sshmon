import SwiftUI

struct SSHIdentitiesEmptyView: View {
    let bannerMessage: String
    let extractableCount: Int
    let busy: Bool
    let onCreate: () -> Void
    let onImport: () -> Void
    let onExtract: () -> Void
    let onDismissBanner: () -> Void

    @State private var extractHovered = false

    var body: some View {
        VStack(spacing: 0) {
            if !bannerMessage.isEmpty {
                SSHIdentityStatusNoticeBar(message: bannerMessage, onDismiss: onDismissBanner)
            }

            Spacer(minLength: 24)

            VStack(alignment: .leading, spacing: 18) {
                Circle()
                    .fill(MonitorColor.mint.opacity(0.12))
                    .frame(width: 44, height: 44)
                    .overlay {
                        Image(systemName: "person.badge.key")
                            .font(.system(size: 18, weight: .medium))
                            .foregroundStyle(MonitorColor.mint)
                    }
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 6) {
                    Text("集中管理 SSH 身份凭证")
                        .font(.system(size: 19, weight: .bold))
                        .tracking(-0.2)
                        .foregroundStyle(MonitorColor.text)
                    Text("统一托管 Ed25519 密钥、钥匙串密码与 SSH 代理，在多台服务器和跳板通道间一键安全复用。")
                        .font(.system(size: 12.5))
                        .foregroundStyle(MonitorColor.secondary)
                        .lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(alignment: .leading, spacing: 12) {
                    bulletRow("lock.shield", "钥匙串本机隔离", "密码、口令与托管私钥仅存本机 ThisDeviceOnly 钥匙串，绝不写入明文配置。")
                    bulletRow("key.fill", "一键生成或导入密钥", "直接生成 Ed25519 密钥对并复制公钥，或安全导入已有本地私钥。")
                    bulletRow("link", "跨服务器与跳板复用", "多处资产共享同一凭证，更新密码或轮换密钥后全局自动生效。")
                }

                if extractableCount > 0 {
                    Button(action: onExtract) {
                        HStack(spacing: 6) {
                            Image(systemName: "sparkles")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(MonitorColor.blue)
                            Text("发现 \(extractableCount) 组现有连接凭证可归档复用")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(MonitorColor.text)
                            Spacer(minLength: 8)
                            Text("归档")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(MonitorColor.blue)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(
                            MonitorColor.blue.opacity(extractHovered ? 0.14 : 0.09),
                            in: RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 7.5, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(busy)
                    .onHover { extractHovered = !busy && $0 }
                }

                HStack(spacing: 10) {
                    Button("新建身份凭证", action: onCreate)
                        .buttonStyle(SettingsPrimaryButtonStyle())
                        .fixedSize()
                        .disabled(busy)

                    Button("导入本地密钥…", action: onImport)
                        .buttonStyle(SettingsNeutralButtonStyle())
                        .fixedSize()
                        .disabled(busy)
                }
                .padding(.top, 2)
            }
            .frame(maxWidth: 400, alignment: .leading)
            .padding(.horizontal, 28)

            Spacer(minLength: 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(SettingsPalette.canvas)
    }

    private func bulletRow(_ symbol: String, _ title: LocalizedStringKey, _ caption: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(MonitorColor.secondary)
                .frame(width: 16, height: 18)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(MonitorColor.text)
                Text(caption)
                    .font(.system(size: 11.5))
                    .foregroundStyle(SettingsPalette.tertiaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
