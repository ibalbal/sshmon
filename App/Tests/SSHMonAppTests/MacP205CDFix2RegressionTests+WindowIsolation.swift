import AppKit
import XCTest
@testable import SSHMonApp

extension MacP205CDFix2RegressionTests {
    func testWorkbenchWindowIsolation() async throws {
        _ = NSApplication.shared
        let harness = try makeHarness(servers: [], loggedIn: false)
        defer { cleanupHarness(harness) }
        let model = harness.model
        let primary = model.workbenchRouter.ensureWindow(focus: false)
        let local = WorkbenchNodeItem.localMacNodeID
        model.workbenchRouter.openInstantShell(on: local, in: primary)
        let first = try XCTUnwrap(primary.state.selectedSessionID)
        let secondary = model.createAdditionalWorkbenchWindow(selecting: local, focus: false)
        model.workbenchRouter.openInstantShell(on: local, in: secondary)
        let second = try XCTUnwrap(secondary.state.selectedSessionID)
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(primary.state.selectedSessionID, first)
        let session = try XCTUnwrap(model.workbenchApp.localTabs[second]?.displaySession)

        model.workbenchRouter.toggleSidebar(in: secondary)
        XCTAssertTrue(primary.state.sidebarVisible)
        XCTAssertFalse(secondary.state.sidebarVisible)
        model.workbenchRouter.toggleSidebar(in: primary)
        model.workbenchRouter.toggleSidebar(in: secondary)
        XCTAssertFalse(primary.state.sidebarVisible)
        XCTAssertTrue(secondary.state.sidebarVisible)

        model.selectWorkbenchSession(nodeID: local, sessionID: second, in: primary)
        model.selectWorkbenchSession(nodeID: local, sessionID: first, in: secondary)
        XCTAssertEqual(primary.state.selectedSessionID, second)
        XCTAssertEqual(secondary.state.selectedSessionID, first)
        model.selectWorkbenchSession(nodeID: local, sessionID: first, in: primary)
        model.selectWorkbenchSession(nodeID: local, sessionID: second, in: secondary)
        secondary.detachAndClose()
        XCTAssertEqual(model.workbenchWindows.count, 1)
        XCTAssertTrue(model.workbenchApp.localTabs[second]?.displaySession === session)
        XCTAssertNotNil(model.workbenchApp.localTabs[first]?.displaySession)
        XCTAssertEqual(primary.state.selectedSessionID, first)
        await model.shutdown()
    }

    func testReviewPanelsKeepWindowTargetsAndDraftsSeparate() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let left = model.makeWorkbenchWindow()
        let right = model.makeWorkbenchWindow()
        let first = model.diffReviewPanel(for: left.state)
        let second = model.diffReviewPanel(for: right.state)
        first.configure(repoPath: "/tmp/left", workspaceID: "left")
        second.configure(repoPath: "/tmp/right", workspaceID: "right")
        XCTAssertEqual(first.repoPath, "/tmp/left")
        XCTAssertEqual(second.repoPath, "/tmp/right")
        first.baseRefDraft = "main"
        XCTAssertTrue(second.baseRefDraft.isEmpty)
        let a = model.sourceControlPanel(for: left.state)
        let b = model.sourceControlPanel(for: right.state)
        a.commitMessage = "left draft"
        XCTAssertTrue(b.commitMessage.isEmpty)
        model.orchestrationPanel(for: right.state).openWorkspace(.dagCanvas)
        XCTAssertFalse(model.orchestrationPanel(for: left.state).workspaceSheetPresented)
        XCTAssertTrue(model.orchestrationPanel(for: right.state).workspaceSheetPresented)
        await model.shutdown()
    }

    func testSameBotCanDisplayDifferentChildTerminalsInTwoWindows() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let local = WorkbenchNodeItem.localMacNodeID
        let left = model.makeWorkbenchWindow()
        let right = model.makeWorkbenchWindow()
        for window in [left, right] {
            window.state.updateStageWidth(1000)
            model.workbenchRouter.openInstantShell(on: local, in: window)
        }
        let first = try XCTUnwrap(left.state.selectedSessionID)
        let second = try XCTUnwrap(right.state.selectedSessionID)
        let bot = model.workbenchBotStore.createBot(primaryNodeID: local, initialSessionID: first)
        model.workbenchBotStore.attachNode(local, sessionID: second, to: bot.id)
        model.openOrFocusBotChildCLI(botID: bot.id, preferredSessionID: first, openInSplit: true, in: left)
        model.openOrFocusBotChildCLI(botID: bot.id, preferredSessionID: second, openInSplit: true, in: right)
        XCTAssertEqual(model.resolveWorkbenchStage(in: left.state).localTabID, first)
        XCTAssertEqual(model.resolveWorkbenchStage(in: right.state).localTabID, second)
        await model.shutdown()
    }
}
