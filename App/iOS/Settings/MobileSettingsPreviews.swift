import SwiftUI
import SSHMonShared

// MARK: - Previews

#if DEBUG
@MainActor
private struct SettingsPreviewHost: View {
    let model: MobileAppModel
    let watchState: WatchLinkState?
    let watchSyncedAt: Date?

    init(serverURL: String?, watchState: WatchLinkState? = .reachable, watchSyncedAt: Date? = Date()) {
        let m = MobileAppModel(autoBootstrap: false)
        m.authStore.configureForPreview(serverURL: serverURL, username: "y")
        self.model = m
        self.watchState = watchState
        self.watchSyncedAt = watchSyncedAt
    }

    var body: some View {
        MobileSettingsView(previewWatchState: watchState, previewWatchSyncedAt: watchSyncedAt)
            .environment(model)
            .environment(model.authStore)
            .environment(model.fleetStore)
            .environment(model.terminalStore)
            .environment(model.alertStore)
            .environment(model.watchBridge)
    }
}

#Preview("设置 · 深色") { SettingsPreviewHost(serverURL: "https://api.sshmon.com").preferredColorScheme(.dark) }
#Preview("设置 · 浅色") { SettingsPreviewHost(serverURL: "https://api.sshmon.com").preferredColorScheme(.light) }
#Preview("设置 · HTTP 警告") { SettingsPreviewHost(serverURL: "http://139.224.194.32:8090").preferredColorScheme(.dark) }
#Preview("登录卡片 · 深色") {
    let model = MobileAppModel(autoBootstrap: false)
    NavigationStack {
        AccountSettingsView()
    }
    .environment(model)
    .environment(model.authStore)
    .preferredColorScheme(.dark)
}
#Preview("两步验证弹窗") {
    let authStore = AuthStore()
    AccountTwoFactorSheet(
        username: "admin",
        serverAddress: "https://api.sshmon.com",
        onVerify: { _ in },
        onCancel: {}
    )
    .environment(authStore)
    .preferredColorScheme(.dark)
}
#endif
