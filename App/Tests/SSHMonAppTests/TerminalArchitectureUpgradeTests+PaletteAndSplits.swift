import SSHMonShared
import AppKit
import Foundation
import SSHMonTestSupport
import SwiftUI
import SwiftTerm
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore

extension TerminalArchitectureUpgradeTests {

    // MARK: - 4. AI CLI `WaitingApproval` First-Class State, Capsule Action & System Notifications

    @MainActor
    func testWaitingApprovalFirstClassStateNotificationsAndExactPaneFocusRouting() async throws {
        _ = NSApplication.shared
        TerminalApprovalRegistry.shared.removeAllForTesting()
        defer { TerminalApprovalRegistry.shared.removeAllForTesting() }

        let route = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 5, observedAt: .now)
        let service = FakeConnectionService(defaultRoute: route)
        let serverA = ServerDefinition(name: "app-a", host: "10.0.10.1", username: "deploy")
        let serverB = ServerDefinition(name: "app-b", host: "10.0.10.2", username: "deploy")
        let model = AppModel(
            isDemo: false,
            autoLaunchMeshDaemon: false,
            initialServers: [serverA, serverB],
            connectionService: service
        )
        var deliveredPayloads: [TerminalNotificationPayload] = []
        let (notifStream, notifReceipt) = AsyncStream<TerminalNotificationPayload>.makeStream()
        defer { notifReceipt.finish() }
        model.services.options.terminalNotificationSinkForTesting = { payload in
            deliveredPayloads.append(payload)
            notifReceipt.yield(payload)
        }
        defer {
            model.services.options.terminalNotificationSinkForTesting = nil
        }

        let workspace = try XCTUnwrap(model.openWorkspaceTerminal(for: serverA.id))

        // Open a second tab on serverA and split it horizontally onto serverB!
        workspace.addSameServerTab()
        XCTAssertEqual(workspace.openTabs.count, 2)
        let tab1 = workspace.openTabs[0]
        let tab2 = workspace.openTabs[1]

        let companionPane = try XCTUnwrap(
            tab2.splitContainer.split(axis: .horizontal, from: tab2.id, server: serverB)
        )
        companionPane.shellIntegrationAutoInject = false
        companionPane.terminal.frame = NSRect(x: 0, y: 0, width: 640, height: 360)
        companionPane.refreshDimensions()

        let companionPTY: FakePTYHandle
        if let existing = service.openedPTYRequests.first(where: { $0.labels["paneId"] == companionPane.id.uuidString }),
           let handle = service.ptyHandles[existing.sessionID] {
            companionPTY = handle
        } else {
            var matched: FakePTYHandle?
            while matched == nil {
                let candidate = try await nextAirTTYTestEvent(service.openedPTYHandles, "companion PTY open")
                if service.openedPTYRequests.contains(where: {
                    $0.sessionID == candidate.sessionID && $0.labels["paneId"] == companionPane.id.uuidString
                }) {
                    matched = candidate
                }
            }
            companionPTY = try XCTUnwrap(matched)
        }
        await service.emitRouteUpdate(route, forSession: companionPTY.sessionID)
        await service.emitStateUpdate(.connected, forSession: companionPTY.sessionID)
        try await waitForAirTTYTerminalState("companion connected") { companionPane.status == .connected }
        let companionCore = try XCTUnwrap(companionPane.core)

        // Switch user back to tab1 so tab2 + companionPane are in the background!
        workspace.selectTab(tab1.tabID)
        XCTAssertEqual(workspace.terminalSession?.tabID, tab1.tabID)

        // Start AI CLI turn on background `companionPane`, then emit approval prompt!
        companionPTY.emitOutput("\u{1b}[2J\u{1b}[Hdeploy@host:~$ claude")
        _ = try await waitForAirTTYTerminalOutput(companionPane, containing: "claude")
        companionCore.send(.key(TerminalKeyEvent(key: .functional(.enter), text: "\r")))
        try await waitForAirTTYTerminalState("claude idle") { companionPane.tabActivityState == .interactiveIdle }

        companionPTY.emitOutput("\u{1b}[2J\u{1b}[H❯ 部署生产灰度发布")
        _ = try await waitForAirTTYTerminalOutput(companionPane, containing: "部署生产灰度发布")
        companionCore.send(.key(TerminalKeyEvent(key: .functional(.enter), text: "\r")))
        try await waitForAirTTYTerminalState("claude running") { companionPane.tabActivityState == .runningCommand }

        companionPTY.emitOutput(
            "\u{1b}[?2026h\u{1b}[2J\u{1b}[H"
            + "Would you like to run the following command?\r\n"
            + "$ kubectl rollout restart deploy/web\r\n"
            + "› 1. Yes, proceed (y)\r\n"
            + "  2. No (esc)\r\n"
            + "Press enter to confirm or esc to cancel\u{1b}[?2026l"
        )
        try await waitForAirTTYTerminalState("companion waitingApproval", timeout: .seconds(2)) {
            companionPane.tabActivityState == .waitingApproval
        }

        // Verify first-class `.waitingApproval` state + `TerminalSplitContainer` & `TerminalApprovalRegistry` propagation
        XCTAssertTrue(tab2.splitContainer.anyWaitingApproval)
        XCTAssertEqual(tab2.splitContainer.firstWaitingApprovalPane?.id, companionPane.id)
        let regEntry = try XCTUnwrap(TerminalApprovalRegistry.shared.firstEntry(for: serverB.id))
        XCTAssertEqual(regEntry.paneID, companionPane.id)
        XCTAssertEqual(regEntry.rootTabID, tab2.tabID)

        // Verify background notification fired for `.waitingApproval`
        let approvalNotif = try XCTUnwrap(deliveredPayloads.first(where: { $0.kind == .waitingApproval }))
        XCTAssertEqual(approvalNotif.tabID, tab2.tabID)
        XCTAssertEqual(approvalNotif.paneID, companionPane.id)

        // Mount `AIApprovalActionBadge` to verify SwiftUI capsule rendering without crash
        let badgeHost = NSHostingView(rootView: AIApprovalActionBadge(serverID: serverB.id))
        badgeHost.frame = NSRect(x: 0, y: 0, width: 220, height: 32)
        badgeHost.layoutSubtreeIfNeeded()

        // Activate `"AI 待拍板 · 点击处理"` -> must switch Workspace from `tab1` to `tab2` AND focus `companionPane`!
        XCTAssertTrue(TerminalApprovalRegistry.shared.activate(for: serverB.id))
        XCTAssertEqual(workspace.terminalSession?.tabID, tab2.tabID)
        XCTAssertEqual(tab2.splitContainer.focusedSessionID, companionPane.id)

        // Test OSC 777 notification (`\e]777;notify;Title;Body\a`)
        companionPane.isPresented = false
        companionPTY.emitOutput("\u{1b}]777;notify;CI Pipeline;All 128 integration checks passed\u{07}")
        let osc777Notif = try await nextAirTTYTestEvent(notifStream, "OSC 777 delivered", timeout: .seconds(3), matching: { payload in
            payload.kind == .osc777 ? payload : nil
        })
        XCTAssertEqual(osc777Notif.title, "CI Pipeline")
        XCTAssertEqual(osc777Notif.body, "All 128 integration checks passed")

        workspace.forceCloseAndDisconnect()
        await model.shutdown()
    }

    // MARK: - 5. Command Palette (`⇧⌘P` / `⌘O`), Parameterized Snippets, Cross-Server Splits, Broadcast Input (`⌥⌘I`) & Persistent Sessions

    @MainActor
    func testCommandPaletteSnippetsCrossServerSplitsBroadcastInputAndPersistentSessionModes() async throws {
        _ = NSApplication.shared
        let isolatedDefaults = AirTTYPreferences()

        // 5A. Parameterized Snippets Vault (`{{variable}}` & `{{variable:default}}` + control-char sanitization)
        let store = TerminalSnippetStore(
            defaults: isolatedDefaults,
            storageKey: "test.snippets.v1",
            seedDefaultsIfEmpty: true
        )
        XCTAssertFalse(store.snippets.isEmpty)

        let serverOnlyID = UUID()
        let customSnippet = store.add(
            title: "滚动重启 K8s 服务",
            commandTemplate: "kubectl -n {{namespace:prod}} rollout restart deploy/{{service}}",
            category: "Kubernetes",
            tags: ["k8s", "rollout"],
            autoExecute: true,
            serverScopeIDs: [serverOnlyID]
        )
        XCTAssertEqual(
            customSnippet.variables,
            [
                TerminalSnippetVariable(name: "namespace", defaultValue: "prod"),
                TerminalSnippetVariable(name: "service", defaultValue: "")
            ]
        )
        // Control characters (`\r`, `\n`, `\u{1b}`) inside variable input are stripped to prevent command breakout
        let rendered = customSnippet.render(values: ["service": "api-gateway\r\nrm -rf /\u{1b}[31m"])
        XCTAssertEqual(rendered, "kubectl -n prod rollout restart deploy/api-gatewayrm -rf /[31m")
        XCTAssertFalse(rendered.contains("\n"))
        XCTAssertFalse(rendered.contains("\r"))
        XCTAssertFalse(rendered.contains("\u{1b}"))

        let quoted = customSnippet.render(values: ["namespace": "prod", "service": "my app's svc"], shellQuoteValues: true)
        XCTAssertEqual(quoted, "kubectl -n 'prod' rollout restart deploy/'my app'\\''s svc'")

        // Server scoping + reload persistence
        XCTAssertTrue(store.snippets(for: serverOnlyID).contains(where: { $0.id == customSnippet.id }))
        XCTAssertFalse(store.snippets(for: UUID()).contains(where: { $0.id == customSnippet.id }))
        let reloadedStore = TerminalSnippetStore(
            defaults: isolatedDefaults,
            storageKey: "test.snippets.v1",
            seedDefaultsIfEmpty: false
        )
        XCTAssertTrue(reloadedStore.snippets.contains(where: { $0.id == customSnippet.id }))

        // 5B. Main Menu Shortcuts (`⇧⌘P` & `⌘O` -> Command Palette, `⌘K` -> Bot Command Bar, `⌥⌘K` -> Clear Screen, `⇧⌘O` -> Console)
        // P5 将重定快捷键表（⌘K 归命令面板）
        let model = AppModel(isDemo: true)
        let delegate = ApplicationDelegate()
        delegate.configureForTesting(model: model)
        let mainMenu = try XCTUnwrap(NSApp.mainMenu)
        let appMenu = try XCTUnwrap(mainMenu.items.first?.submenu)
        let shellMenu = try XCTUnwrap(mainMenu.item(withTitle: "终端")?.submenu)

        let consoleItem = try XCTUnwrap(appMenu.item(withTitle: "打开管理控制台…"))
        XCTAssertEqual(consoleItem.keyEquivalent, "o")
        XCTAssertEqual(consoleItem.keyEquivalentModifierMask, [.command, .shift])

        // P5 将重定快捷键表（⌘K 归命令面板）
        let botCommandBarItem = try XCTUnwrap(shellMenu.item(withTitle: "召唤 / 聚焦 Bot 指令栏"))
        XCTAssertEqual(botCommandBarItem.keyEquivalent, "k")
        XCTAssertEqual(botCommandBarItem.keyEquivalentModifierMask, [.command])

        let paletteItem = try XCTUnwrap(shellMenu.item(withTitle: "命令面板与代码片段库…"))
        XCTAssertEqual(paletteItem.keyEquivalent, "p")
        XCTAssertEqual(paletteItem.keyEquivalentModifierMask, [.command, .shift])

        let quickOpenItem = try XCTUnwrap(shellMenu.item(withTitle: "快速跳转服务器 / 会话…"))
        XCTAssertEqual(quickOpenItem.keyEquivalent, "o")
        XCTAssertEqual(quickOpenItem.keyEquivalentModifierMask, [.command])

        // P5 将重定快捷键表（⌘K 归命令面板）
        let clearItem = try XCTUnwrap(shellMenu.item(withTitle: "清屏"))
        XCTAssertEqual(clearItem.keyEquivalent, "k")
        XCTAssertEqual(clearItem.keyEquivalentModifierMask, [.command, .option])

        let broadcastItem = try XCTUnwrap(shellMenu.item(withTitle: "广播输入到所有分屏"))
        XCTAssertEqual(broadcastItem.keyEquivalent, "i")
        XCTAssertEqual(broadcastItem.keyEquivalentModifierMask, [.command, .option])

        // 5C. Command Palette fuzzy filtering + variable prompt execution + Cross-Server Split + Broadcast Input (`⌥⌘I`)
        let server1 = ServerDefinition(id: serverOnlyID, name: "prod-api-01", host: "10.10.1.10", username: "deploy")
        let server2 = ServerDefinition(name: "prod-db-02", host: "10.10.1.20", username: "postgres")
        let primarySession = SSHTerminalSession(server: server1, isDemo: true, appearanceStore: makeTestAppearanceStore())
        let secondTab = SSHTerminalSession(server: server2, isDemo: true, appearanceStore: makeTestAppearanceStore())
        defer {
            primarySession.stop()
            secondTab.stop()
        }
        primarySession.showPreview()
        secondTab.showPreview()
        secondTab.publishVerifiedDirectory("/var/lib/postgresql/data")
        secondTab.activeCommand = "优化慢查询索引"

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 420),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = primarySession.terminal
        window.orderFront(nil)
        defer { window.orderOut(nil) }

        var selectedTabID: TerminalTabID?
        let palette = TerminalCommandPaletteController(snippetStore: store)
        palette.present(
            activeSession: primarySession,
            tabs: [primarySession, secondTab],
            availableServers: [server1, server2],
            selectTab: { selectedTabID = $0 },
            openServerTab: { _ in },
            toggleSFTP: {},
            showPanel: false
        )
        XCTAssertTrue(palette.isPresented)

        // Search tab by AI conversation topic & CWD
        palette.query = "慢查询 postgresql"
        XCTAssertFalse(palette.filteredItems.isEmpty)
        palette.activateSelected()
        XCTAssertEqual(selectedTabID, secondTab.tabID)

        // Re-open palette and run parameterized K8s snippet -> transitions to `.variablePrompt`, previews live, and executes!
        palette.present(
            activeSession: primarySession,
            tabs: [primarySession, secondTab],
            availableServers: [server1, server2],
            selectTab: { selectedTabID = $0 },
            openServerTab: { _ in },
            toggleSFTP: {},
            showPanel: false
        )
        palette.query = "滚动重启 K8s"
        let matchedSnippetItem = try XCTUnwrap(palette.selectedItem)
        XCTAssertEqual(matchedSnippetItem.snippet?.id, customSnippet.id)
        palette.activateSelected()
        XCTAssertEqual(palette.mode, .variablePrompt(customSnippet))
        XCTAssertEqual(palette.variableValues["namespace"], "prod")
        palette.variableValues["service"] = "checkout-worker"
        XCTAssertEqual(palette.renderedPreviewForPrompt, "kubectl -n prod rollout restart deploy/checkout-worker")
        palette.confirmVariablePrompt(executeOverride: true)
        XCTAssertEqual(primarySession.activeCommand, "kubectl -n prod rollout")
        XCTAssertEqual(secondTab.activeCommand, "优化慢查询索引")

        // Cross-Server Split + Broadcast Input (`⌥⌘I`) across `server1` & `server2`
        let crossCompanion = try XCTUnwrap(
            primarySession.splitContainer.split(axis: .horizontal, from: primarySession.id, server: server2)
        )
        crossCompanion.showPreview()
        XCTAssertEqual(primarySession.splitContainer.paneCount, 2)
        XCTAssertTrue(primarySession.splitContainer.hasCrossServerPanes)
        XCTAssertEqual(primarySession.splitContainer.allServerIDs, Set([server1.id, server2.id]))

        primarySession.splitContainer.toggleBroadcastInput()
        XCTAssertTrue(primarySession.splitContainer.isBroadcastInputEnabled)
        try await waitForAirTTYTerminalState("broadcast demo panes ready") {
            primarySession.writeTarget != nil && crossCompanion.writeTarget != nil
        }
        primarySession.sendShellCommand("echo broadcast-check", execute: true)
        _ = try await waitForAirTTYTerminalOutput(primarySession, containing: "echo broadcast-check")
        _ = try await waitForAirTTYTerminalOutput(crossCompanion, containing: "echo broadcast-check")

        // Closing companion pane back down to 1 pane automatically disables Broadcast Input for safety!
        primarySession.splitContainer.requestClosePane(crossCompanion.id)
        XCTAssertEqual(primarySession.splitContainer.paneCount, 1)
        XCTAssertFalse(primarySession.splitContainer.isBroadcastInputEnabled)

        // 5D. Persistent Remote Session (`tmux` / `zellij` / `auto`) per-server persistence & attach commands
        TerminalShellIntegration.savePreferredPersistentSessionMode(.tmux, for: server1.id, defaults: isolatedDefaults)
        XCTAssertEqual(
            TerminalShellIntegration.preferredPersistentSessionMode(for: server1.id, defaults: isolatedDefaults),
            .tmux
        )
        XCTAssertEqual(
            TerminalShellIntegration.preferredPersistentSessionMode(for: server2.id, defaults: isolatedDefaults),
            .off
        )
        let tmuxAttach = try XCTUnwrap(
            TerminalShellIntegration.buildPersistentAttachCommand(mode: .tmux, sessionName: "sshmon prod/01")
        )
        XCTAssertTrue(tmuxAttach.contains("tmux new-session -A -s"))
        let autoAttach = try XCTUnwrap(
            TerminalShellIntegration.buildPersistentAttachCommand(mode: .auto, sessionName: "sshmon-main")
        )
        XCTAssertTrue(autoAttach.contains("tmux"))
        XCTAssertTrue(autoAttach.contains("zellij"))

        await model.shutdown()
    }
}
