import AppKit
import XCTest
import SSHMonTestSupport
@testable import SSHMonApp
@testable import SSHMonCore

/// SESSION-list rework 1 completion: bots bind tabs, approvals and command
/// completions name panes, and the owner maps one to the other.
extension MacColdRestoreAndLifecycleTests {
    private var mac: UUID { WorkbenchNodeItem.localMacNodeID }

    func testBotBoundLocalTabSurvivesColdRestore() async throws {
        let writer = try makeIsolatedTestHarness(servers: [])
        scheduleDirectoryCleanup(writer.stateDir)
        await writer.model.coldRestoreTask?.value
        let tabID = TerminalTabID()
        let paneID = TerminalPaneID()
        let leaf = MacColdRestorePlan.LeafPlan(sessionID: paneID, serverID: mac, isLocal: true, instanceNumber: 1,
            splitPaneSlot: 0, localDirectory: "/tmp", checkpointRead: nil,
            openIntent: .restore(.init(ptySessionID: "local-bot", resumeOffset: 0, attachIntent: .observe, controlLease: nil)),
            restorationMode: .deferredAttach, ptySessionID: "local-bot")
        writer.model.restoreLocalTab(.init(tabID: tabID, serverID: mac, isLocal: true, isForeground: true,
                                           splitTree: TerminalSplitTree(leaf: paneID), leaves: [leaf]))
        let bound = writer.model.workbenchBotStore.createBot(name: "Local", primaryNodeID: mac, initialSessionID: tabID)
        try writer.model.saveSessionLayout()

        let service = FakeConnectionService(defaultRoute: testRoute)
        let opener = AirTTYPTYSessionInfo.Opener(kind: .thisDevice, deviceName: "Mac", shareID: nil, shareLabel: nil, shareExpiresAt: nil)
        await service.fakePTYSessions.insert(AirTTYPTYSessionInfo(
            ptySessionID: "local-bot", shellGeneration: 1, name: "shell", nameIsDefault: true,
            opener: opener, route: testRoute, serverID: "local", labels: nil, attachments: [],
            cols: 80, rows: 24, baseOffset: 0, currentOffset: 0, exited: false, exitCode: nil,
            createdAt: Date(), lastActivityAt: Date(), detachedAt: Date()))
        let reader = try makeIsolatedTestHarness(servers: [], service: service, sharedStateDir: writer.stateDir)
        await reader.model.coldRestoreTask?.value

        let restored = try XCTUnwrap(reader.model.workbenchApp.localTabs[tabID], "The tab keeps its persisted identity")
        XCTAssertEqual(restored.leafIDs, [paneID])
        // The bot's persisted binding is the tab UUID; it opens that terminal, not the conversation.
        let bot = reader.model.workbenchBotStore.createBot(name: "Local", primaryNodeID: mac,
                                                           initialSessionID: try XCTUnwrap(bound.sessionIDs.first))
        let state = WorkbenchState(app: reader.model.workbenchApp)
        state.selectedBotID = bot.id
        state.botStageMode = .terminal(tabID)
        XCTAssertEqual(reader.model.resolveWorkbenchStage(in: state),
                       .botTerminal(botID: bot.id, terminal: .local(tabID: tabID, paneID: paneID)))
        await reader.model.shutdown()
        await writer.model.shutdown()
    }

    func testLocalCommandCompletionReachesTheTabsBot() async throws {
        _ = NSApplication.shared
        let h = try makeIsolatedTestHarness(servers: [])
        scheduleDirectoryCleanup(h.stateDir)
        let model = h.model
        let pane = LocalPTYSession(request: .init(nodeID: mac, directory: "~", preset: .loginShell, customCommand: ""),
            isDemo: false, isDark: true, defaults: model.defaults, appearanceStore: model.terminalAppearanceStore,
            connectionService: nil, localPTYLauncher: nil, checkpoints: model.terminalCheckpointStore,
            checkpointing: nil, isDirectDaemon: true)
        let transport = ControlledTerminalPTYTransport()
        pane.controller.startCustomTransport(transport, hostingResolver: DemoTerminalHostingResolver(),
                                             size: TerminalSize(cols: 80, rows: 24))
        let tabID = TerminalTabID()
        model.registerLocalPTYSession(pane, as: tabID)
        try await waitForAirTTYTerminalState("local PTY attached") { pane.isRunning && pane.isConnected }
        let bot = model.workbenchBotStore.createBot(name: "Local", primaryNodeID: mac, initialSessionID: tabID)

        transport.emitOutput("\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}make test\r\n"
            + "\u{1b}]133;C\u{07}all green\r\n\u{1b}]133;D;0\u{07}")

        try await waitForAirTTYTerminalState("completion synced to the bot") {
            model.workbenchBotStore.bot(id: bot.id)?.messages.contains { $0.sessionID == tabID && $0.command == "make test" } == true
        }
        await model.shutdown()
    }

    func testLocalInlineApprovalMatchesThePaneThatAsked() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let controller = model.makeWorkbenchWindow()
        model.launchWorkbenchSession(.init(nodeID: mac, directory: "/tmp", preset: .loginShell, customCommand: ""),
                                     in: controller)
        let tabID = try XCTUnwrap(controller.state.selectedSessionID)
        let tab = try XCTUnwrap(model.workbenchApp.localTabs[tabID])
        let asking = try XCTUnwrap(tab.split(axis: .horizontal, from: tab.leafIDs.first))
        let now = Date()
        let approval = WorkbenchPendingApproval(id: "local-ask", requester: .pane(asking.id), nodeID: mac, nodeTitle: "This Mac",
            agentKind: .claude, toolName: "Bash", commandPreview: "git push", targetPath: nil, riskTier: .tierB,
            createdAt: now, expiresAt: now.addingTimeInterval(300))
        XCTAssertTrue(model.enqueueWorkbenchApproval(approval))

        let item = model.workbenchNodes.first { $0.id == mac }?.sessions.first { $0.id == tabID }
        XCTAssertEqual(item?.pendingApproval?.id, approval.id, "The tab's item shows its pane's approval")
        XCTAssertEqual(WorkbenchRootView.matchingApproval(in: model.allWorkbenchPendingApprovals, remoteTerminal: nil,
                                                          localPaneIDs: tab.leafIDs)?.id, approval.id)
        let bot = model.workbenchBotStore.createBot(name: "Local", primaryNodeID: mac, initialSessionID: tabID)
        XCTAssertTrue(model.requesters(boundTo: bot).contains(.pane(asking.id)))
        XCTAssertEqual(model.tabID(containingPane: asking.id), tabID)
        XCTAssertEqual(model.bot(requesting: approval.requester)?.id, bot.id)
        await model.shutdown()
    }
}
