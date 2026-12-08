import SwiftUI
import SSHMonCore
import SSHMonShared

struct SidebarAccountFooter: View {
    var mesh: MeshDaemonController
    var compact: Bool = false
    let onOpenAccount: () -> Void
    @State private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var displayName: String {
        let raw = cleanLabel(mesh.status.user?.username ?? "")
        return raw.isEmpty ? AppLanguageStore.shared.tr("已登录账号") : raw
    }

    private var initialLetter: String {
        String(displayName.prefix(1)).uppercased()
    }

    private var subtitleText: LocalizedStringKey {
        guard mesh.status.loggedIn else {
            return "组网互联与跨端同步"
        }
        switch mesh.serverSyncState {
        case .syncing:
            return "正在同步服务器…"
        case .synced(let addedCount, let totalCount):
            if addedCount > 0 {
                return "✓ 已同步 \(addedCount) 台设备"
            }
            return totalCount > 0 ? "✓ 已同步 \(totalCount) 台远端设备" : "✓ 设备列表已同步"
        case .idle:
            return mesh.status.signalConnected ? "组网在线 · \(mesh.onlinePeerCount) 节点" : "重连服务器中…"
        }
    }

    private var subtitleColor: Color {
        guard mesh.status.loggedIn else {
            return SettingsPalette.tertiaryText
        }
        switch mesh.serverSyncState {
        case .syncing:
            return MonitorColor.secondary
        case .synced:
            return MonitorColor.mint
        case .idle:
            return mesh.status.signalConnected ? MonitorColor.secondary : MonitorColor.copper
        }
    }

    var body: some View {
        Button {
            mesh.presentAccountSheet(registerMode: false)
            onOpenAccount()
        } label: {
            HStack(spacing: compact ? 7 : 9) {
                let avatarSize: CGFloat = compact ? 24 : 28
                ZStack(alignment: .bottomTrailing) {
                    if mesh.status.loggedIn {
                        Circle()
                            .fill(MonitorColor.mint.opacity(0.16))
                            .frame(width: avatarSize, height: avatarSize)
                            .overlay {
                                Text(initialLetter)
                                    .font(.system(size: compact ? 11 : 12, weight: .semibold))
                                    .foregroundStyle(MonitorColor.mint)
                            }
                            .overlay {
                                Circle()
                                    .strokeBorder(MonitorColor.mint.opacity(0.32), lineWidth: 0.75)
                            }
                        Circle()
                            .fill(mesh.status.signalConnected ? MonitorColor.mint : MonitorColor.copper)
                            .frame(width: compact ? 6.5 : 7.5, height: compact ? 6.5 : 7.5)
                            .overlay {
                                Circle().strokeBorder(SettingsPalette.sidebar, lineWidth: 1.4)
                            }
                            .offset(x: 1, y: 1)
                    } else {
                        Circle()
                            .fill(SettingsPalette.subtleFill)
                            .frame(width: avatarSize, height: avatarSize)
                            .overlay {
                                Image(systemName: "person.crop.circle.badge.plus")
                                    .font(.system(size: compact ? 12.5 : 13.5, weight: .medium))
                                    .foregroundStyle(MonitorColor.secondary)
                            }
                    }
                }

                VStack(alignment: .leading, spacing: compact ? 0.5 : 1.5) {
                    (mesh.status.loggedIn ? Text(verbatim: displayName) : Text("登录 / 注册账号"))
                        .font(.system(size: compact ? 11.5 : 12, weight: .semibold))
                        .foregroundStyle(MonitorColor.text)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    HStack(spacing: 4) {
                        if mesh.status.loggedIn, case .syncing = mesh.serverSyncState {
                            ProgressView()
                                .controlSize(.mini)
                                .scaleEffect(0.72)
                                .frame(width: 10, height: 10)
                        }
                        Text(subtitleText)
                            .font(.system(size: 10))
                            .foregroundStyle(subtitleColor)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if !compact {
                    Image(systemName: mesh.status.loggedIn ? "chevron.up.chevron.down" : "arrow.right")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(SettingsPalette.tertiaryText)
                }
            }
            .padding(.horizontal, compact ? 6 : 9)
            .padding(.vertical, compact ? 4 : 7)
            .background(
                hovered ? SettingsPalette.selectedSidebar : (compact ? Color.clear : SettingsPalette.subtleFill),
                in: RoundedRectangle(cornerRadius: compact ? 6 : 8, style: .continuous)
            )
            .overlay {
                if !compact {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(hovered ? SettingsPalette.fieldBorder : SettingsPalette.cardBorder, lineWidth: 0.75)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: compact ? 6 : 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hovered)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: mesh.serverSyncState)
        .help(mesh.status.loggedIn ? "查看账号状态、同步或退出登录" : "点击登录或注册 \(BrandConstants.displayName) 组网与云同步账号")
        .accessibilityLabel(mesh.status.loggedIn ? "当前已登录账号 \(displayName)" : "登录或注册账号")
    }
}
