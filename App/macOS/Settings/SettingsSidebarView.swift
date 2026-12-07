import SwiftUI
import SSHMonCore

struct SettingsSidebarView: View {
    var model: AppModel
    let onlineCount: Int
    let attentionCount: Int
    let onSelectFleet: () -> Void
    let onSelectRoute: (SettingsRoute) -> Void
    let onSelectGlobalPage: (GlobalSettingsPage) -> Void
    let onOpenAccount: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Color.clear
                .frame(height: 48)

            VStack(alignment: .leading, spacing: 2) {
                let fleetActive = model.settingsRoute == .connection || model.settingsRoute == .hostPanel
                sidebarRow(
                    symbol: "server.rack",
                    title: "服务器",
                    count: model.servers.isEmpty ? nil : "\(model.servers.count)",
                    selected: fleetActive,
                    hasAlert: attentionCount > 0,
                    action: onSelectFleet
                )

                let identitiesActive = model.settingsRoute == .identities
                sidebarRow(
                    symbol: "person.badge.key",
                    title: "身份凭证",
                    count: model.identities.isEmpty ? nil : "\(model.identities.count)",
                    selected: identitiesActive,
                    hasAlert: false
                ) {
                    onSelectRoute(.identities)
                }

                let channelsActive = model.settingsRoute == .channels
                sidebarRow(
                    symbol: "point.3.connected.trianglepath.dotted",
                    title: "跳板通道",
                    count: model.jumpChannels.isEmpty ? nil : "\(model.jumpChannels.count)",
                    selected: channelsActive,
                    hasAlert: false
                ) {
                    onSelectRoute(.channels)
                }

                let meshActive = model.settingsRoute == .mesh
                let peerCount = model.meshController.remotePeers.count
                sidebarRow(
                    symbol: "network.badge.shield.half.filled",
                    title: "组网与协作",
                    count: peerCount > 0 ? "\(peerCount)" : nil,
                    selected: meshActive,
                    hasAlert: false
                ) {
                    onSelectRoute(.mesh)
                }

                SettingsSidebarButton(selected: false, action: {
                    model.openWorkbenchTeamGovernance(.members)
                }) {
                    HStack(spacing: 10) {
                        Image(systemName: "person.2.badge.key")
                            .font(.system(size: 13, weight: .regular))
                            .foregroundStyle(MonitorColor.secondary)
                            .frame(width: 18)
                            .accessibilityHidden(true)
                        Text(verbatim: "团队治理与审计…")
                            .font(.system(size: 13, weight: .regular))
                            .foregroundStyle(MonitorColor.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 6)

            Text("偏好设置")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(SettingsPalette.tertiaryText)
                .padding(.horizontal, 20)
                .padding(.top, 22)
                .padding(.bottom, 6)

            VStack(alignment: .leading, spacing: 2) {
                let workspaceActive = model.settingsRoute == .global && (model.globalSettingsPage == .panels || model.globalSettingsPage == .strip)
                sidebarRow(
                    symbol: "macwindow.on.rectangle",
                    title: "悬浮外观",
                    count: nil,
                    selected: workspaceActive,
                    hasAlert: false
                ) {
                    onSelectGlobalPage(model.globalSettingsPage == .strip ? .strip : .panels)
                }

                let alertsActive = model.settingsRoute == .global && model.globalSettingsPage == .monitoring
                sidebarRow(
                    symbol: "bell",
                    title: "告警与历史",
                    count: nil,
                    selected: alertsActive,
                    hasAlert: false
                ) {
                    onSelectGlobalPage(.monitoring)
                }

                let systemActive = model.settingsRoute == .global && model.globalSettingsPage == .system
                sidebarRow(
                    symbol: "gearshape",
                    title: "通用与跨端",
                    count: nil,
                    selected: systemActive,
                    hasAlert: false
                ) {
                    onSelectGlobalPage(.system)
                }
            }
            .padding(.horizontal, 10)

            Spacer(minLength: 12)

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(onlineCount > 0 ? MonitorColor.mint.opacity(0.85) : SettingsPalette.tertiaryText.opacity(0.6))
                        .frame(width: 5.5, height: 5.5)
                    Text("\(onlineCount) 台采集中 · ⌥⌘M")
                        .font(.system(size: 10.5))
                        .foregroundStyle(SettingsPalette.tertiaryText)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    SidebarThemeQuickToggle(model: model)
                }
                .padding(.horizontal, 14)

                Rectangle()
                    .fill(SettingsPalette.divider)
                    .frame(height: 1)
                    .padding(.horizontal, 12)

                SidebarAccountFooter(
                    mesh: model.meshController,
                    onOpenAccount: onOpenAccount
                )
                .padding(.horizontal, 10)
            }
            .padding(.bottom, 12)
        }
        .frame(width: SettingsMetrics.sidebarWidth)
        .background(SettingsPalette.sidebar.ignoresSafeArea())
        .disabled(model.isUpdatingServers || model.isShuttingDown)
    }

    private func sidebarRow(
        symbol: String,
        title: LocalizedStringKey,
        count: String?,
        selected: Bool,
        hasAlert: Bool,
        action: @escaping () -> Void
    ) -> some View {
        SettingsSidebarButton(selected: selected, action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? MonitorColor.text : MonitorColor.secondary)
                    .frame(width: 18)
                    .accessibilityHidden(true)

                Text(title)
                    .font(.system(size: 13, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? MonitorColor.text : MonitorColor.secondary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                if hasAlert {
                    Circle()
                        .fill(MonitorColor.copper)
                        .frame(width: 5.5, height: 5.5)
                        .accessibilityLabel(Text("异常"))
                }

                if let count {
                    Text(count)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(SettingsPalette.tertiaryText)
                }
            }
        }
    }
}
