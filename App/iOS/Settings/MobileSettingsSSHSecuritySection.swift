import SwiftUI
import SSHMonShared

// MARK: - 3. Monochrome Pro SSH & Security Group

struct MobileSettingsSSHSecuritySection: View {
    @Environment(AuthStore.self) private var authStore
    @Environment(FleetStore.self) private var fleetStore

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("SSH 与安全凭证")
                .font(MobileType.captionStrong)
                .foregroundStyle(MobilePalette.secondary)
                .padding(.leading, 6)

            VStack(spacing: 0) {
                if authStore.authBundle != nil {
                    NavigationLink {
                        MeshDevicesSubpage()
                    } label: {
                        MobileSettingsMonochromeNavRow(symbol: "network", title: "组网设备节点", count: authStore.remoteMeshPeers.count)
                    }
                    .buttonStyle(.plain)

                    Divider().overlay(MobilePalette.line).padding(.leading, 56)
                }

                NavigationLink {
                    LocalServersSubpage()
                } label: {
                    MobileSettingsMonochromeNavRow(symbol: "server.rack", title: "本地 SSH 主机", count: fleetStore.localServers.count)
                }
                .buttonStyle(.plain)

                Divider().overlay(MobilePalette.line).padding(.leading, 56)

                NavigationLink {
                    JumpChannelsSubpage()
                } label: {
                    MobileSettingsMonochromeNavRow(symbol: "point.3.connected.trianglepath.dotted", title: "SSH 跳板通道", count: fleetStore.jumpChannels.count)
                }
                .buttonStyle(.plain)

                Divider().overlay(MobilePalette.line).padding(.leading, 56)

                NavigationLink {
                    TrustedHostKeysSubpage()
                } label: {
                    MobileSettingsMonochromeNavRow(symbol: "key", title: "受信任主机指纹", count: authStore.trustedHostKeys.count)
                }
                .buttonStyle(.plain)

                Divider().overlay(MobilePalette.line).padding(.leading, 14)

                AirTTYBypassSettingsRow()
            }
            .serverCard()
        }
    }
}
