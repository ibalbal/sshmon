import AppKit
import XCTest
import SSHMonTestSupport
@testable import SSHMonApp
@testable import SSHMonCore

/// TAB-identity rework 1: tab-level features follow the tab and pane-level features
/// follow the pane, including when a tab's panes live on different hosts.
extension MacColdRestoreAndLifecycleTests {
    private var reworkMac: UUID { WorkbenchNodeItem.localMacNodeID }

    private func reworkLivePTYs(_ ids: [String], into service: FakeConnectionService) async {
        let opener = AirTTYPTYSessionInfo.Opener(kind: .thisDevice, deviceName: "Mac", shareID: nil,
                                                 shareLabel: nil, shareExpiresAt: nil)
        for id in ids {
            await service.fakePTYSessions.insert(AirTTYPTYSessionInfo(
                ptySessionID: id, shellGeneration: 1, name: "shell", nameIsDefault: true,
                opener: opener, route: testRoute, serverID: "local", labels: nil, attachments: [],
                cols: 80, rows: 24, baseOffset: 0, currentOffset: 0, exited: false, exitCode: nil,
                createdAt: Date(), lastActivityAt: Date(), detachedAt: Date()))
        }
    }

    private func reworkLocalPane(_ model: AppModel) -> LocalPTYSession {
        let pane = LocalPTYSession(request: .init(nodeID: reworkMac, directory: "/tmp", preset: .loginShell, customCommand: ""),
            isDemo: false, isDark: true, defaults: model.defaults, appearanceStore: model.terminalAppearanceStore,
            connectionService: nil, localPTYLauncher: nil, checkpoints: model.terminalCheckpointStore,
            checkpointing: nil, isDirectDaemon: true)
        pane.controller.startCustomTransport(ControlledTerminalPTYTransport(), hostingResolver: DemoTerminalHostingResolver(),
                                             size: TerminalSize(cols: 80, rows: 24))
        return pane
    }

    /// A remote tab whose first leaf lives on `first.server` and whose second on `second.server`.
    private func crossHostRecord(tab: TerminalTabID, first: (TerminalPaneID, UUID, String),
                                 second: (TerminalPaneID, UUID, String)) -> MacWorkspaceLayoutManifest.TabRecord {
        var tree = TerminalSplitTree(leaf: first.0)
        tree.split(first.0, axis: .horizontal, inserting: second.0)
        return .init(tabID: tab, serverID: first.1, isLocal: false, splitTree: tree, leaves: [
            .init(sessionID: first.0, serverID: first.1, isLocal: false, ptySessionID: first.2),
            .init(sessionID: second.0, serverID: second.1, isLocal: false, ptySessionID: second.2)
        ])
    }

    /// The quota relay is tab-level: a pane reports exhaustion and its tab's bot relays.
    func testLocalPaneQuotaExhaustionRelaysTheTabsBot() async throws {
        _ = NSApplication.shared
        let h = try makeIsolatedTestHarness(servers: [])
        scheduleDirectoryCleanup(h.stateDir)
        let model = h.model
        let pane = reworkLocalPane(model)
        let tabID = TerminalTabID()
        model.registerLocalPTYSession(pane, as: tabID)
        let bot = model.workbenchBotStore.createBot(name: "Quota", primaryNodeID: reworkMac,
                                                    engine: "claude", initialSessionID: tabID)
        _ = model.workbenchQuotaCoordinator
        pane.onOutputChunk?("You've hit your limit · resets in 2h 14m")
        try await waitForAirTTYTerminalState("the tab's bot paused for quota") {
            model.workbenchBotStore.bot(id: bot.id)?.status == .pausedQuota
        }
        XCTAssertEqual(model.workbenchBotStore.bot(id: bot.id)?.resumeTask?.status, .queued)
        XCTAssertEqual(model.workbenchBotStore.bot(id: bot.id)?.messages.last?.sessionID, tabID)
        await model.shutdown()
    }

    /// Timeline events name the pane that produced them, so the drawer's key follows
    /// the focused pane of a split tab.
    func testTimelineKeyFollowsTheFocusedPane() async throws {
        _ = NSApplication.shared
        let h = try makeIsolatedTestHarness(servers: [])
        scheduleDirectoryCleanup(h.stateDir)
        let model = h.model
        let first = reworkLocalPane(model), sibling = reworkLocalPane(model)
        let tabID = TerminalTabID()
        model.registerLocalPTYSession(first, as: tabID)
        let tab = try XCTUnwrap(model.workbenchApp.localTabs[tabID])
        var tree = TerminalSplitTree(leaf: first.id)
        tree.split(first.id, axis: .horizontal, inserting: sibling.id)
        tab.restoreSplitLayout(tree: tree, companions: [sibling])
        tab.focus(first.id, makeFirstResponder: false)
        let wb = model.workbenchRouter.ensureWindow(selecting: reworkMac, focus: false)
        model.selectWorkbenchSession(nodeID: reworkMac, sessionID: tabID, in: wb)
        func key() -> String {
            WorkbenchCompanionDrawerView.timelineSessionID(for: model.resolveWorkbenchStage(in: wb.state), isDemo: false)
        }
        XCTAssertEqual(key(), first.id.uuidString)
        tab.focus(sibling.id, makeFirstResponder: false)
        XCTAssertEqual(key(), sibling.id.uuidString, "Switching panes switches the timeline")
        await model.shutdown()
    }

    /// A split tab whose first pane is gone while its host still exists is restored on
    /// the surviving pane's host, and every window shows it again.
    func testCrossHostTabWithLostFirstPaneRestoresOnSurvivingHost() async throws {
        _ = NSApplication.shared
        let a = ServerDefinition(name: "host-a", host: "10.41.0.1", username: "ops", usesSSHConfig: false)
        let b = ServerDefinition(name: "host-b", host: "10.41.0.2", username: "ops", usesSSHConfig: false)
        let tabID = TerminalTabID(), lost = TerminalPaneID(), live = TerminalPaneID()
        let writer = try makeIsolatedTestHarness(servers: [a, b])
        scheduleDirectoryCleanup(writer.stateDir)
        await writer.model.coldRestoreTask?.value
        let account = try XCTUnwrap(writer.model.trustedIdentityProvider.activeAccountID)
        await writer.model.shutdown()
        try writer.model.workspaceLayoutStore.save(.init(
            workbenchTabs: [crossHostRecord(tab: tabID, first: (lost, a.id, "gone-a"), second: (live, b.id, "live-b"))],
            windows: [.workbench(windowID: UUID(), frameString: nil, selectedNodeID: a.id, selectedTabID: tabID)]
        ), forAccountID: account)

        let service = FakeConnectionService(defaultRoute: testRoute)
        await reworkLivePTYs(["live-b"], into: service)
        let reader = try makeIsolatedTestHarness(servers: [a, b], service: service, sharedStateDir: writer.stateDir)
        await reader.model.coldRestoreTask?.value
        let model = reader.model
        let tab = try XCTUnwrap(model.session(byTabID: tabID))
        XCTAssertEqual(tab.server.id, b.id)
        XCTAssertEqual(tab.splitContainer.leafIDs, [live])
        let window = try XCTUnwrap(model.workbenchWindows.first)
        XCTAssertEqual(window.state.selectedNodeID, b.id, "The window follows the host that now holds the tab")
        XCTAssertEqual(model.resolveWorkbenchStage(in: window.state), .remoteTerminal(tabID: tabID, paneID: live))
        await model.shutdown()
    }

    /// Removing the first pane's host configuration keeps the tab: the surviving pane
    /// on the other host restores it under its own UUID.
    func testCrossHostTabSurvivesItsFirstHostBeingRemoved() async throws {
        _ = NSApplication.shared
        let a = ServerDefinition(name: "host-a", host: "10.41.0.3", username: "ops", usesSSHConfig: false)
        let b = ServerDefinition(name: "host-b", host: "10.41.0.4", username: "ops", usesSSHConfig: false)
        let tabID = TerminalTabID(), gone = TerminalPaneID(), live = TerminalPaneID()
        let writer = try makeIsolatedTestHarness(servers: [a, b])
        scheduleDirectoryCleanup(writer.stateDir)
        await writer.model.coldRestoreTask?.value
        let account = try XCTUnwrap(writer.model.trustedIdentityProvider.activeAccountID)
        await writer.model.shutdown()
        try writer.model.workspaceLayoutStore.save(.init(
            workbenchTabs: [crossHostRecord(tab: tabID, first: (gone, a.id, "pty-a"), second: (live, b.id, "live-b2"))],
            windows: [.workbench(windowID: UUID(), frameString: nil, selectedNodeID: a.id, selectedTabID: tabID)]
        ), forAccountID: account)

        let service = FakeConnectionService(defaultRoute: testRoute)
        await reworkLivePTYs(["pty-a", "live-b2"], into: service)
        let reader = try makeIsolatedTestHarness(servers: [b], service: service, sharedStateDir: writer.stateDir)
        await reader.model.coldRestoreTask?.value
        let model = reader.model
        let tab = try XCTUnwrap(model.session(byTabID: tabID), "The tab survives on its other host")
        XCTAssertEqual(tab.server.id, b.id)
        XCTAssertEqual(tab.splitContainer.leafIDs, [live])
        let window = try XCTUnwrap(model.workbenchWindows.first)
        XCTAssertEqual(model.resolveWorkbenchStage(in: window.state), .remoteTerminal(tabID: tabID, paneID: live))
        await model.shutdown()
    }

    /// A notification from a pane on host B opens the tab that host A holds, instead
    /// of opening another terminal on B.
    func testNotificationFromSecondHostPaneFocusesTheTabHeldByFirstHost() async throws {
        _ = NSApplication.shared
        let a = ServerDefinition(name: "notify-a", host: "notify-a.test", username: "ops", usesSSHConfig: false)
        let b = ServerDefinition(name: "notify-b", host: "notify-b.test", username: "ops", usesSSHConfig: false)
        let h = try makeIsolatedTestHarness(servers: [a, b])
        scheduleDirectoryCleanup(h.stateDir)
        let model = h.model
        let root = try XCTUnwrap(model.makeTerminalSession(for: a.id))
        root.shellIntegrationAutoInject = false
        _ = try await openAirTTYTestTerminal(root, using: h.service, route: testRoute)
        let paneB = try XCTUnwrap(root.splitRight(server: b))
        _ = try await nextAirTTYTestEvent(h.service.openedPTYHandles, "pane on B")
        try await waitForAirTTYTerminalState("pane on B live") { paneB.currentAttachmentIdentity != nil }
        root.splitContainer.focus(root.id, makeFirstResponder: false)
        let wb = model.workbenchRouter.ensureWindow(selecting: reworkMac, focus: false)
        XCTAssertEqual(model.resolveWorkbenchStage(in: wb.state), .empty)

        let (deliveries, delivered) = AsyncStream<TerminalNotificationPayload>.makeStream()
        defer { delivered.finish() }
        model.services.options.terminalNotificationSinkForTesting = { delivered.yield($0) }
        paneB.emitTerminalNotification(kind: .osc777, title: "done", body: "build finished")
        let payload = try await nextAirTTYTestEvent(deliveries, "notification delivered")
        XCTAssertEqual(payload.hostID, b.id)
        XCTAssertEqual(payload.tabID, root.tabID)
        XCTAssertEqual(payload.paneID, paneB.id)
        let tabCount = model.terminalSessions.count

        model.focusTerminalTarget(hostID: payload.hostID, tabID: payload.tabID, paneID: payload.paneID)
        XCTAssertEqual(model.terminalSessions.count, tabCount, "No new terminal is opened")
        XCTAssertEqual(model.resolveWorkbenchStage(in: wb.state), .remoteTerminal(tabID: root.tabID, paneID: paneB.id))
        await model.shutdown()
    }

    /// An approval from a split pane on another host belongs to the Bot bound to the tab.
    func testRemoteSplitPaneApprovalBelongsToTheTabsBot() async throws {
        _ = NSApplication.shared
        let a = ServerDefinition(name: "ask-a", host: "ask-a.test", username: "ops", usesSSHConfig: false)
        let b = ServerDefinition(name: "ask-b", host: "ask-b.test", username: "ops", usesSSHConfig: false)
        let h = try makeIsolatedTestHarness(servers: [a, b])
        scheduleDirectoryCleanup(h.stateDir)
        let model = h.model
        let root = try XCTUnwrap(model.makeTerminalSession(for: a.id))
        let paneB = try XCTUnwrap(root.splitRight(server: b))
        let bot = model.workbenchBotStore.createBot(name: "Remote", primaryNodeID: a.id, initialSessionID: root.tabID)
        XCTAssertEqual(model.requesters(boundTo: bot), [.pane(root.id), .pane(paneB.id), .bot(bot.id)])
        XCTAssertEqual(model.bot(requesting: .pane(paneB.id))?.id, bot.id)
        XCTAssertNil(model.bot(requesting: .pane(TerminalPaneID())), "A pane in no tab has no Bot")
        await model.shutdown()
    }

    /// Opening a Bot's own approval from the inbox shows that Bot's conversation, where
    /// the approval bar for the request is.
    func testBotsOwnApprovalOpensItsConversation() async throws {
        _ = NSApplication.shared
        let h = try makeIsolatedTestHarness(servers: [])
        scheduleDirectoryCleanup(h.stateDir)
        let model = h.model
        let bot = model.workbenchBotStore.createBot(name: "Asks", primaryNodeID: reworkMac)
        let wb = model.workbenchRouter.ensureWindow(selecting: reworkMac, focus: false)
        XCTAssertNil(wb.state.selectedBotID)
        let now = Date()
        let approval = WorkbenchPendingApproval(id: "bot-own", requester: .bot(bot.id), nodeID: reworkMac,
            nodeTitle: "This Mac", agentKind: .claude, toolName: "Bash", commandPreview: "make release",
            targetPath: nil, riskTier: .tierB, createdAt: now, expiresAt: now.addingTimeInterval(300))
        XCTAssertTrue(model.enqueueWorkbenchApproval(approval))
        model.focusWorkbenchApproval(approval, in: wb)
        XCTAssertEqual(wb.state.selectedBotID, bot.id)
        XCTAssertEqual(wb.state.botStageMode, .conversation)
        XCTAssertEqual(WorkbenchRootView.matchingApproval(in: model.allWorkbenchPendingApprovals, remoteTerminal: nil,
            localPaneIDs: [], botRequesters: model.requesters(boundTo: bot))?.id, approval.id)
        await model.shutdown()
    }

    /// The typed identities encode as the bare UUIDs did: a manifest saved after the
    /// migration has the same bytes as one saved before it, so no data migration exists.
    func testLayoutManifestBytesAreUnchangedByTypedIdentity() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("airtty-layout-\(UUID().uuidString)")
        scheduleDirectoryCleanup(dir)
        let store = MacWorkspaceLayoutStore(directory: dir)
        func uuid(_ tail: String) -> UUID { UUID(uuidString: "00000000-0000-4000-8000-\(tail)")! }
        let tabID = TerminalTabID(uuid("000000000001")), first = TerminalPaneID(uuid("000000000002"))
        let second = TerminalPaneID(uuid("000000000003")), server = uuid("000000000004")
        var tree = TerminalSplitTree(leaf: first)
        tree.split(first, axis: .vertical, inserting: second)
        guard case let .split(splitID, _, _, _, _) = tree.root else { return XCTFail("Expected a split") }
        let fixed = TerminalSplitTree.Node.split(id: splitID, axis: .vertical, first: .leaf(first), second: .leaf(second), ratio: 0.5)
        XCTAssertEqual(tree.root, fixed)
        let record = MacWorkspaceLayoutManifest.TabRecord(tabID: tabID, serverID: server, isLocal: false, splitTree: tree, leaves: [
            .init(sessionID: first, serverID: server, isLocal: false, ptySessionID: "pty-1", instanceNumber: 2, splitPaneSlot: 0),
            .init(sessionID: second, serverID: server, isLocal: false, ptySessionID: "pty-2", instanceNumber: 2, splitPaneSlot: 1)
        ])
        let manifest = MacWorkspaceLayoutManifest(savedAt: Date(timeIntervalSince1970: 1_800_000_000), workbenchTabs: [record], windows: [
            .workbench(windowID: uuid("000000000005"), frameString: "{{1, 2}, {3, 4}}", selectedNodeID: server, selectedTabID: tabID),
            .workspace(windowID: uuid("000000000006"), selectedNodeID: server, selectedTabID: tabID, tabs: [record])
        ])
        // Sorted keys make the bytes comparable; the store writes the same values unsorted.
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = .sortedKeys
        let bytes = try XCTUnwrap(String(data: encoder.encode(manifest), encoding: .utf8))
            .replacingOccurrences(of: splitID.uuidString, with: "SPLIT")
        XCTAssertEqual(bytes, Self.preMigrationLayoutJSON)
        try store.save(manifest, forAccountID: "bytes")
        XCTAssertEqual(store.load(forAccountID: "bytes"), manifest)
    }

    /// The same manifest encoded by the pre-migration code (plain `UUID` identities).
    private static let preMigrationLayoutJSON = #"{"savedAt":"2027-01-15T08:00:00Z","schemaVersion":2,"windows":[{"frameString":"{{1, 2}, {3, 4}}","kind":"workbench","selectedNodeID":"00000000-0000-4000-8000-000000000004","selectedTabID":"00000000-0000-4000-8000-000000000001","windowID":"00000000-0000-4000-8000-000000000005"},{"kind":"workspace","selectedNodeID":"00000000-0000-4000-8000-000000000004","selectedTabID":"00000000-0000-4000-8000-000000000001","tabs":[{"isLocal":false,"leaves":[{"instanceNumber":2,"isLocal":false,"ptySessionID":"pty-1","serverID":"00000000-0000-4000-8000-000000000004","sessionID":"00000000-0000-4000-8000-000000000002","splitPaneSlot":0},{"instanceNumber":2,"isLocal":false,"ptySessionID":"pty-2","serverID":"00000000-0000-4000-8000-000000000004","sessionID":"00000000-0000-4000-8000-000000000003","splitPaneSlot":1}],"serverID":"00000000-0000-4000-8000-000000000004","splitTree":{"focused":"00000000-0000-4000-8000-000000000003","root":{"split":{"axis":"vertical","first":{"leaf":{"_0":"00000000-0000-4000-8000-000000000002"}},"id":"SPLIT","ratio":0.5,"second":{"leaf":{"_0":"00000000-0000-4000-8000-000000000003"}}}}},"tabID":"00000000-0000-4000-8000-000000000001"}],"windowID":"00000000-0000-4000-8000-000000000006"}],"workbenchTabs":[{"isLocal":false,"leaves":[{"instanceNumber":2,"isLocal":false,"ptySessionID":"pty-1","serverID":"00000000-0000-4000-8000-000000000004","sessionID":"00000000-0000-4000-8000-000000000002","splitPaneSlot":0},{"instanceNumber":2,"isLocal":false,"ptySessionID":"pty-2","serverID":"00000000-0000-4000-8000-000000000004","sessionID":"00000000-0000-4000-8000-000000000003","splitPaneSlot":1}],"serverID":"00000000-0000-4000-8000-000000000004","splitTree":{"focused":"00000000-0000-4000-8000-000000000003","root":{"split":{"axis":"vertical","first":{"leaf":{"_0":"00000000-0000-4000-8000-000000000002"}},"id":"SPLIT","ratio":0.5,"second":{"leaf":{"_0":"00000000-0000-4000-8000-000000000003"}}}}},"tabID":"00000000-0000-4000-8000-000000000001"}]}"#
}
