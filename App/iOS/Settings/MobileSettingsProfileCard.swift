import SwiftUI
import SSHMonShared

// MARK: - 1. Control Plane Profile Hero Card

struct MobileSettingsProfileCard: View {
    @Environment(AuthStore.self) private var authStore

    var body: some View {
        let encrypted = authStore.authBundle.map { HostSnapshotEndpoint.isEncrypted($0.serverUrl) } ?? true
        let initial: String = {
            if let name = authStore.authBundle?.user.username.trimmingCharacters(in: .whitespacesAndNewlines),
               let first = name.first {
                return String(first).uppercased()
            }
            return ""
        }()

        return NavigationLink {
            AccountSettingsView()
        } label: {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    avatar(initial: initial, encrypted: encrypted)

                    if let bundle = authStore.authBundle {
                        let domain = HostSnapshotEndpoint.displayHost(from: bundle.serverUrl)
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 7) {
                                Text(bundle.user.username)
                                    .font(MobileType.headline)
                                    .foregroundStyle(MobilePalette.text)
                                    .lineLimit(1)

                                Text(encrypted ? "TLS 已加密" : "未加密")
                                    .font(MobileType.monoMicro)
                                    .foregroundStyle(encrypted ? MobilePalette.pulse : MobilePalette.amber)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2.5)
                                    .background(
                                        (encrypted ? MobilePalette.pulse : MobilePalette.amber).opacity(0.13),
                                        in: Capsule()
                                    )
                                    .fixedSize()
                            }

                            Text(domain.isEmpty ? bundle.serverUrl : domain)
                                .font(MobileType.monoCaption)
                                .foregroundStyle(MobilePalette.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("登录组网账号")
                                .font(MobileType.headline)
                                .foregroundStyle(MobilePalette.text)
                            Text("同步多机实时快照、桌面小组件与 APNs 告警")
                                .font(MobileType.caption)
                                .foregroundStyle(MobilePalette.secondary)
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 4)

                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(MobilePalette.muted)
                }

                Divider().overlay(MobilePalette.line)

                HStack {
                    Text(authStore.authBundle != nil ? "云端组网账号 · 实时同步中" : "未绑定云端控制平面")
                        .font(MobileType.caption)
                        .foregroundStyle(MobilePalette.secondary)
                    Spacer(minLength: 4)
                    Text(authStore.authBundle != nil ? "管理账号" : "立即登录")
                        .font(MobileType.monoCaptionStrong)
                        .foregroundStyle(MobilePalette.accentText)
                }
            }
            .padding(16)
            .serverCard()
        }
        .buttonStyle(BentoCardPressStyle())
    }

    private func avatar(initial: String, encrypted: Bool) -> some View {
        ZStack(alignment: .bottomTrailing) {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [MobilePalette.avatarGradientTop, MobilePalette.avatarGradientBottom],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .frame(width: 48, height: 48)
                .overlay {
                    if initial.isEmpty {
                        Image(systemName: "person.fill")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(Color.white)
                    } else {
                        Text(initial)
                            .font(.system(size: 18, weight: .bold, design: .rounded))
                            .foregroundStyle(Color.white)
                    }
                }

            if authStore.authBundle != nil {
                Image(systemName: encrypted ? "lock.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(Color.white)
                    .frame(width: 17, height: 17)
                    .background(encrypted ? MobilePalette.pulse : MobilePalette.amber, in: Circle())
                    .overlay(Circle().stroke(MobilePalette.surface, lineWidth: 2))
                    .offset(x: 3, y: 3)
            }
        }
        .accessibilityHidden(true)
    }
}
