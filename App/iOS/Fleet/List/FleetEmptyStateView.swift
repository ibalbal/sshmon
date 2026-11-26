import SwiftUI
import SSHMonShared

/// Empty-state view for `FleetDashboardView` (unauthenticated, no hosts, or no filter matches).
struct FleetEmptyStateView: View {
    @Environment(AuthStore.self) private var authStore
    @Environment(FleetStore.self) private var fleetStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let onShowLogin: () -> Void
    let onAddServer: () -> Void
    let onResetFilter: () -> Void

    var body: some View {
        if fleetStore.mergedHosts.isEmpty {
            if authStore.authBundle == nil {
                ContentUnavailableView {
                    Label {
                        Text("尚未接入服务器")
                    } icon: {
                        Image(systemName: "server.rack")
                            .foregroundStyle(MobilePalette.accentText)
                            .symbolEffect(.pulse, isActive: !reduceMotion)
                    }
                } description: {
                    Text("登录组网账号同步全部云端主机，添加本地 SSH 主机，或先体验演示数据。")
                } actions: {
                    VStack(spacing: 10) {
                        Button {
                            onShowLogin()
                        } label: {
                            Text("登录账号")
                                .font(MobileType.subheadlineStrong)
                                .frame(maxWidth: 220, minHeight: MobileMetrics.minTapSize)
                                .background(MobilePalette.ctaFill, in: Capsule())
                                .foregroundStyle(MobilePalette.ctaForeground)
                        }
                        .buttonStyle(PressableButtonStyle())

                        HStack(spacing: 10) {
                            Button {
                                onAddServer()
                            } label: {
                                Text("添加 SSH 主机")
                                    .font(MobileType.footnoteStrong)
                                    .padding(.horizontal, 16)
                                    .frame(minHeight: MobileMetrics.minTapSize)
                                    .serverCard(cornerRadius: 999)
                                    .foregroundStyle(MobilePalette.text)
                            }
                            .buttonStyle(PressableButtonStyle())

                            Button {
                                fleetStore.isDemoMode = true
                            } label: {
                                Text("体验演示")
                                    .font(MobileType.footnoteStrong)
                                    .padding(.horizontal, 16)
                                    .frame(minHeight: MobileMetrics.minTapSize)
                                    .serverCard(cornerRadius: 999)
                                    .foregroundStyle(MobilePalette.text)
                            }
                            .buttonStyle(PressableButtonStyle())
                        }
                    }
                }
            } else {
                ContentUnavailableView {
                    Label("暂无服务器", systemImage: "server.rack")
                } description: {
                    Text("当前账号下尚未上报节点，可添加一台本地 SSH 主机或在远端部署 sshmon-netd。")
                } actions: {
                    Button {
                        onAddServer()
                    } label: {
                        Text("添加 SSH 主机")
                            .font(MobileType.subheadlineStrong)
                            .padding(.horizontal, 22)
                            .frame(minHeight: MobileMetrics.minTapSize)
                            .background(MobilePalette.ctaFill, in: Capsule())
                            .foregroundStyle(MobilePalette.ctaForeground)
                    }
                    .buttonStyle(PressableButtonStyle())
                }
            }
        } else {
            ContentUnavailableView {
                Label("无匹配服务器", systemImage: "magnifyingglass")
            } description: {
                Text("尝试更换搜索关键词或切换筛选条件。")
            } actions: {
                Button("重置筛选") {
                    onResetFilter()
                }
                .buttonStyle(.bordered)
                .tint(MobilePalette.accentText)
            }
        }
    }
}
