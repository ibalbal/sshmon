import SSHMonCore
import SwiftUI
import SSHMonPersistence
import SSHMonShared

// MARK: - Previews

#if DEBUG
@MainActor
private struct HostDetailPreviewHost: View {
    let model: MobileAppModel
    let hostID: UUID
    let noHistory: Bool

    init(hostIndex: Int, withSSH: Bool = true, noHistory: Bool = false) {
        let m = MobileAppModel(autoBootstrap: false, terminalAppearanceStore: .makeIsolated())
        let snaps = FleetStore.demoFleetSnapshots()
        let chosen = snaps[min(hostIndex, snaps.count - 1)]
        m.fleetStore.configureForPreview(cloudHosts: snaps, isDemoMode: true)
        if withSSH {
            let srv = ServerDefinition(
                id: chosen.hostID, name: chosen.name, host: "10.0.0.10", port: 22,
                username: "deploy", authentication: .password, privateKeyPath: "",
                usesSSHConfig: false, connectionTimeoutSeconds: 20
            )
            try? m.fleetStore.upsertServer(srv, basis: .unsaved, password: nil, privateKeyPEM: "", passphrase: "")
        }
        self.model = m
        self.hostID = chosen.hostID
        self.noHistory = noHistory
    }

    var body: some View {
        NavigationStack {
            MobileHostDetailView(hostID: hostID, previewForceNoHistory: noHistory)
        }
        .environment(model)
        .environment(model.authStore)
        .environment(model.fleetStore)
        .environment(model.terminalStore)
        .environment(model.alertStore)
    }
}

#Preview("主机详情 · 深色") { HostDetailPreviewHost(hostIndex: 0).preferredColorScheme(.dark) }
#Preview("主机详情 · 浅色") { HostDetailPreviewHost(hostIndex: 0).preferredColorScheme(.light) }
#Preview("主机详情 · 离线") { HostDetailPreviewHost(hostIndex: 5).preferredColorScheme(.dark) }
#endif
