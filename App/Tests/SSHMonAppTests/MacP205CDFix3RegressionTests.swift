import AppKit
import Carbon.HIToolbox
import Foundation
import SSHMonTestSupport
import SwiftTerm
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

/// P2-05C-D fix3 RED -> GREEN regression suite:
/// 1. Narrowing stage hides Bot split terminal and immediately rejects review note delivery.
/// 2. Closing a standalone local tab never falls back to a Bot-owned local session; stage & delivery stay consistent.
/// 3. Two windows selecting the same session reject delivery from the window that does not mount the terminal view.
/// 4. Remote split tabs resolve and deliver strictly to the displayed/focused pane (captured synchronously).
/// 5. Broadcast paste barrier survives window close (`unbindSurface`) and reopen, still blocking follow-up Enter.
@MainActor
final class MacP205CDFix3RegressionTests: XCTestCase {
    let testRoute = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 6, observedAt: Date())

    // MARK: - 1. Stage narrows below Bot split threshold -> immediate rejection

    func test1_NarrowingStageHidesBotSplitAndImmediatelyRejectsReviewNote() async throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "fix3-bot-narrow", host: "10.31.0.1", username: "dev", usesSSHConfig: false)
        let harness = try makeHarness(servers: [server])
        defer { cleanupHarness(harness) }
        let model = harness.model
        let service = harness.service

        let childSession = try XCTUnwrap(model.createAdditionalTerminalSession(for: server.id))
        childSession.shellIntegrationAutoInject = false
        let childPTY = try await openAirTTYTestTerminal(childSession, using: service, route: testRoute)
        childPTY.emitOutput("\u{1b}[?2004h")
        try await waitForAirTTYTerminalState("bot child bracketed paste ready") {
            childSession.core?.state.modes.bracketedPasteMode == true
        }

        let bot = model.workbenchBotStore.createBot(
            name: "NarrowSplitBot",
            goal: "",
            primaryNodeID: server.id,
            workingDirectory: "~",
            engine: "claude",
            initialSessionID: childSession.tabID
        )

        let controller = model.workbenchRouter.ensureWindow(selecting: server.id, focus: false)
        defer { controller.detachAndClose() }
        controller.state.sidebarVisible = false
        controller.state.companionVisible = false
        controller.window.setFrame(NSRect(x: 80, y: 80, width: 1200, height: 700), display: true)
        controller.state.botSplitTerminalVisible = true
        model.selectWorkbenchBot(bot.id, stageMode: .conversation, in: controller)
        controller.window.contentView?.layoutSubtreeIfNeeded()

        // Sanity check: while wide (>= 860pt), resolve produces `.botSplit` and captures childSession.
        try await waitForAirTTYTerminalState("stageWidth measured >= 860") {
            controller.state.stageWidth >= WorkbenchStageResolution.minimumBotSplitStageWidth
        }
        XCTAssertEqual(
            model.resolveWorkbenchStage(in: controller.state),
            .botSplit(botID: bot.id, terminal: .remote(tabID: childSession.tabID, paneID: childSession.id))
        )
        XCTAssertEqual(
            model.captureActiveWorkbenchWriteTarget(in: controller.state, window: controller.window)?.sessionID,
            childSession.id.rawValue
        )

        // Narrow the window below minimumBotSplitStageWidth (860pt) and IMMEDIATELY submit a review note
        // (zero sleep / zero yield between narrowing and submission).
        controller.window.setFrame(NSRect(x: 80, y: 80, width: 780, height: 700), display: true)

        XCTAssertLessThan(controller.state.stageWidth, WorkbenchStageResolution.minimumBotSplitStageWidth)
        XCTAssertEqual(
            model.resolveWorkbenchStage(in: controller.state),
            .botConversation(botID: bot.id)
        )
        XCTAssertNil(
            model.captureActiveWorkbenchWriteTarget(in: controller.state, window: controller.window),
            "captureActiveWorkbenchWriteTarget must immediately return nil once stage narrows"
        )

        let diffStore = model.diffReviewPanel(for: controller.state)
        diffStore.configure(repoPath: "/tmp/airtty-fix3-narrow", workspaceID: "ws-fix3-narrow")
        diffStore.beginComment(at: DiffCommentAnchor(filePath: "Stage.swift", side: .new, line: 12, anchorText: "let x = 1"))
        let added = await diffStore.submitComment(body: "Must be rejected when stage is too narrow for Bot split")
        XCTAssertTrue(added)

        XCTAssertNil(diffStore.captureActiveWriteTarget?(), "Narrowing stage below Bot split threshold must immediately reject target capture")
        DiffReviewView(store: diffStore).sendOpenNotesFromButton()
        XCTAssertEqual(diffStore.lastError, "没有可投递的终端。")
        XCTAssertTrue(childPTY.writtenData.isEmpty, "Hidden Bot split terminal must receive ZERO bytes after window narrows")

        await model.shutdown()
    }

    // MARK: - 2. Closing standalone local tab must never fall back to Bot-owned local session

    func test2_ClosingLocalTabNeverFallsBackToBotOwnedSessionAndKeepsStageDeliveryConsistent() async throws {
        _ = NSApplication.shared
        let harness = try makeHarness(servers: [])
        defer { cleanupHarness(harness) }
        let model = harness.model

        let (standaloneKeep, _, keepTab) = try await makeConnectedLocalPTY(in: model, title: "standalone-keep")
        let (_, botTransport, botTab) = try await makeConnectedLocalPTY(in: model, title: "bot-local")
        let (standaloneClose, _, closeTab) = try await makeConnectedLocalPTY(in: model, title: "standalone-close")

        _ = model.workbenchBotStore.createBot(
            name: "LocalOwnerBot",
            goal: "",
            primaryNodeID: WorkbenchNodeItem.localMacNodeID,
            workingDirectory: "~",
            engine: "claude",
            initialSessionID: botTab
        )

        let controller = model.workbenchRouter.ensureWindow(selecting: WorkbenchNodeItem.localMacNodeID, focus: false)
        defer { controller.detachAndClose() }
        controller.state.selectedBotID = nil
        controller.state.selectedNodeID = WorkbenchNodeItem.localMacNodeID
        controller.state.selectedSessionID = closeTab
        controller.window.contentView?.layoutSubtreeIfNeeded()

        // Closing `standaloneClose` (when `botLocal` is the last item before it) MUST skip `botLocal`
        // and fall back to `standaloneKeep`!
        let firstCloseOutcome = try XCTUnwrap(model.directoryRows.first { $0.openTab?.paneID == standaloneClose.id })
        try await model.manage(.closeDisplay, target: model.managementTarget(firstCloseOutcome))
        XCTAssertNil(model.localPTYSession(for: standaloneClose.id))
        XCTAssertEqual(
            controller.state.selectedSessionID,
            keepTab,
            "Closing a standalone local tab must skip Bot-owned local sessions and pick the remaining standalone local session"
        )
        XCTAssertEqual(model.resolveWorkbenchStage(in: controller.state), .localTerminal(tabID: keepTab, paneID: standaloneKeep.id))

        // Close the final standalone local tab -> fallback MUST NOT select `botLocal.id` (must be nil)!
        let outcome = try XCTUnwrap(model.directoryRows.first { $0.openTab?.paneID == standaloneKeep.id })
        try await model.manage(.closeDisplay, target: model.managementTarget(outcome))
        XCTAssertNil(model.localPTYSession(for: standaloneKeep.id))
        XCTAssertNil(
            controller.state.selectedSessionID,
            "Closing the last standalone local tab must set selectedSessionID to nil, never fall back to a Bot-owned local session"
        )
        XCTAssertTrue(model.workbenchWindows.allSatisfy { $0.state.selectedSessionID != botTab })
        XCTAssertEqual(model.resolveWorkbenchStage(in: controller.state), .empty)
        XCTAssertNil(model.captureActiveWorkbenchWriteTarget(in: controller.state, window: controller.window))

        // Even if selectedSessionID were forcibly pointed at the Bot-owned local session, resolve & delivery both reject.
        controller.state.selectedSessionID = botTab
        XCTAssertEqual(model.resolveWorkbenchStage(in: controller.state), .empty)
        XCTAssertNil(model.captureActiveWorkbenchWriteTarget(in: controller.state, window: controller.window))
        controller.state.selectedSessionID = nil

        let diffStore = model.diffReviewPanel(for: controller.state)
        diffStore.configure(repoPath: "/tmp/airtty-fix3-local-close", workspaceID: "ws-fix3-local-close")
        diffStore.beginComment(at: DiffCommentAnchor(filePath: "Local.swift", side: .new, line: 8, anchorText: "let y = 2"))
        let added = await diffStore.submitComment(body: "Must never leak to Bot-owned local session")
        XCTAssertTrue(added)

        XCTAssertNil(diffStore.captureActiveWriteTarget?(), "Delivery must be rejected when only a Bot-owned local session remains")
        DiffReviewView(store: diffStore).sendOpenNotesFromButton()
        XCTAssertEqual(diffStore.lastError, "没有可投递的终端。")
        XCTAssertTrue(botTransport.writtenPayloads.isEmpty)
        XCTAssertTrue(botTransport.immediatePayloads.isEmpty)

        await model.shutdown()
    }

    // MARK: - 3. Two windows selecting the same session -> unmounted window rejected

    func test3_TwoWindowsContestingSameSessionRejectDeliveryFromUnmountedWindow() async throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "fix3-shared", host: "10.31.0.3", username: "dev", usesSSHConfig: false)
        let harness = try makeHarness(servers: [server])
        defer { cleanupHarness(harness) }
        let model = harness.model
        let service = harness.service

        let sharedSession = try XCTUnwrap(model.createAdditionalTerminalSession(for: server.id))
        sharedSession.shellIntegrationAutoInject = false
        let sharedPTY = try await openAirTTYTestTerminal(sharedSession, using: service, route: testRoute)
        sharedPTY.emitOutput("\u{1b}[?2004h")
        try await waitForAirTTYTerminalState("shared bracketed paste ready") {
            sharedSession.core?.state.modes.bracketedPasteMode == true
        }

        let winA = model.workbenchRouter.ensureWindow(selecting: server.id, focus: false)
        let winB = model.createAdditionalWorkbenchWindow(selecting: server.id, focus: false)
        defer {
            winB.detachAndClose()
            winA.detachAndClose()
        }
        winA.state.selectedNodeID = server.id
        winA.state.selectedSessionID = sharedSession.tabID
        winB.state.selectedNodeID = server.id
        winB.state.selectedSessionID = sharedSession.tabID
        winA.window.contentView?.layoutSubtreeIfNeeded()
        winB.window.contentView?.layoutSubtreeIfNeeded()

        // Exactly one window actually hosts `sharedSession.terminal`.
        let mountedWindow = try XCTUnwrap(sharedSession.terminal.window, "Shared session terminal must be mounted in one window")
        let mountedController: WorkbenchWindowController = (mountedWindow === winA.window) ? winA : winB
        let unmountedController: WorkbenchWindowController = (mountedWindow === winA.window) ? winB : winA
        XCTAssertTrue(sharedSession.terminal.window === mountedController.window)
        XCTAssertTrue(sharedSession.terminal.window !== unmountedController.window)
        XCTAssertEqual(
            model.captureActiveWorkbenchWriteTarget(in: mountedController.state, window: mountedController.window)?.sessionID,
            sharedSession.id.rawValue,
            "Window that actually mounts the terminal view must capture its writeTarget"
        )
        XCTAssertNil(
            model.captureActiveWorkbenchWriteTarget(in: unmountedController.state, window: unmountedController.window),
            "Window that does not mount the terminal view must return nil writeTarget"
        )

        let diffStore = model.diffReviewPanel(for: unmountedController.state)
        diffStore.configure(repoPath: "/tmp/airtty-fix3-contest", workspaceID: "ws-fix3-contest")
        diffStore.beginComment(at: DiffCommentAnchor(filePath: "Contest.swift", side: .new, line: 5, anchorText: "return"))
        let added = await diffStore.submitComment(body: "Unmounted window must not deliver")
        XCTAssertTrue(added)

        XCTAssertNil(diffStore.captureActiveWriteTarget?(), "Window that does not mount the terminal view must capture nil target")
        DiffReviewView(store: diffStore).sendOpenNotesFromButton()
        XCTAssertEqual(diffStore.lastError, "没有可投递的终端。")
        XCTAssertTrue(sharedPTY.writtenData.isEmpty, "Session must receive ZERO bytes from unmounted competing window")

        await model.shutdown()
    }

    // MARK: - 4. Remote split resolves & delivers strictly to the displayed/focused pane

    func test4_RemoteSplitDeliversStrictlyToFocusedDisplayedPane() async throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "fix3-split", host: "10.31.0.4", username: "dev", usesSSHConfig: false)
        let harness = try makeHarness(servers: [server])
        defer { cleanupHarness(harness) }
        let model = harness.model
        let service = harness.service

        let pane1 = try XCTUnwrap(model.createAdditionalTerminalSession(for: server.id))
        pane1.shellIntegrationAutoInject = false
        let pty1 = try await openAirTTYTestTerminal(pane1, using: service, route: testRoute)
        let pane2 = try XCTUnwrap(pane1.splitRight())
        pane2.shellIntegrationAutoInject = false
        let pty2 = try await nextAirTTYTestEvent(service.openedPTYHandles, "split pane 2 PTY")
        await service.emitRouteUpdate(testRoute, forSession: pty2.sessionID)
        await service.emitStateUpdate(.connected, forSession: pty2.sessionID)
        try await waitForAirTTYTerminalState("split pane 2 connected") {
            pane2.status == .connected && pane2.currentAttachmentIdentity != nil
        }

        pty1.emitOutput("\u{1b}[?2004h")
        pty2.emitOutput("\u{1b}[?2004h")
        try await waitForAirTTYTerminalState("both panes bracketed paste ready") {
            pane1.core?.state.modes.bracketedPasteMode == true
                && pane2.core?.state.modes.bracketedPasteMode == true
        }

        let controller = model.workbenchRouter.ensureWindow(selecting: server.id, focus: false)
        defer { controller.detachAndClose() }
        controller.state.selectedNodeID = server.id
        controller.state.selectedSessionID = pane1.tabID
        pane1.splitContainer.focus(pane2.id, makeFirstResponder: false)
        controller.window.contentView?.layoutSubtreeIfNeeded()

        // Verify resolve identifies the exact focused split pane (`pane2.id`), not just the root `tabID`.
        let resolvedSplit = model.resolveWorkbenchStage(in: controller.state)
        XCTAssertEqual(resolvedSplit, .remoteTerminal(tabID: pane1.tabID, paneID: pane2.id))
        XCTAssertEqual(resolvedSplit.terminalSessionID, pane2.id)

        // Capture writeTarget synchronously while pane2 is focused, then switch focus to pane1
        // before async delivery — delivery MUST still land strictly on pane2!
        let boundPane2Target = try XCTUnwrap(
            model.captureActiveWorkbenchWriteTarget(in: controller.state, window: controller.window)
        )
        XCTAssertEqual(boundPane2Target.sessionID, pane2.id.rawValue)

        let (pane2Writes, pane2Receipt) = AsyncStream<Data>.makeStream()
        defer { pane2Receipt.finish() }
        pty2.setWriteAction { pane2Receipt.yield($0) }

        let diffStore = model.diffReviewPanel(for: controller.state)
        diffStore.configure(repoPath: "/tmp/airtty-fix3-split", workspaceID: "ws-fix3-split")
        diffStore.beginComment(at: DiffCommentAnchor(filePath: "Split.swift", side: .new, line: 20, anchorText: "func run()"))
        let added = await diffStore.submitComment(body: "Deliver strictly to focused split pane 2")
        XCTAssertTrue(added)

        let delivered = await diffStore.sendOpenNotesToAgent(boundTarget: boundPane2Target)
        XCTAssertTrue(delivered)
        let received = try await nextAirTTYTestEvent(pane2Writes, "pane2 receives review note", timeout: .seconds(2))
        XCTAssertTrue(String(decoding: received, as: UTF8.self).contains("Deliver strictly to focused split pane 2"))
        XCTAssertTrue(pty1.writtenData.isEmpty, "Unfocused sibling pane 1 must receive ZERO bytes")

        // Now switch focus to pane1 and deliver using previously captured `boundPane2Target` -> STILL lands on pane2!
        pane1.splitContainer.focus(pane1.id, makeFirstResponder: false)
        XCTAssertEqual(
            model.resolveWorkbenchStage(in: controller.state),
            .remoteTerminal(tabID: pane1.tabID, paneID: pane1.id)
        )
        diffStore.beginComment(at: DiffCommentAnchor(filePath: "Split.swift", side: .new, line: 24, anchorText: "return"))
        let added2 = await diffStore.submitComment(body: "Bound target stays on pane 2 after focus change")
        XCTAssertTrue(added2)
        let deliveredBound = await diffStore.sendOpenNotesToAgent(boundTarget: boundPane2Target)
        XCTAssertTrue(deliveredBound)
        let receivedBound = try await nextAirTTYTestEvent(pane2Writes, "pane2 receives bound note", timeout: .seconds(2))
        XCTAssertTrue(String(decoding: receivedBound, as: UTF8.self).contains("Bound target stays on pane 2 after focus change"))
        XCTAssertTrue(pty1.writtenData.isEmpty, "pane1 must remain untouched when delivering to bound pane2 target")

        await model.shutdown()
    }

    // MARK: - 5. Broadcast paste failure barrier survives window close and reopen

    func test5_BroadcastPasteBarrierSurvivesWindowCloseAndReopen() async throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "fix3-barrier", host: "10.31.0.5", username: "dev", usesSSHConfig: false)
        let harness = try makeHarness(servers: [server])
        defer { cleanupHarness(harness) }
        let model = harness.model
        let service = harness.service

        let paneA = try XCTUnwrap(model.createAdditionalTerminalSession(for: server.id))
        paneA.shellIntegrationAutoInject = false
        let handleA = try await openAirTTYTestTerminal(paneA, using: service, route: testRoute)
        let paneB = try XCTUnwrap(paneA.splitRight())
        paneB.shellIntegrationAutoInject = false
        let handleB = try await nextAirTTYTestEvent(service.openedPTYHandles, "barrier pane B PTY")
        await service.emitRouteUpdate(testRoute, forSession: handleB.sessionID)
        await service.emitStateUpdate(.connected, forSession: handleB.sessionID)
        try await waitForAirTTYTerminalState("barrier pane B connected") {
            paneB.status == .connected && paneB.currentAttachmentIdentity != nil
        }

        // Open Workbench window hosting the split tab with broadcast enabled.
        let win1 = model.workbenchRouter.ensureWindow(selecting: server.id, focus: false)
        win1.state.selectedNodeID = server.id
        win1.state.selectedSessionID = paneA.tabID
        model.syncWorkbenchPresentedRemoteSession(to: paneA.tabID, in: win1.state, activateIn: win1.window, focus: false)
        win1.window.contentView?.layoutSubtreeIfNeeded()
        paneA.splitContainer.setBroadcastInputEnabled(true)
        XCTAssertTrue(paneA.splitContainer.isBroadcastInputEnabled)

        // Make pane B fail broadcast paste delivery (switch pane B to observer read-only so it skips broadcast paste).
        handleB.emitEvent(.controlChanged(
            AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: "iPad")
        ))
        try await waitForAirTTYTerminalState("pane B enters observer read-only") {
            !paneB.terminal.acceptsShellInput
        }

        let pasteOutcome = await paneA.terminal.submitPaste("echo dangerous-cmd", mode: .interactive)
        guard case .delivered(.written) = pasteOutcome else {
            return XCTFail("Expected primary pane A paste to succeed, got \(pasteOutcome)")
        }
        XCTAssertTrue(handleB.writtenData.isEmpty, "Read-only pane B must not receive broadcast paste")

        // Close window (calls `unbindPresentedSurface()` -> `unbindSurface()`), then reopen window!
        win1.detachAndClose()
        if let saveTask = win1.closeCheckpointTask {
            await saveTask.value
        }

        let win2 = model.workbenchRouter.ensureWindow(selecting: server.id, focus: false)
        defer { win2.detachAndClose() }
        win2.state.selectedNodeID = server.id
        win2.state.selectedSessionID = paneA.tabID
        model.syncWorkbenchPresentedRemoteSession(to: paneA.tabID, in: win2.state, activateIn: win2.window, focus: false)
        win2.window.contentView?.layoutSubtreeIfNeeded()

        // Pane B regains control (becomes writable again) after window reopen!
        handleB.emitEvent(.controlChanged(
            AirTTYPTYControlState(role: .controller, writeMode: "exclusive", controllerDeviceName: "This Mac")
        ))
        try await waitForAirTTYTerminalState("pane B regains controller role") {
            paneB.terminal.acceptsShellInput && paneB.core?.writeTarget != nil
        }

        // Press Enter on pane A in broadcast mode -> pane B's barrier MUST STILL intercept Enter!
        let enterDown = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: win2.window.windowNumber, context: nil, characters: "\r",
            charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: UInt16(kVK_Return)
        ))
        let enterUp = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyUp, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: win2.window.windowNumber, context: nil, characters: "\r",
            charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: UInt16(kVK_Return)
        ))

        let (writesA, receiptA) = AsyncStream<Data>.makeStream()
        defer { receiptA.finish() }
        handleA.setWriteAction { receiptA.yield($0) }

        paneA.terminal.keyDown(with: enterDown)
        paneA.terminal.keyUp(with: enterUp)
        let sentToA = try await nextAirTTYTestEvent(writesA, "pane A receives Enter", timeout: .seconds(2))
        XCTAssertEqual(String(decoding: sentToA, as: UTF8.self), "\r")
        await paneB.core?.waitUntilParserIdle()
        XCTAssertTrue(
            handleB.writtenData.isEmpty,
            "Broadcast paste failure barrier MUST survive window close/reopen and still block follow-up Enter on pane B"
        )

        // Fresh subsequent command after Enter terminator was consumed broadcasts normally to pane B.
        let (writesB, receiptB) = AsyncStream<Data>.makeStream()
        defer { receiptB.finish() }
        handleB.setWriteAction { receiptB.yield($0) }
        let keyX = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: win2.window.windowNumber, context: nil, characters: "x",
            charactersIgnoringModifiers: "x", isARepeat: false, keyCode: UInt16(kVK_ANSI_X)
        ))
        paneA.terminal.keyDown(with: keyX)
        let sentToB = try await nextAirTTYTestEvent(writesB, "pane B receives fresh command after barrier clears", timeout: .seconds(2))
        XCTAssertEqual(String(decoding: sentToB, as: UTF8.self), "x")

        await model.shutdown()
    }
}
