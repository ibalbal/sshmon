import SwiftUI
import SSHMonCore

struct SidebarAccountFooter: View {
    var mesh: MeshDaemonController
    let onOpenAccount: () -> Void
    @State private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var displayName: String {
        let raw = cleanLabel(mesh.status.user?.username ?? "")
        return raw.isEmpty ? "已登录账号" : raw
    }

    private var initialLetter: String {
        String(displayName.prefix(1)).uppercased()
    }

    var body: some View {
        Button(action: onOpenAccount) {
            HStack(spacing: 9) {
                ZStack(alignment: .bottomTrailing) {
                    if mesh.status.loggedIn {
                        Circle()
                            .fill(MonitorColor.mint.opacity(0.16))
                            .frame(width: 28, height: 28)
                            .overlay {
                                Text(initialLetter)
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(MonitorColor.mint)
                            }
                            .overlay {
                                Circle()
                                    .strokeBorder(MonitorColor.mint.opacity(0.32), lineWidth: 0.75)
                            }
                        Circle()
                            .fill(mesh.status.signalConnected ? MonitorColor.mint : MonitorColor.copper)
                            .frame(width: 7.5, height: 7.5)
                            .overlay {
                                Circle().strokeBorder(SettingsPalette.sidebar, lineWidth: 1.5)
                            }
                            .offset(x: 1, y: 1)
                    } else {
                        Circle()
                            .fill(SettingsPalette.subtleFill)
                            .frame(width: 28, height: 28)
                            .overlay {
                                Image(systemName: "person.crop.circle.badge.plus")
                                    .font(.system(size: 13.5, weight: .medium))
                                    .foregroundStyle(MonitorColor.secondary)
                            }
                    }
                }

                VStack(alignment: .leading, spacing: 1.5) {
                    Text(mesh.status.loggedIn ? displayName : "登录 / 注册账号")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(MonitorColor.text)
                        .lineLimit(1)

                    Text(
                        mesh.status.loggedIn
                            ? (mesh.status.signalConnected ? "组网在线 · \(mesh.onlinePeerCount) 节点" : "重连服务器中…")
                            : "组网互联与跨端同步"
                    )
                    .font(.system(size: 10))
                    .foregroundStyle(
                        mesh.status.loggedIn
                            ? (mesh.status.signalConnected ? MonitorColor.secondary : MonitorColor.copper)
                            : SettingsPalette.tertiaryText
                    )
                    .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Image(systemName: mesh.status.loggedIn ? "chevron.up.chevron.down" : "arrow.right")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(SettingsPalette.tertiaryText)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .background(
                hovered ? SettingsPalette.selectedSidebar : SettingsPalette.subtleFill,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(hovered ? SettingsPalette.fieldBorder : SettingsPalette.cardBorder, lineWidth: 0.75)
            }
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
        .help(mesh.status.loggedIn ? "查看账号状态、切换或退出登录" : "点击登录或注册 SSH Mon 组网与云同步账号")
        .accessibilityLabel(mesh.status.loggedIn ? "当前已登录账号 \(displayName)" : "登录或注册账号")
    }
}
