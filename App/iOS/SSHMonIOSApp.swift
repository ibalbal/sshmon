import SSHMonCore
import SwiftUI
import UIKit
import SSHMonShared

#if DEBUG
@MainActor
private struct DebugLaunchOptions {
    let isDemo: Bool
    let screen: String?
    let appearance: MobileAppearanceMode?
    let dynamicTypeSize: DynamicTypeSize?

    static func parse(_ arguments: [String] = ProcessInfo.processInfo.arguments) -> DebugLaunchOptions {
        let isDemo = arguments.contains("--demo")
        var screen: String?
        var appearance: MobileAppearanceMode?
        var dtSize: DynamicTypeSize?

        for arg in arguments {
            if arg.hasPrefix("--screen=") {
                screen = String(arg.dropFirst("--screen=".count)).lowercased()
            } else if arg.hasPrefix("--appearance=") {
                let raw = String(arg.dropFirst("--appearance=".count)).lowercased()
                switch raw {
                case "dark": appearance = .dark
                case "light": appearance = .light
                case "system": appearance = .system
                default: break
                }
            } else if arg.hasPrefix("--dynamic-type=") {
                let raw = String(arg.dropFirst("--dynamic-type=".count)).lowercased()
                dtSize = parseDynamicTypeSize(raw)
            }
        }

        return DebugLaunchOptions(
            isDemo: isDemo,
            screen: screen,
            appearance: appearance,
            dynamicTypeSize: dtSize
        )
    }

    private static func parseDynamicTypeSize(_ raw: String) -> DynamicTypeSize? {
        switch raw {
        case "xsmall", "xs": return .xSmall
        case "small", "s": return .small
        case "medium", "m": return .medium
        case "large", "l": return .large
        case "xlarge", "xl": return .xLarge
        case "xxlarge", "xxl": return .xxLarge
        case "xxxlarge", "xxxl": return .xxxLarge
        case "accessibility1", "ax1": return .accessibility1
        case "accessibility2", "ax2": return .accessibility2
        case "accessibility3", "ax3": return .accessibility3
        case "accessibility4", "ax4": return .accessibility4
        case "accessibility5", "ax5": return .accessibility5
        default: return nil
        }
    }

    static let sampleTerminalANSI =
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
}
#endif

@main
struct SSHMonIOSApp: App {
    @UIApplicationDelegateAdaptor(PushNotificationCoordinator.self) private var appDelegate
    @State private var model: MobileAppModel
    @Environment(\.scenePhase) private var scenePhase

    #if DEBUG
    private let debugOptions: DebugLaunchOptions
    #endif

    init() {
        #if DEBUG
        let opts = DebugLaunchOptions.parse()
        self.debugOptions = opts
        if opts.isDemo || opts.screen != nil {
            let demoModel = MobileAppModel(autoBootstrap: false)
            if let appearance = opts.appearance {
                demoModel.appearanceMode = appearance
            }
            if opts.isDemo {
                demoModel.authStore.configureForPreview(serverURL: "https://api.sshmon.com", username: "y")
                let demoLocalServers = [
                    ServerDefinition(
                        id: FleetStore.demoIDs[0], name: "prod-01", host: "10.0.0.10", port: 22,
                        username: "deploy", authentication: .password, privateKeyPath: "",
                        usesSSHConfig: false, connectionTimeoutSeconds: 20
                    ),
                    ServerDefinition(
                        id: FleetStore.demoIDs[1], name: "mysql-01", host: "10.0.0.11", port: 22,
                        username: "dba", authentication: .password, privateKeyPath: "",
                        usesSSHConfig: false, connectionTimeoutSeconds: 20
                    ),
                    ServerDefinition(
                        id: FleetStore.demoIDs[2], name: "worker-01", host: "10.0.0.12", port: 22,
                        username: "deploy", authentication: .password, privateKeyPath: "",
                        usesSSHConfig: false, connectionTimeoutSeconds: 20
                    ),
                    ServerDefinition(
                        id: FleetStore.demoIDs[3], name: "edge-gw", host: "10.0.0.13", port: 22,
                        username: "ops", authentication: .password, privateKeyPath: "",
                        usesSSHConfig: false, connectionTimeoutSeconds: 20
                    ),
                ]
                demoModel.fleetStore.configureForPreview(
                    cloudHosts: FleetStore.demoFleetSnapshots(),
                    localServers: demoLocalServers,
                    isDemoMode: false,
                    hasCompletedInitialPoll: true,
                    lastPollAt: Date()
                )
                demoModel.alertStore.configureForPreview(
                    events: AlertStore.demoAlertEvents(),
                    readIDs: [AlertStore.demoHistoricalReadEventID]
                )
            }
            switch opts.screen {
            case "fleet":
                demoModel.selectedTab = .dashboard
                demoModel.dashboardPath = []
            case "detail":
                demoModel.selectedTab = .dashboard
                demoModel.dashboardPath = [FleetStore.demoIDs[0]]
            case "terminal":
                demoModel.selectedTab = .terminal
                let s1 = MobileTerminalSessionController.makePreviewSession(
                    title: "prod-01", phase: .connected, cols: 80, rows: 24,
                    sampleOutput: DebugLaunchOptions.sampleTerminalANSI
                )
                let s2 = MobileTerminalSessionController.makePreviewSession(
                    title: "mysql-01", phase: .connecting, cols: 80, rows: 24
                )
                let s3 = MobileTerminalSessionController.makePreviewSession(
                    title: "staging", phase: .failed("connection reset"), cols: 80, rows: 24
                )
                demoModel.terminalStore.sessions = [s1, s2, s3]
                demoModel.terminalStore.selectedSessionID = s1.id
                demoModel.terminalStore.isPresentingWorkspace = true
            case "alerts":
                demoModel.selectedTab = .alerts
            case "settings":
                demoModel.selectedTab = .settings
            default:
                break
            }
            _model = State(initialValue: demoModel)
        } else {
            _model = State(initialValue: MobileAppModel())
        }
        #else
        _model = State(initialValue: MobileAppModel())
        #endif
    }

    var body: some Scene {
        WindowGroup {
            let root = RootTabShell(
                model: model,
                authStore: model.authStore,
                fleetStore: model.fleetStore,
                terminalStore: model.terminalStore,
                alertStore: model.alertStore,
                watchBridge: model.watchBridge,
                demoWatchConnected: {
                    #if DEBUG
                    return debugOptions.isDemo
                    #else
                    return false
                    #endif
                }()
            )
            .onChange(of: scenePhase) { _, newPhase in
                model.setSceneActive(newPhase == .active)
            }
            .onOpenURL { url in
                model.handleIncomingURL(url)
            }

            #if DEBUG
            if let dtSize = debugOptions.dynamicTypeSize {
                root.environment(\.dynamicTypeSize, dtSize)
            } else {
                root
            }
            #else
            root
            #endif
        }
    }
}

private struct RootTabShell: View {
    @Bindable var model: MobileAppModel
    let authStore: AuthStore
    let fleetStore: FleetStore
    @Bindable var terminalStore: TerminalStore
    let alertStore: AlertStore
    let watchBridge: WatchBridge
    let demoWatchConnected: Bool
    @Namespace private var terminalZoomNS

    var body: some View {
        tabShellContent
            .environment(model)
            .environment(authStore)
            .environment(fleetStore)
            .environment(terminalStore)
            .environment(alertStore)
            .environment(watchBridge)
            .environment(\.terminalZoomNamespace, terminalZoomNS)
            .tint(MobilePalette.accentText)
            .preferredColorScheme(model.appearanceMode.colorScheme)
            .fullScreenCover(isPresented: $terminalStore.isPresentingWorkspace, onDismiss: {
                model.updateFleetVisibility()
            }) {
                MobileFullScreenTerminalView()
                    .environment(terminalStore)
                    .environment(model)
                    .environment(authStore)
                    .environment(fleetStore)
                    .preferredColorScheme(model.appearanceMode.colorScheme)
                    .zoomTransitionDestination(sourceID: "terminalCover", in: terminalZoomNS)
            }
    }

    @ViewBuilder
    private var tabShellContent: some View {
        if #available(iOS 26.0, *) {
            TabView(selection: $model.selectedTab) {
                Tab("服务器", systemImage: "server.rack", value: MobileTab.dashboard) {
                    FleetDashboardView()
                }

                Tab("终端", systemImage: "terminal", value: MobileTab.terminal) {
                    MobileTerminalWorkspaceView()
                }

                Tab("告警", systemImage: "bell", value: MobileTab.alerts) {
                    MobileAlertsView()
                }
                .badge(alertStore.triggeredAlertCount)

                Tab("设置", systemImage: "gearshape", value: MobileTab.settings) {
                    MobileSettingsView(
                        previewWatchState: demoWatchConnected ? .reachable : nil,
                        previewWatchSyncedAt: demoWatchConnected ? Date() : nil
                    )
                }

                Tab("搜索", systemImage: "magnifyingglass", value: MobileTab.search, role: .search) {
                    FleetSearchTabView()
                }
            }
            .tabBarMinimizeBehavior(.onScrollDown)
        } else {
            TabView(selection: $model.selectedTab) {
                FleetDashboardView()
                    .tabItem {
                        Label("服务器", systemImage: "server.rack")
                    }
                    .tag(MobileTab.dashboard)

                MobileTerminalWorkspaceView()
                    .tabItem {
                        Label("终端", systemImage: "terminal")
                    }
                    .tag(MobileTab.terminal)

                MobileAlertsView()
                    .tabItem {
                        Label("告警", systemImage: "bell")
                    }
                    .badge(alertStore.triggeredAlertCount)
                    .tag(MobileTab.alerts)

                MobileSettingsView(
                    previewWatchState: demoWatchConnected ? .reachable : nil,
                    previewWatchSyncedAt: demoWatchConnected ? Date() : nil
                )
                    .tabItem {
                        Label("设置", systemImage: "gearshape")
                    }
                    .tag(MobileTab.settings)
            }
        }
    }
}
