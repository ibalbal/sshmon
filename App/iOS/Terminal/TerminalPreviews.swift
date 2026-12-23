import SSHMonShared
import SSHMonCore
import SwiftTerm
import SwiftUI

// MARK: - Previews (Terminal Launcher & Full-Screen States, Dark & Light)

#if DEBUG
private enum TerminalPreviewFixtures {
    static let sampleANSI =
        "\u{001B}[32mdeploy@prod-01\u{001B}[0m:\u{001B}[34m~\u{001B}[0m$ top -bn1 | head -12\r\n" +
        "top - 12:03:18 up 12 days,  load: 7.62 6.90 5.41\r\n" +
        "Tasks: 214 total,   3 running\r\n" +
        "%Cpu(s): \u{001B}[33m93.8 us\u{001B}[0m,  3.1 sy,  2.6 id\r\n" +
        "MiB Mem :  16012 total,   6744 used\r\n\r\n" +
        "  PID USER      %CPU %MEM COMMAND\r\n" +
        " 2817 app       \u{001B}[33m71.2\u{001B}[0m  18.4 java\r\n" +
        " 4410 app        9.8   3.1 node\r\n" +
        "  921 root       4.4   1.2 dockerd\r\n" +
        " 3302 postgres   2.1   6.7 postgres\r\n" +
        "\u{001B}[32mdeploy@prod-01\u{001B}[0m:\u{001B}[34m~\u{001B}[0m$ "

    @MainActor
    static func launcherModel(hasSessions: Bool, hasRecent: Bool) -> MobileAppModel {
        let appearanceStore = TerminalAppearanceStore.makeIsolated()
        let m = MobileAppModel(autoBootstrap: false, terminalAppearanceStore: appearanceStore)
        m.fleetStore.configureForPreview(cloudHosts: FleetStore.demoFleetSnapshots(), isDemoMode: false)
        if hasRecent {
            let srv = ServerDefinition(
                id: FleetStore.demoIDs[0], name: "prod-01", host: "10.0.0.10", port: 22,
                username: "deploy", authentication: .password, privateKeyPath: "",
                usesSSHConfig: false, connectionTimeoutSeconds: 20
            )
            m.fleetStore.configureForPreview(cloudHosts: FleetStore.demoFleetSnapshots(), localServers: [srv], isDemoMode: false)
        }
        m.authStore.configureForPreview(serverURL: "https://preview.example", liveVerified: true)
        if hasSessions {
            let s1 = MobileTerminalSessionController.makePreviewSession(
                title: "prod-01", linkKind: .connected, cols: 120, rows: 40,
                sampleOutput: sampleANSI,
                hostView: MobileTerminalView(frame: .zero, windowRenderProvider: m.windowRenderRegistry),
                appearanceStore: appearanceStore, checkpoints: m.terminalCheckpointStore
            )
            let s2 = MobileTerminalSessionController.makePreviewSession(
                title: "mysql-01", linkKind: .connecting, cols: 80, rows: 24,
                hostView: MobileTerminalView(frame: .zero, windowRenderProvider: m.windowRenderRegistry),
                appearanceStore: appearanceStore, checkpoints: m.terminalCheckpointStore
            )
            m.terminalStore.registerSessions([s1, s2], selecting: s1.id)
        }
        return m
    }

    @MainActor
    static func fullScreenStore(
        linkKind: MobileTerminalSessionController.PreviewLinkKind,
        sessionCount: Int = 3
    ) -> TerminalStore {
        let appearanceStore = TerminalAppearanceStore.makeIsolated()
        let registry = MobileTerminalWindowRenderRegistry()
        let checkpoints = TerminalCheckpointStore(
            directory: FileManager.default.temporaryDirectory.appendingPathComponent("airtty-preview-\(UUID().uuidString)", isDirectory: true)
        )
        let store = TerminalStore(
            appearanceStore: appearanceStore,
            windowRenderProvider: registry,
            checkpoints: checkpoints,
            layoutStore: TerminalWorkspaceLayoutStore(directoryURL: AirTTYDataRoot.memory().paths.file("layout"))
        )
        let titles = ["prod-01", "mysql-01", "staging", "worker-01"]
        var list: [MobileTerminalSessionController] = []
        for idx in 0..<max(1, sessionCount) {
            let kind: MobileTerminalSessionController.PreviewLinkKind
            if idx == 0 {
                kind = linkKind
            } else if idx == 1 {
                kind = .connecting
            } else if idx == 2 {
                kind = .failed("connection reset")
            } else {
                kind = .connected
            }
            list.append(
                MobileTerminalSessionController.makePreviewSession(
                    title: titles[idx % titles.count],
                    linkKind: kind,
                    sampleOutput: sampleANSI,
                    hostView: MobileTerminalView(frame: .zero, windowRenderProvider: registry),
                    appearanceStore: appearanceStore,
                    checkpoints: checkpoints
                )
            )
        }
        store.registerSessions(list, selecting: list.first?.id, presentWorkspace: true)
        return store
    }
}

@MainActor
private struct TerminalLauncherPreviewHost: View {
    let model: MobileAppModel
    var body: some View {
        CockpitTerminalsView()
            .environment(model.cockpitStore)
            .environment(model.orchestrationStore)
            .environment(model)
            .environment(model.authStore)
            .environment(model.fleetStore)
            .environment(model.terminalStore)
            .environment(model.alertStore)
            .task {
                let trust = model.authStore.makeTerminalTrustContext(store: model.terminalCheckpointStore)
                await model.terminalStore.activateVerifiedAccount(trust)
            }
    }
}

#Preview("终端启动页 · 无会话 深色") { TerminalLauncherPreviewHost(model: TerminalPreviewFixtures.launcherModel(hasSessions: false, hasRecent: true)).preferredColorScheme(.dark) }
#Preview("终端启动页 · 无会话 浅色") { TerminalLauncherPreviewHost(model: TerminalPreviewFixtures.launcherModel(hasSessions: false, hasRecent: true)).preferredColorScheme(.light) }
#Preview("终端启动页 · 有会话 深色") { TerminalLauncherPreviewHost(model: TerminalPreviewFixtures.launcherModel(hasSessions: true, hasRecent: true)).preferredColorScheme(.dark) }
#Preview("终端启动页 · 有会话 浅色") { TerminalLauncherPreviewHost(model: TerminalPreviewFixtures.launcherModel(hasSessions: true, hasRecent: true)).preferredColorScheme(.light) }
#Preview("终端启动页 · 无最近连接 深色") { TerminalLauncherPreviewHost(model: TerminalPreviewFixtures.launcherModel(hasSessions: false, hasRecent: false)).preferredColorScheme(.dark) }
#Preview("终端启动页 · 无最近连接 浅色") { TerminalLauncherPreviewHost(model: TerminalPreviewFixtures.launcherModel(hasSessions: false, hasRecent: false)).preferredColorScheme(.light) }

#Preview("全屏终端 · 连接中 深色") { MobileFullScreenTerminalView().environment(TerminalPreviewFixtures.fullScreenStore(linkKind: .connecting)).preferredColorScheme(.dark) }
#Preview("全屏终端 · 连接中 浅色") { MobileFullScreenTerminalView().environment(TerminalPreviewFixtures.fullScreenStore(linkKind: .connecting)).preferredColorScheme(.light) }
#Preview("全屏终端 · 已连接 深色") { MobileFullScreenTerminalView().environment(TerminalPreviewFixtures.fullScreenStore(linkKind: .connected)).preferredColorScheme(.dark) }
#Preview("全屏终端 · 已连接 浅色") { MobileFullScreenTerminalView().environment(TerminalPreviewFixtures.fullScreenStore(linkKind: .connected)).preferredColorScheme(.light) }
#Preview("全屏终端 · 断开横幅 深色") { MobileFullScreenTerminalView().environment(TerminalPreviewFixtures.fullScreenStore(linkKind: .failed("timeout"))).preferredColorScheme(.dark) }
#Preview("全屏终端 · 断开横幅 浅色") { MobileFullScreenTerminalView().environment(TerminalPreviewFixtures.fullScreenStore(linkKind: .failed("timeout"))).preferredColorScheme(.light) }
#Preview("全屏终端 · 多标签滚动 深色") { MobileFullScreenTerminalView().environment(TerminalPreviewFixtures.fullScreenStore(linkKind: .connected, sessionCount: 4)).preferredColorScheme(.dark) }
#Preview("全屏终端 · 多标签滚动 浅色") { MobileFullScreenTerminalView().environment(TerminalPreviewFixtures.fullScreenStore(linkKind: .connected, sessionCount: 4)).preferredColorScheme(.light) }
#Preview("全屏终端 · 横屏 深色", traits: .landscapeLeft) { MobileFullScreenTerminalView().environment(TerminalPreviewFixtures.fullScreenStore(linkKind: .connected)).preferredColorScheme(.dark) }
#Preview("全屏终端 · 横屏 浅色", traits: .landscapeLeft) { MobileFullScreenTerminalView().environment(TerminalPreviewFixtures.fullScreenStore(linkKind: .connected)).preferredColorScheme(.light) }
#Preview("全屏终端 · 字号浮层 深色") { MobileFullScreenTerminalView(previewShowFontHUD: true).environment(TerminalPreviewFixtures.fullScreenStore(linkKind: .connected)).preferredColorScheme(.dark) }
#Preview("全屏终端 · 字号浮层 浅色") { MobileFullScreenTerminalView(previewShowFontHUD: true).environment(TerminalPreviewFixtures.fullScreenStore(linkKind: .connected)).preferredColorScheme(.light) }
#endif
