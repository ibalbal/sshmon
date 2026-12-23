import SSHMonCore
import SwiftTerm
import SwiftUI
import UIKit
import SSHMonShared

#if DEBUG
@MainActor
struct DebugLaunchOptions {
    static let isRouteSnapshot: Bool = {
        let options = parse()
        guard options.isDemo, let screen = options.screen else { return false }
        return ["terminal", "terminal-split", "terminal-observer", "terminal-recovery", "fleet", "nodes"].contains(screen)
    }()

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
        "\u{001B}[48;5;24m\u{001B}[38;5;255m \u{E0A0} main \u{001B}[48;5;236m\u{001B}[38;5;24m\u{E0B0}\u{001B}[38;5;156m prod-01 \u{001B}[0m\u{001B}[38;5;236m\u{E0B0}\u{001B}[0m$ btop --utf-force\r\n" +
        "\u{001B}[36m╭─ 系统实时负载 (CoreText CTLine 缓存 + 120Hz) ─╮\u{001B}[0m\r\n" +
        "\u{001B}[36m│\u{001B}[0m CPU  \u{001B}[32m▁▂▃▄▅▆▇█\u{001B}[0m  71.2% · MEM  \u{001B}[33m▁▂▃▃▄▅\u{001B}[0m  42.1%   \u{001B}[36m│\u{001B}[0m\r\n" +
        "\u{001B}[36m╰───────────────────────────────────────────────╯\u{001B}[0m\r\n" +
        "  VITE v6.1.0  ready in 148 ms  ➜  Local: \u{001B}[36mhttp://localhost:5173/\u{001B}[0m\r\n" +
        "\u{001B}[33m⠋\u{001B}[0m Claude Code · 正在分析日志 (/var/log/nginx/access.log)\r\n" +
        "Do you want to proceed?\r\n" +
        "\u{001B}[32m❯ 1. Yes, allow tool execution\u{001B}[0m\r\n" +
        "  2. No\r\n"
}
#endif

@main
struct SSHMonIOSApp: App {
    @UIApplicationDelegateAdaptor(PushNotificationCoordinator.self) private var appDelegate
    @State private var model: MobileAppModel
    @Environment(\.scenePhase) private var scenePhase

    #if DEBUG
    private let debugOptions: DebugLaunchOptions
    @State private var didApplyDemoBroadcast = false
    #endif

    init() {
        #if DEBUG
        let opts = DebugLaunchOptions.parse()
        self.debugOptions = opts
        if ProcessInfo.processInfo.arguments.contains("--run-ios-unit-tests") {
            let isolated = TerminalAppearanceStore.makeIsolated(suiteName: "com.airtty.ios.test.root")
            let isolatedAuthKeychain = MobileKeychainStore(service: "com.airtty.ios.test.root.auth")
            _model = State(initialValue: MobileAppModel(
                autoBootstrap: false,
                terminalAppearanceStore: isolated,
                authKeychainStore: isolatedAuthKeychain
            ))
        } else if opts.isDemo || opts.screen != nil {
            let demoAppearanceStore = TerminalAppearanceStore.makeIsolated(
                suiteName: "com.airtty.ios.demo.terminalAppearance"
            )
            let demoModel = MobileAppModel(
                autoBootstrap: false,
                terminalAppearanceStore: demoAppearanceStore,
                authKeychainStore: MobileKeychainStore(service: "com.airtty.ios.demo.auth")
            )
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
                demoModel.cockpitStore.loadDemoData()
                demoModel.orchestrationStore.loadDemoData(); demoModel.ecosystemStore.loadDemoData()
                demoModel.orchestrationStore.recomputeNodeScores(hosts: demoModel.fleetStore.mergedHosts, localServers: demoModel.fleetStore.localServers, peers: demoModel.authStore.daemonStatus.peers, isDemoMode: true)
            }
            switch opts.screen {
            case "inbox", "alerts":
                demoModel.selectedTab = .inbox
            case "detail":
                demoModel.selectedTab = .nodes
                demoModel.dashboardPath = [FleetStore.demoIDs[0]]
            case "terminal", "terminal-split", "terminal-observer", "terminal-recovery", "fleet", "nodes":
                let renderRegistry = demoModel.windowRenderRegistry
                let checkpoints = demoModel.terminalCheckpointStore
                let s1 = MobileTerminalSessionController.makePreviewSession(
                    title: "prod-01", subtitle: "node-preview",
                    target: .init(serverID: FleetStore.demoIDs[0].uuidString, peerNodeID: "node-preview", peerService: .peer),
                    route: .init(kind: .lan, engine: .netd, rttMs: 4, bypassTUN: true,
                                 interface: "en0", peerService: .peer, observedAt: .now),
                    linkKind: opts.screen == "terminal-observer" ? .observer(controllerName: "Mac Studio") : .connected,
                    cols: 80, rows: 24,
                    sampleOutput: DebugLaunchOptions.sampleTerminalANSI,
                    hostView: MobileTerminalView(frame: .zero, windowRenderProvider: renderRegistry),
                    appearanceStore: demoAppearanceStore, checkpoints: checkpoints
                )
                let s2 = MobileTerminalSessionController.makePreviewSession(
                    title: "mysql-01", subtitle: "dba@mysql-01:22",
                    target: .init(serverID: FleetStore.demoIDs[1].uuidString, host: "10.0.0.11", port: 22, username: "dba"),
                    route: .init(kind: .direct, engine: .sshcore, rttMs: 24, observedAt: .now),
                    linkKind: .connected, cols: 80, rows: 24,
                    sampleOutput: "\u{001B}[32mdba@mysql-01\u{001B}[0m:~$ SHOW PROCESSLIST;\r\n+----+------+-----------+------+---------+------+\r\n| Id | User | Host      | db   | Command | Time |\r\n+----+------+-----------+------+---------+------+\r\n| 42 | app  | 10.0.0.10 | prod | Query   |    0 |\r\n+----+------+-----------+------+---------+------+\r\n",
                    hostView: MobileTerminalView(frame: .zero, windowRenderProvider: renderRegistry),
                    appearanceStore: demoAppearanceStore, checkpoints: checkpoints
                )
                let s3 = MobileTerminalSessionController.makePreviewSession(
                    title: "staging", linkKind: .failed("connection reset"), cols: 80, rows: 24,
                    hostView: MobileTerminalView(frame: .zero, windowRenderProvider: renderRegistry),
                    appearanceStore: demoAppearanceStore, checkpoints: checkpoints
                )
                demoModel.terminalStore.registerSessions([s1, s2, s3], selecting: s1.id)
                if opts.screen == "terminal-split" {
                    _ = demoModel.terminalStore.openSessionInRightSplit(s2.id)
                    _ = demoModel.terminalStore.focusSession(id: s1.id)
                }
                if opts.screen == "terminal-recovery" {
                    demoModel.authStore.configureForPreview(serverURL: "https://preview.example", liveVerified: true)
                    let trust = demoModel.authStore.makeTerminalTrustContext(store: checkpoints)
                    Task { await demoModel.terminalStore.activateVerifiedAccount(trust) }
                    demoModel.selectedTab = .terminal
                    demoModel.terminalStore.isPresentingWorkspace = false
                } else if opts.screen == "fleet" || opts.screen == "nodes" {
                    demoModel.selectedTab = .nodes
                    demoModel.dashboardPath = []
                } else {
                    demoModel.selectedTab = .terminal
                    demoModel.terminalStore.isPresentingWorkspace = true
                }
            case "settings":
                demoModel.selectedTab = .settings
            default:
                break
            }
            _model = State(initialValue: demoModel)
        } else {
            _model = State(initialValue: MobileAppModel(dataRoot: .process))
        }
        #else
        _model = State(initialValue: MobileAppModel(dataRoot: .process))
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
                cockpitStore: model.cockpitStore,
                orchestrationStore: model.orchestrationStore
            )
            .task {
                #if DEBUG
                if DebugLaunchOptions.isRouteSnapshot
                    || ProcessInfo.processInfo.arguments.contains("--run-ios-unit-tests") { return }
                #endif
                do {
                    let client = try MobileBridgeClient.connectionClient()
                    AirTTYConnectionPresentation.shared.observe(
                        client,
                        bindingRegistry: model.fleetStore.credentialBindingRegistry,
                        passwordCommitter: model.fleetStore.configuration
                    )
                    #if DEBUG
                    if debugOptions.isDemo || debugOptions.screen != nil { return }
                    #endif
                    await model.authStore.observePeerRoutes(client.events)
                } catch {
                    AirTTYConnectionPresentation.shared.serviceUnavailable()
                    NSLog("AirTTY connection presentation failed to start: %@", error.localizedDescription)
                }
            }
            .onOpenURL { url in
                model.handleIncomingURL(url)
            }

            #if DEBUG
            let configuredRoot: AnyView = {
                if let dtSize = debugOptions.dynamicTypeSize {
                    return AnyView(root.environment(\.dynamicTypeSize, dtSize))
                }
                return AnyView(root)
            }()
            configuredRoot
                .onChange(of: model.terminalStore.canBroadcastInput) { _, canBroadcast in
                    guard debugOptions.screen == "terminal-split",
                          !didApplyDemoBroadcast,
                          canBroadcast else { return }
                    didApplyDemoBroadcast = true
                    model.terminalStore.setBroadcastInputEnabled(true)
                }
                .task {
                if ProcessInfo.processInfo.arguments.contains("--run-ios-unit-tests") {
                    let report = await MobileIOSFeatureVerificationSuite.runAll()
                    var lines: [String] = ["PASSED=\(report.passed) FAILED=\(report.failed.count)"]
                    lines.append(contentsOf: report.passedNames.map { "PASS\t\($0)" })
                    lines.append(contentsOf: report.failed.map { "FAIL\t\($0)" })
                    let summary = lines.joined(separator: "\n") + "\n"
                    if let outIdx = ProcessInfo.processInfo.arguments.firstIndex(where: { $0.hasPrefix("--test-report=") }) {
                        let path = String(ProcessInfo.processInfo.arguments[outIdx].dropFirst("--test-report=".count))
                        do {
                            try summary.write(toFile: path, atomically: true, encoding: .utf8)
                        } catch {
                            NSLog("[IOS-TEST] Failed to write report to %@: %@", path, error.localizedDescription)
                        }
                    }
                    print("[IOS-TEST SUMMARY] PASSED=\(report.passed) FAILED=\(report.failed.count)")
                    exit(report.allPassed ? 0 : 1)
                }
            }
            #else
            root
            #endif
        }
        .onChange(of: scenePhase) { oldPhase, newPhase in
            #if DEBUG
            if DebugLaunchOptions.isRouteSnapshot { return }
            #endif
            model.setSceneActive(newPhase == .active)
            if newPhase == .background {
                Task { await model.terminalStore.saveAllCheckpoints() }
                MobileLifecycleCoordinator.shared.notifyEnvironment(.sleep)
            } else if oldPhase == .background {
                MobileLifecycleCoordinator.shared.notifyEnvironment(.wake)
            }
        }
    }
}

private struct RootTabShell: View {
    @Bindable var model: MobileAppModel
    let authStore: AuthStore
    let fleetStore: FleetStore
    @Bindable var terminalStore: TerminalStore
    let alertStore: AlertStore
    @Bindable var cockpitStore: CockpitInboxStore
    @Bindable var orchestrationStore: CockpitOrchestrationStore
    @Namespace private var terminalZoomNS

    private var inboxBadgeTotal: Int {
        cockpitStore.inboxBadgeCount + orchestrationStore.inboxBadgeCount + alertStore.triggeredAlertCount
    }

    var body: some View {
        tabShellContent
            .environment(model).environment(authStore).environment(fleetStore)
            .environment(terminalStore).environment(alertStore)
            .environment(cockpitStore).environment(orchestrationStore).environment(model.ecosystemStore)
            .environment(\.terminalZoomNamespace, terminalZoomNS)
            .tint(MobilePalette.accentText)
            .preferredColorScheme(model.appearanceMode.colorScheme)
            .safeAreaInset(edge: .top, spacing: 0) { AirTTYConnectionAttention().padding(.horizontal) }
            .airttyConnectionPrompts(isActive: !terminalStore.isPresentingWorkspace)
            .fullScreenCover(isPresented: $terminalStore.isPresentingWorkspace, onDismiss: {
                model.updateFleetVisibility()
            }) {
                MobileFullScreenTerminalView()
                    .environment(terminalStore)
                    .environment(model)
                    .environment(authStore)
                    .environment(fleetStore)
                    .environment(cockpitStore)
                    .environment(orchestrationStore).environment(model.ecosystemStore)
                    .safeAreaInset(edge: .top, spacing: 0) { AirTTYConnectionAttention().padding(.horizontal) }
                    .airttyConnectionPrompts()
                    .preferredColorScheme(model.appearanceMode.colorScheme)
                    .zoomTransitionDestination(sourceID: "terminalCover", in: terminalZoomNS)
            }
            .sheet(item: $cockpitStore.selectedApprovalForDetail) { item in
                CockpitApprovalDetailSheet(item: item)
                    .environment(model).environment(authStore).environment(cockpitStore)
                    .preferredColorScheme(model.appearanceMode.colorScheme)
            }
            .sheet(item: $cockpitStore.selectedAutopilotForDiff) { summary in
                CockpitAutopilotDiffSheet(summary: summary)
                    .environment(model).environment(cockpitStore)
                    .preferredColorScheme(model.appearanceMode.colorScheme)
            }
            .sheet(item: $orchestrationStore.selectedDAGRun) { run in
                CockpitDAGProgressSheet(run: run)
                    .environment(model).environment(orchestrationStore)
                    .preferredColorScheme(model.appearanceMode.colorScheme)
            }
            .sheet(item: $orchestrationStore.selectedAIOpsCard) { card in
                CockpitAIOpsDetailSheet(card: card)
                    .environment(model).environment(authStore).environment(terminalStore)
                    .environment(cockpitStore).environment(orchestrationStore).environment(model.ecosystemStore)
                    .preferredColorScheme(model.appearanceMode.colorScheme)
            }
            .sheet(item: $orchestrationStore.selectedScoreSheet) { selection in
                FleetDispatchScoreSheet(
                    selection: selection,
                    recommendedHandoff: orchestrationStore.handoffSuggestion,
                    onOpenHandoffTarget: { model.openTerminalFromIdentifier(sessionID: nil, nodeID: $0) }
                )
                .preferredColorScheme(model.appearanceMode.colorScheme)
            }
            .modifier(MobileEcosystemSheetsModifier(ecosystemStore: model.ecosystemStore, model: model, isActive: !terminalStore.isPresentingWorkspace))
    }

    @ViewBuilder
    private var tabShellContent: some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            TabView(selection: $model.selectedTab) {
                Tab("待处理", systemImage: "tray.and.arrow.down", value: MobileTab.inbox) {
                    CockpitInboxView()
                }
                .badge(inboxBadgeTotal)

                Tab("终端", systemImage: "terminal", value: MobileTab.terminal) {
                    CockpitTerminalsView()
                }
                .badge(terminalStore.waitingApprovalCount)

                Tab("节点", systemImage: "server.rack", value: MobileTab.nodes) {
                    FleetDashboardView()
                }

                Tab("设置", systemImage: "gearshape", value: MobileTab.settings) {
                    MobileSettingsView()
                }

                Tab("搜索", systemImage: "magnifyingglass", value: MobileTab.search, role: .search) {
                    FleetSearchTabView()
                }
            }
            .tabViewStyle(.sidebarAdaptable)
            .tabBarMinimizeBehavior(.onScrollDown)
        } else {
            legacyTabView
        }
        #else
        legacyTabView
        #endif
    }

    private var legacyTabView: some View {
        TabView(selection: $model.selectedTab) {
            CockpitInboxView()
                .tabItem { Label("待处理", systemImage: "tray.and.arrow.down") }
                .badge(inboxBadgeTotal)
                .tag(MobileTab.inbox)

            CockpitTerminalsView()
                .tabItem { Label("终端", systemImage: "terminal") }
                .badge(terminalStore.waitingApprovalCount)
                .tag(MobileTab.terminal)

            FleetDashboardView()
                .tabItem { Label("节点", systemImage: "server.rack") }
                .tag(MobileTab.nodes)

            MobileSettingsView()
                .tabItem { Label("设置", systemImage: "gearshape") }
                .tag(MobileTab.settings)
        }
    }
}
