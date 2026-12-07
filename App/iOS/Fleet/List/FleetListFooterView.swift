import SSHMonCore
import SwiftUI
import SSHMonShared

/// Timestamp and data-source footer at the bottom of `FleetDashboardView`.
struct FleetListFooterView: View {
    @Environment(AuthStore.self) private var authStore
    @Environment(FleetStore.self) private var fleetStore

    var body: some View {
        let timeText = fleetStore.lastPollAt.map { MobileFormat.clockTime($0) } ?? MobileFormat.clockTime(Date())
        let sourceText: String = {
            if fleetStore.isDemoMode && authStore.authBundle == nil && fleetStore.localServers.isEmpty {
                return "演示数据"
            }
            if let bundle = authStore.authBundle {
                let host = HostSnapshotEndpoint.displayHost(from: bundle.serverUrl)
                return host.isEmpty ? "云端" : host
            }
            return "本地 SSH"
        }()

        return Text("更新于 \(timeText) · \(sourceText) · 右滑或点 >_ 直达终端")
            .font(MobileType.monoMicro)
            .foregroundStyle(MobilePalette.muted)
            .frame(maxWidth: .infinity, alignment: .center)
    }
}
