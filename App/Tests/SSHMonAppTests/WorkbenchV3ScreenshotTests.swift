import AppKit
import SwiftUI
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonShared

/// Opt-in offscreen visual verification harness for the AirTTY v3 `Bot / 终端 / 节点` redesign.
/// Activated when `TEST_RUNNER_AIRTTY_RENDER_V3_SHOTS=1` (or an absolute output directory path) is set.
final class WorkbenchV3ScreenshotTests: XCTestCase {
    private static let defaultArtifactDir =
        "/Users/y/.gemini/antigravity-cli/brain/9c61fa31-1b61-45ca-bd1e-f83bbcdb3847"

    @MainActor
    func testRenderV3WorkbenchScreenshotsWhenRequested() async throws {
        guard let rawFlag = ProcessInfo.processInfo.environment["AIRTTY_RENDER_V3_SHOTS"],
              !rawFlag.isEmpty, rawFlag != "0" else {
            return
        }
        let outputDir = rawFlag == "1" ? Self.defaultArtifactDir : rawFlag
        _ = NSApplication.shared
        let outURL = URL(fileURLWithPath: outputDir, isDirectory: true)
        try FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)

        let servers = [
            ServerDefinition(name: "prod-api-01", host: "203.0.113.10", username: "ops", peerNodeID: "peer-prod", isPeerSelfHost: true),
            ServerDefinition(name: "gpu-build-02", host: "203.0.113.11", username: "ci"),
            ServerDefinition(name: "mysql-primary", host: "203.0.113.12", username: "dba"),
            ServerDefinition(name: "bastion-tokyo", host: "203.0.113.13", username: "admin", jumpChannelID: UUID()),
            ServerDefinition(name: "staging-web", host: "203.0.113.14", username: "dev"),
        ]
        let model = AppModel(isDemo: true, initialServers: servers)
        model.meshController.status.loggedIn = true
        model.meshController.status.signalConnected = true
        model.meshController.status.user = MeshUserInfo(id: "u-demo", username: "alex.ops")

        let fixedNow = Date()
        model.workbenchQuotaCoordinator.seedDemoSnapshots(now: fixedNow)
        model.seedDemoBotsIfNeeded(now: fixedNow)

        // Add 2 realistic standalone manual `终端` sessions (separate from Bot-owned sessions!).
        let standaloneRemote = try XCTUnwrap(model.createAdditionalTerminalSession(for: servers[0].id))
        standaloneRemote.showPreview()
        standaloneRemote.tabState.remoteDirectory = "/srv/airtty-api"
        standaloneRemote.tabState.activeCommand = "tail -f access.log"
        standaloneRemote.tabState.activityState = .runningCommand
        standaloneRemote.core?.send(.text("\r\n\u{1b}[32m2026-12-08 13:42:08\u{1b}[0m GET /v1/health 200 1.8ms\r\n"))
        standaloneRemote.core?.send(.text("\u{1b}[32m2026-12-08 13:42:09\u{1b}[0m POST /v1/agent/quotas/report 200 0.9ms\r\n"))
        standaloneRemote.core?.send(.text("\u{1b}[36mops@prod-api-01\u{1b}[0m:\u{1b}[34m/srv/airtty-api\u{1b}[0m$ "))

        let localStandaloneID = TerminalTabID()
        model.workbenchApp.localSessions = [
            WorkbenchSessionItem(
                id: localStandaloneID,
                nodeID: WorkbenchNodeItem.localMacNodeID,
                title: "zsh · ~/ios/sshmon",
                directory: "~/ios/sshmon",
                statusText: "空闲",
                isConnected: true,
                isDetached: false,
                hasUnreadOutput: false,
                launchCommand: "zsh",
                agentKind: nil,
                turnState: .idle,
                pendingApproval: nil,
                isDemoPreview: true
            ),
        ]

        let bots = model.workbenchBotStore.bots
        let workingBot = bots[0]
        let pausedBot = bots[1]

        // Enrich the working Bot's active terminal preview output for crisp inspection.
        if let activeSID = workingBot.activeSessionID, let term = model.session(byTabID: activeSID) {
            term.core?.send(.text("\r\n\u{1b}[1;36m▶ [claude]\u{1b}[0m Running regression suite on prod-api-01...\r\n"))
            term.core?.send(.text("\u{1b}[32mPASS\u{1b}[0m  mesh/agent  TestAutonomousPolicyBlocksTierC (0.04s)\r\n"))
            term.core?.send(.text("\u{1b}[32mPASS\u{1b}[0m  mesh/agent  TestResumeSchedulerPersistsAcrossWake (0.11s)\r\n"))
            term.core?.send(.text("\u{1b}[33mRUN \u{1b}[0m  mesh/netd   TestQuotaDualWindowRemainingPercent...\r\n"))
        }

        let controller = model.makeWorkbenchWindow()
        let state = controller.state
        state.sidebarWidth = WorkbenchLayoutMetrics.sidebarDefaultWidth
        state.sidebarVisible = true
        state.companionVisible = false
        state.app.pendingApprovals = []
        state.botComposerVisible = true
        state.terminalCmdKBarVisible = false

        // 1. Dark: Bot stage (3-section sidebar, 3-part Bot rows, multi-node pills, live terminal, 36pt instruction bar, 26pt quota footer).
        model.selectWorkbenchBot(workingBot.id, in: controller)
        try await renderView(
            WorkbenchRootView(model: model, state: state)
                .ignoresSafeArea(.container, edges: .top)
                .withAppLanguageEnvironment(),
            size: CGSize(width: 1280, height: 780),
            appearance: .darkAqua,
            model: model,
            to: outURL.appendingPathComponent("v3-dark-bot-stage.png")
        )

        // 1b. Dark: Bot conversation + `◫ 分屏` child CLI terminal side-by-side.
        state.botStageMode = .conversation
        state.botSplitTerminalVisible = true
        try await renderView(
            WorkbenchRootView(model: model, state: state)
                .ignoresSafeArea(.container, edges: .top)
                .withAppLanguageEnvironment(),
            size: CGSize(width: 1280, height: 780),
            appearance: .darkAqua,
            model: model,
            to: outURL.appendingPathComponent("v31-dark-bot-split.png")
        )
        state.botSplitTerminalVisible = false

        // 1c. Dark: CreateBotSheet (primary node picker, 5-CLI badges, sprite & engine selector).
        let createSheet = CreateBotSheet(
            nodes: model.workbenchNodes,
            initialNodeID: WorkbenchNodeItem.localMacNodeID,
            initialDirectory: "~/data/ios/sshmon",
            globalDefaults: .lockedDefault,
            usedSprites: model.workbenchBotStore.activeBots.map(\.spriteID),
            detectedCLIsForNode: { nid in WorkbenchBotStore.makeDemoDiscovery(for: nid) },
            isProbingNode: { _ in false },
            onProbeNode: { _ in },
            onCancel: {},
            onCreate: { _ in }
        )
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(AirTTYPalette.Border.card, lineWidth: 1)
        }
        .padding(16)
        .background(Color(red: 0.08, green: 0.09, blue: 0.11))
        .withAppLanguageEnvironment()
        try await renderView(
            createSheet,
            size: CGSize(width: 560, height: 680),
            appearance: .darkAqua,
            model: model,
            to: outURL.appendingPathComponent("v31-dark-create-bot-sheet.png")
        )

        // 2. Dark: Pure standalone `终端` selected (ZERO Bot header, ZERO AI input bar clutter, clean 64pt chrome).
        model.selectWorkbenchSession(nodeID: servers[0].id, sessionID: standaloneRemote.tabID, in: controller)
        state.terminalCmdKBarVisible = false
        state.pinTerminalAIBar = false
        try await renderView(
            WorkbenchRootView(model: model, state: state)
                .ignoresSafeArea(.container, edges: .top)
                .withAppLanguageEnvironment(),
            size: CGSize(width: 1280, height: 780),
            appearance: .darkAqua,
            model: model,
            to: outURL.appendingPathComponent("v3-dark-pure-terminal.png")
        )

        // 3. Dark: Pure terminal with `⌘K` `"召唤 Bot 接手当前目录"` inline bar open.
        state.terminalCmdKBarVisible = true
        try await renderView(
            WorkbenchRootView(model: model, state: state)
                .ignoresSafeArea(.container, edges: .top)
                .withAppLanguageEnvironment(),
            size: CGSize(width: 1280, height: 780),
            appearance: .darkAqua,
            model: model,
            to: outURL.appendingPathComponent("v3-dark-terminal-cmdk.png")
        )

        // 4. Dark: QuotaPopoverView (5 detected CLIs + dual-window remaining % bars & Bot failover).
        let popoverCard = QuotaPopoverView(
            snapshots: model.workbenchQuotaCoordinator.orderedSnapshots,
            detectedCLIs: model.workbenchQuotaCoordinator.localDetectedCLIs,
            isRefreshing: false,
            activeBot: pausedBot,
            globalDefaults: .lockedDefault,
            suggestedAlternateEngine: "codex",
            now: fixedNow,
            onRefresh: {},
            onChangeBotQuotaStrategy: { _ in },
            onSwitchBotEngineNow: { _ in }
        )
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(AirTTYPalette.Border.card, lineWidth: 1)
        }
        .padding(16)
        .background(Color(red: 0.08, green: 0.09, blue: 0.11))
        .withAppLanguageEnvironment()

        try await renderView(
            popoverCard,
            size: CGSize(width: 416, height: 620),
            appearance: .darkAqua,
            model: model,
            to: outURL.appendingPathComponent("v3-dark-quota-popover.png")
        )

        // 5. Light Aqua: Bot with pausedQuota hourglass banner + Tier B approval bar (`本 Bot 放手跑`, no duplicate shortcut hint) + logged-out footer.
        state.terminalCmdKBarVisible = false
        model.meshController.status.loggedIn = false
        model.meshController.status.user = nil
        let pausedTab = try XCTUnwrap(pausedBot.activeSessionID.flatMap(model.session(byTabID:)))
        pausedTab.core?.send(.text("\r\n\u{1b}[33m⏳ Rate limit reached (5h window 0% left). Scheduled auto-resume queued.\u{1b}[0m\r\n"))
        // The approval comes from the pane the paused Bot's tab shows.
        let tierBApproval = WorkbenchPendingApproval(
            id: "demo-bot-tierb",
            requester: .pane(pausedTab.splitContainer.displaySession.id),
            nodeID: servers[2].id,
            nodeTitle: "mysql-primary",
            agentKind: .claude,
            toolName: "Bash",
            commandPreview: "mysql -e \"CREATE INDEX idx_orders_created_at ON orders(created_at);\"",
            targetPath: "/var/lib/mysql/migrations/20261208_orders_idx.sql",
            riskTier: .tierB,
            createdAt: fixedNow,
            expiresAt: fixedNow.addingTimeInterval(240)
        )
        state.app.pendingApprovals = [tierBApproval]
        state.inboxExpanded = true
        model.selectWorkbenchBot(pausedBot.id, in: controller)
        try await renderView(
            WorkbenchRootView(model: model, state: state)
                .ignoresSafeArea(.container, edges: .top)
                .withAppLanguageEnvironment(),
            size: CGSize(width: 1280, height: 780),
            appearance: .aqua,
            model: model,
            to: outURL.appendingPathComponent("v3-light-bot-approval-quota.png")
        )

        // 6. Narrow 760×480 dark window (<960pt mutex, >=420pt terminal floor, compact `5h 62% · 周 78%` fold).
        state.app.pendingApprovals = []
        model.meshController.status.loggedIn = true
        model.meshController.status.user = MeshUserInfo(id: "u-demo", username: "alex.ops")
        model.selectWorkbenchBot(workingBot.id, in: controller)
        state.sidebarVisible = true
        state.companionVisible = true // Must auto-collapse below 960pt!
        state.sidebarWidth = 256
        try await renderView(
            WorkbenchRootView(model: model, state: state)
                .ignoresSafeArea(.container, edges: .top)
                .withAppLanguageEnvironment(),
            size: CGSize(width: 760, height: 480),
            appearance: .darkAqua,
            model: model,
            to: outURL.appendingPathComponent("v3-narrow-760x480.png")
        )

        await model.shutdown()
    }

    @MainActor
    private func renderView<Content: View>(
        _ content: Content,
        size: CGSize,
        appearance name: NSAppearance.Name,
        model: AppModel,
        to url: URL
    ) async throws {
        let appearance = NSAppearance(named: name)
        model.updateAppAppearance(name == .darkAqua ? .dark : .light)
        let targetFrame = NSRect(x: 60, y: 60, width: size.width, height: size.height)
        let window = WorkspaceWindow(
            contentRect: targetFrame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.titlebarSeparatorStyle = .none
        window.appearance = appearance
        window.minSize = NSSize(width: 320, height: 320)

        let container = NSView(frame: NSRect(origin: .zero, size: size))
        container.autoresizesSubviews = true
        container.autoresizingMask = [.width, .height]
        container.appearance = appearance

        let hosting = NSHostingView(rootView: content)
        hosting.safeAreaRegions = []
        hosting.sizingOptions = []
        hosting.frame = container.bounds
        hosting.autoresizingMask = [.width, .height]
        hosting.appearance = appearance
        container.addSubview(hosting)

        let vc = NSViewController()
        vc.view = container
        window.contentViewController = vc
        window.setFrame(targetFrame, display: false)
        window.orderBack(nil)
        container.frame = NSRect(origin: .zero, size: size)
        hosting.frame = container.bounds
        container.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        window.setFrame(targetFrame, display: true)
        container.layoutSubtreeIfNeeded()

        XCTAssertEqual(hosting.bounds.width, size.width, accuracy: 1, url.lastPathComponent)
        XCTAssertEqual(hosting.bounds.height, size.height, accuracy: 1, url.lastPathComponent)

        let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try png.write(to: url, options: .atomic)
        window.contentViewController = nil
        window.contentView = nil
        window.orderOut(nil)
    }
}
