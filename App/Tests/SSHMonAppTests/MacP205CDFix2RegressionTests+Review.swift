import AppKit
import XCTest
@testable import SSHMonApp

private actor RefreshOrder {
    private var count = 0

    func next() -> Int {
        count += 1
        return count
    }
}

extension MacP205CDFix2RegressionTests {
    func testRoutingAndPanelOwnership() async throws {
        _ = NSApplication.shared
        let harness = try makeHarness(servers: [], loggedIn: false)
        defer { cleanupHarness(harness) }
        let model = harness.model
        let a = model.makeWorkbenchWindow()
        let b = model.makeWorkbenchWindow()
        a.present(focus: false)
        b.present(focus: true)
        XCTAssertTrue(model.workbenchRouter.ensureWindow(preferred: a, focus: false) === a)
        b.window.makeKeyAndOrderFront(nil)
        XCTAssertTrue(model.workbenchRouter.ensureWindow(focus: false) === b)
        let auxiliary = makeVisibleTestWindow()
        defer { auxiliary.orderOut(nil) }
        auxiliary.makeKeyAndOrderFront(nil)
        XCTAssertTrue(model.workbenchRouter.ensureWindow(focus: false) === b)

        let left = model.autopilotPanel(for: a.state)
        let right = model.autopilotPanel(for: b.state)
        left.goalDraft = "inspect A"
        left.mode = .race
        left.targetSelection = .node(id: UUID(), name: "A", tier: .tier1SSH)
        XCTAssertEqual(right.targetSelection, .auto)
        left.isEditingPlan = true
        XCTAssertTrue(right.goalDraft.isEmpty)
        XCTAssertEqual(right.mode, .plan)
        XCTAssertFalse(right.isEditingPlan)

        var backend = EcosystemBackend.demo()
        backend.isDemo = false
        let data = EcosystemWorkbenchStore(backend: backend)
        let first = data.makePanel()
        let second = data.makePanel()
        await first.refreshTranscript(sessionId: "A")
        await second.refreshTranscript(sessionId: "B")
        XCTAssertEqual(first.activeSessionId, "A")
        XCTAssertEqual(second.activeSessionId, "B")
        first.openSandboxPlanner(defaultWorkspacePath: "/tmp/a", isRemoteNode: true)
        second.openSandboxPlanner(defaultWorkspacePath: "/tmp/b", isRemoteNode: false)
        first.openTeamGovernance(.audit)
        second.openTeamGovernance(.collab)
        XCTAssertEqual(first.workspacePathInput, "/tmp/a")
        XCTAssertTrue(first.isRemoteLinuxPath)
        XCTAssertEqual(first.activeGovernanceSection, .audit)

        let dirty = WorktreeEntry(branch: "dirty", path: "/tmp/a", state: .dirty, isDirty: true)
        model.workbenchWorktreeStore.entries = [dirty]
        let confirmA = model.worktreePanel(for: a.state)
        let confirmB = model.worktreePanel(for: b.state)
        await confirmA.requestClose(dirty)
        await confirmB.requestClose(dirty)
        confirmA.forceConfirmDelete = true
        a.detachAndClose()
        XCTAssertNil(confirmA.pendingDeleteEntry)
        XCTAssertFalse(confirmA.forceConfirmDelete)
        XCTAssertEqual(confirmB.pendingDeleteEntry?.id, dirty.id)
        XCTAssertFalse(confirmB.forceConfirmDelete)
        await model.shutdown()
    }

    func testOverlappingOrchestrationRefreshesKeepBothResults() async {
        let started = M3TestGate()
        let resume = M3TestGate()
        let order = RefreshOrder()
        var backend = OrchestrationBackend.demo()
        backend.isMASBuild = false
        backend.listRuns = {
            if await order.next() == 1 {
                await started.release()
                await resume.wait()
                return []
            }
            return OrchestrationDemoFixtures.makeRuns(nowMs: 123456789)
        }
        let data = OrchestrationWorkbenchStore(backend: backend, defaults: nil)
        let a = data.makePanel()
        let b = data.makePanel()
        let request = Task { await a.refreshAll() }
        await started.wait()
        await b.refreshAll()
        XCTAssertTrue(a.isLoading)
        XCTAssertFalse(b.isLoading)
        await resume.release()
        await request.value
        XCTAssertTrue(a.hasLoaded)
        XCTAssertTrue(a.runs.isEmpty)
        XCTAssertFalse(b.runs.isEmpty)
    }

    func testNotificationAndApprovalFocusOwnerWhileOtherWindowStaysOnItsSession() async throws {
        _ = NSApplication.shared
        let (host, other) = makeColdRestoreServers(tag: "focus")
        let harness = try makeHarness(servers: [host, other])
        defer { cleanupHarness(harness) }
        let model = harness.model
        let tab = try XCTUnwrap(model.createAdditionalTerminalSession(for: host.id))
        let peer = try XCTUnwrap(model.createAdditionalTerminalSession(for: other.id))
        let a = model.createAdditionalWorkbenchWindow(selecting: host.id, focus: false)
        let b = model.createAdditionalWorkbenchWindow(selecting: other.id, focus: true)
        model.selectWorkbenchSession(nodeID: host.id, sessionID: tab.tabID, in: a)
        model.selectWorkbenchSession(nodeID: other.id, sessionID: peer.tabID, in: b)
        model.installGlobalTerminalFocusHandlersIfNeeded()
        b.bringToFront()
        model.services.options.onSelectTerminalNotification?(host.id, tab.tabID, tab.id)
        XCTAssertTrue(NSApp.orderedWindows.first { $0 === a.window || $0 === b.window } === a.window)
        XCTAssertEqual(b.state.selectedSessionID, peer.tabID)
        XCTAssertEqual(a.state.selectedSessionID, tab.tabID)
        b.bringToFront()
        TerminalApprovalRegistry.shared.onFocusEntry?(.init(
            paneID: tab.id, rootTabID: tab.tabID, serverID: host.id, serverTitle: host.name,
            topic: "Review", updatedAt: Date()
        ))
        XCTAssertTrue(NSApp.orderedWindows.first { $0 === a.window || $0 === b.window } === a.window)
        XCTAssertEqual(b.state.selectedSessionID, peer.tabID)
        XCTAssertEqual(a.state.selectedSessionID, tab.tabID)
        XCTAssertEqual(model.workbenchWindows.count, 2)

        let bot = model.workbenchBotStore.createBot(
            name: "A", goal: "", primaryNodeID: host.id, workingDirectory: "~",
            engine: "claude", initialSessionID: tab.tabID
        )
        model.selectWorkbenchBot(bot.id, stageMode: .conversation, in: a)
        a.state.botSplitTerminalVisible = true
        model.updateWorkbenchStageWidth(1400, in: a.state)
        XCTAssertEqual(a.state.presentedRemoteSessionID, tab.tabID)
        b.bringToFront()
        model.focusWorkbenchApproval(WorkbenchPendingApproval(
            id: "focus", requester: .pane(tab.id), nodeID: host.id, nodeTitle: host.name,
            agentKind: .claude, toolName: "Bash", commandPreview: "echo test",
            targetPath: nil, riskTier: .tierB, createdAt: Date(), expiresAt: Date().addingTimeInterval(60)
        ), in: b)
        XCTAssertTrue(NSApp.orderedWindows.first { $0 === a.window || $0 === b.window } === a.window)
        XCTAssertEqual(b.state.selectedSessionID, peer.tabID)
        model.updateWorkbenchStageWidth(300, in: a.state)
        XCTAssertNil(a.state.presentedRemoteSessionID)
        XCTAssertEqual(b.state.presentedRemoteSessionID, peer.tabID)
        model.selectWorkbenchBot(bot.id, stageMode: .conversation, in: b)
        model.workbenchBotStore.archiveBot(bot.id)
        XCTAssertNil(a.state.selectedBotID)
        XCTAssertNil(b.state.selectedBotID)
        model.workbenchBotStore.unarchiveBot(bot.id)
        model.selectWorkbenchBot(bot.id, stageMode: .conversation, in: a)
        model.selectWorkbenchBot(bot.id, stageMode: .conversation, in: b)
        model.workbenchBotStore.deleteBot(bot.id)
        XCTAssertNil(a.state.selectedBotID)
        XCTAssertNil(b.state.selectedBotID)
        await model.shutdown()
    }
}
