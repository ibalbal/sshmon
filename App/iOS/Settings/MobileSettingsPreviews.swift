import SSHMonCore
import SwiftUI
import SSHMonShared

// MARK: - Previews

#if DEBUG
@MainActor
private struct SettingsPreviewHost: View {
    let model: MobileAppModel

    init(serverURL: String?) {
        let m = MobileAppModel(autoBootstrap: false, terminalAppearanceStore: .makeIsolated())
        m.authStore.configureForPreview(serverURL: serverURL, username: "y")
        self.model = m
    }

    var body: some View {
        MobileSettingsView()
            .environment(model)
            .environment(model.authStore)
            .environment(model.fleetStore)
            .environment(model.terminalStore)
            .environment(model.alertStore)
            .environment(model.cockpitStore)
    }
}

#Preview("设置 · 深色") { SettingsPreviewHost(serverURL: "https://api.sshmon.com").preferredColorScheme(.dark) }
#Preview("设置 · 浅色") { SettingsPreviewHost(serverURL: "https://api.sshmon.com").preferredColorScheme(.light) }
#Preview("设置 · HTTP 警告") { SettingsPreviewHost(serverURL: "http://203.0.113.10:8090").preferredColorScheme(.dark) }
#Preview("登录卡片 · 深色") {
    let model = MobileAppModel(autoBootstrap: false, terminalAppearanceStore: .makeIsolated())
    NavigationStack {
        AccountSettingsView()
    }
    .environment(model)
    .environment(model.authStore)
    .preferredColorScheme(.dark)
}
#Preview("两步验证弹窗") {
    let authStore = AuthStore.makeIsolated().store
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
