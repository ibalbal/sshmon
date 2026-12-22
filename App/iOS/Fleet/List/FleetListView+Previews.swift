import SSHMonCore
import SwiftUI
import SSHMonShared

// MARK: - Previews (All Fleet List States, Dark & Light + AX3)

#if DEBUG
@MainActor
private struct FleetListPreviewHost: View {
    let model: MobileAppModel

    init(
        hosts: [HostSnapshot] = FleetStore.demoFleetSnapshots(),
        loggedIn: Bool = true,
        isDemo: Bool = false,
        hasPolled: Bool = true,
        pollError: String = "",
        searchQuery: String = ""
    ) {
        let m = MobileAppModel(autoBootstrap: false, terminalAppearanceStore: .makeIsolated())
        if loggedIn {
            m.authStore.configureForPreview(serverURL: "https://api.sshmon.com", username: "y")
        }
        m.fleetStore.configureForPreview(
            cloudHosts: hosts,
            isDemoMode: isDemo,
            hasCompletedInitialPoll: hasPolled,
            pollError: pollError,
            lastPollAt: Date(),
            searchQuery: searchQuery
        )
        self.model = m
    }

    var body: some View {
        FleetDashboardView()
            .environment(model)
            .environment(model.authStore)
            .environment(model.fleetStore)
            .environment(model.terminalStore)
            .environment(model.alertStore)
            .environment(model.orchestrationStore)
    }
}

#Preview("服务器 · 深色") { FleetListPreviewHost().preferredColorScheme(.dark) }
#Preview("服务器 · 浅色") { FleetListPreviewHost().preferredColorScheme(.light) }
#Preview("服务器 · AX3") { FleetListPreviewHost().environment(\.dynamicTypeSize, .accessibility3).preferredColorScheme(.dark) }
#endif
