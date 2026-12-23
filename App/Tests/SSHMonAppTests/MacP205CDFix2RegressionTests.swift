import AppKit
import Foundation
import SSHMonTestSupport
import SwiftTerm
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

/// P2-05C-D Rework 2 (fix2) RED → GREEN regression suite covering items 1–4:
/// - Item 1: Stage-exact writeTarget delivery with zero fallbacks (Bot without terminal -> nil,
///   closed/missing selected session -> nil).
/// - Item 2 (`+Layout`): Multi-window layout manifest v2 (Workbench windows save only frame & selection,
///   App-level `workbenchTabs` restore first, closing primary before quit preserves secondary,
///   two Workbench windows with distinct tabs round-trip without cross-talk, v1 ignored).
/// - Item 3: Closing an entire split tab settles each pane independently (A removed immediately,
///   failed B stays with retry; retrying B removes tab).
/// - Item 4: Normal window close (Workbench & Workspace) saves latest checkpoint `streamOffset`
///   and unbinds Surface while keeping live sessions running (no detach, no termination).
@MainActor
final class MacP205CDFix2RegressionTests: XCTestCase {
    let testRoute = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 6, observedAt: Date())

    // MARK: - Item 1: Stage-Exact Delivery Target (Zero Fallbacks)

    func test1a_SecondaryWindowBotWithoutTerminalDeliversToNoSession() async throws {
        _ = NSApplication.shared
        let serverMain = ServerDefinition(name: "fix2-main", host: "10.30.0.1", username: "dev", usesSSHConfig: false)
        let harness = try makeHarness(servers: [serverMain])
        defer { cleanupHarness(harness) }
        let model = harness.model
        let service = harness.service

        let mainSession = try XCTUnwrap(model.createAdditionalTerminalSession(for: serverMain.id))
        mainSession.shellIntegrationAutoInject = false
        let mainPTY = try await openAirTTYTestTerminal(mainSession, using: service, route: testRoute)
        mainPTY.emitOutput("\u{1b}[?2004h")
        try await waitForAirTTYTerminalState("main bracketed paste ready") {
            mainSession.core?.state.modes.bracketedPasteMode == true
        }

        let primaryWin = model.workbenchRouter.ensureWindow(selecting: serverMain.id, focus: false)
        primaryWin.state.selectedNodeID = serverMain.id
        primaryWin.state.selectedSessionID = mainSession.id

        // Secondary window shows a Bot that has NO child terminal yet (same node as primary's live session).
        let bot = model.workbenchBotStore.createBot(
            name: "NoTerminalBot",
            goal: "",
            primaryNodeID: serverMain.id,
            workingDirectory: "~",
            engine: "claude"
        )
        XCTAssertTrue(bot.sessionIDs.isEmpty)
        XCTAssertNil(bot.activeSessionID)

        let secondaryWin = model.createAdditionalWorkbenchWindow(selecting: serverMain.id, focus: false)
        model.selectWorkbenchBot(bot.id, stageMode: .conversation, in: secondaryWin)
        XCTAssertEqual(secondaryWin.state.selectedBotID, bot.id)
        XCTAssertNil(
            model.captureActiveWorkbenchWriteTarget(in: secondaryWin.state, window: secondaryWin.window),
            "Bot stage with no terminal must return nil writeTarget and never fall through to node sessions"
        )

        let palette = TerminalCommandPaletteController()
        model.selectedID = serverMain.id
        palette.present(model: model, in: secondaryWin, showPanel: false)
        palette.dispatchCommandToTerminal("echo wrong-window", execute: true)
        XCTAssertNotNil(palette.commandError)
        XCTAssertTrue(palette.isPresented)
        XCTAssertTrue(mainPTY.writtenData.isEmpty)
        XCTAssertEqual(primaryWin.state.selectedSessionID, mainSession.id)
        XCTAssertEqual(secondaryWin.state.selectedBotID, bot.id)
        palette.dismiss()

        let diffStore = model.diffReviewPanel(for: secondaryWin.state)
        diffStore.configure(repoPath: "/tmp/airtty-fix2-bot", workspaceID: "ws-fix2-bot")
        diffStore.beginComment(at: DiffCommentAnchor(filePath: "Bot.swift", side: .new, line: 10, anchorText: "let x = 1"))
        let added = await diffStore.submitComment(body: "Must not leak to primary session")
        XCTAssertTrue(added)

        XCTAssertNil(diffStore.captureActiveWriteTarget?(), "Submitting review notes from a terminal-less Bot stage must capture nil target")
        DiffReviewView(store: diffStore).sendOpenNotesFromButton()
        XCTAssertEqual(diffStore.lastError, "没有可投递的终端。")
        XCTAssertEqual(diffStore.comments.first?.status, .open)
        XCTAssertTrue(mainPTY.writtenData.isEmpty, "No session may receive notes from a terminal-less Bot stage")

        await model.shutdown()
    }

    func test1b_PrimaryWindowClosedSelectedSessionReturnsNilAndDeliversToNoSession() async throws {
        _ = NSApplication.shared
        let serverA = ServerDefinition(name: "fix2-srv-a", host: "10.30.0.2", username: "dev", usesSSHConfig: false)
        let harness = try makeHarness(servers: [serverA])
        defer { cleanupHarness(harness) }
        let model = harness.model
        let service = harness.service

        let sessionA = try XCTUnwrap(model.createAdditionalTerminalSession(for: serverA.id))
        let sessionB = try XCTUnwrap(model.createAdditionalTerminalSession(for: serverA.id))
        sessionA.shellIntegrationAutoInject = false
        sessionB.shellIntegrationAutoInject = false
        let ptyA = try await openAirTTYTestTerminal(sessionA, using: service, route: testRoute)
        let ptyB = try await openAirTTYTestTerminal(sessionB, using: service, route: testRoute)
        ptyA.emitOutput("\u{1b}[?2004h")
        ptyB.emitOutput("\u{1b}[?2004h")
        try await waitForAirTTYTerminalState("bracketed paste ready") {
            sessionA.core?.state.modes.bracketedPasteMode == true
                && sessionB.core?.state.modes.bracketedPasteMode == true
        }

        let primaryWin = model.workbenchRouter.ensureWindow(selecting: serverA.id, focus: false)
        primaryWin.state.selectedNodeID = serverA.id
        primaryWin.state.selectedSessionID = sessionA.id

        let secondaryWin = model.createAdditionalWorkbenchWindow(selecting: serverA.id, focus: false)
        secondaryWin.state.selectedNodeID = serverA.id
        secondaryWin.state.selectedSessionID = sessionB.id

        ptyA.scriptExitCode(0)
        ptyA.finishOutput()
        try await waitForAirTTYTerminalState("sessionA ended") { sessionA.status == .ended }
        let closedOutcome = await model.closeUnattachedRemoteTab(sessionA.id)
        XCTAssertEqual(closedOutcome, .forgotten)
        XCTAssertNil(model.session(byTabID: sessionA.id))

        for candidateSelection: UUID? in [sessionA.id, nil] {
            primaryWin.state.selectedSessionID = candidateSelection
            XCTAssertNil(
                model.captureActiveWorkbenchWriteTarget(in: primaryWin.state, window: primaryWin.window),
                "Closed/missing remote selectedSessionID must return nil rather than falling back to sibling sessionB"
            )
        }

        primaryWin.state.selectedSessionID = sessionA.id
        let diffStore = model.diffReviewPanel(for: primaryWin.state)
        diffStore.configure(repoPath: "/tmp/airtty-fix2-closed", workspaceID: "ws-fix2-closed")
        diffStore.beginComment(at: DiffCommentAnchor(filePath: "Closed.swift", side: .new, line: 3, anchorText: "return"))
        let added = await diffStore.submitComment(body: "Must not hit sessionB")
        XCTAssertTrue(added)

        XCTAssertNil(diffStore.captureActiveWriteTarget?())
        DiffReviewView(store: diffStore).sendOpenNotesFromButton()
        XCTAssertEqual(diffStore.lastError, "没有可投递的终端。")
        XCTAssertTrue(ptyB.writtenData.isEmpty, "Sibling sessionB must NOT receive notes after primary selection closed")

        let localID = UUID()
        model.workbenchApp.localSessions = [
            WorkbenchSessionItem(
                id: localID, nodeID: WorkbenchNodeItem.localMacNodeID, title: "zsh",
                directory: "~", statusText: "ok", isConnected: true, isDetached: false,
                hasUnreadOutput: false, launchCommand: nil, agentKind: nil,
                turnState: .idle, pendingApproval: nil, isDemoPreview: false
            )
        ]
        primaryWin.state.selectedNodeID = WorkbenchNodeItem.localMacNodeID
        primaryWin.state.selectedSessionID = UUID()
        XCTAssertNil(
            model.activeWorkbenchLocalSessionID(in: primaryWin.state),
            "activeWorkbenchLocalSessionID must not fall back to localSessions.first"
        )
        primaryWin.state.selectedSessionID = nil
        XCTAssertNil(
            model.activeWorkbenchLocalSessionID(in: primaryWin.state),
            "activeWorkbenchLocalSessionID must return nil when selectedSessionID is nil"
        )

        await model.shutdown()
    }

    // MARK: - Item 3: Closing Split Tab Settles Each Pane Independently

    func test3_CloseTabSettlesEachPaneIndependentlyAndRemovesTabAfterRetry() async throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "fix2-split-close", host: "10.30.0.20", username: "ops", usesSSHConfig: false)
        final class FailOnceForPane: @unchecked Sendable {
            private let lock = NSLock()
            private var targetName: String?
            private var remaining = 0
            func arm(_ id: UUID) {
                lock.withLock { targetName = "\(id.uuidString).checkpoint"; remaining = 1 }
            }
            func shouldFail(_ url: URL) -> Bool {
                lock.withLock {
                    guard remaining > 0, url.lastPathComponent == targetName else { return false }
                    remaining -= 1
                    return true
                }
            }
        }
        let failGate = FailOnceForPane()
        let stateDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-fix2-3-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        let cpDir = stateDir.appendingPathComponent("checkpoints", isDirectory: true)
        let customStore = TerminalCheckpointStore(
            directory: cpDir,
            removeFile: { url in
                if failGate.shouldFail(url) { throw CocoaError(.fileWriteNoPermission) }
                try FileManager.default.removeItem(at: url)
            }
        )
        let visibleWindow = makeVisibleTestWindow()
        defer { visibleWindow.close() }
        let autoConfirm = MacTerminalCloseConfirmation(
            presentSheet: { _, _, completion in completion(.alertFirstButtonReturn) },
            fallbackWindowProvider: { visibleWindow }
        )

        let harness = try makeHarness(
            servers: [server],
            sharedStateDir: stateDir,
            closeConfirmation: autoConfirm,
            checkpointStore: customStore
        )
        defer { cleanupHarness(harness) }
        let model = harness.model
        let service = harness.service

        let paneA = try XCTUnwrap(model.createAdditionalTerminalSession(for: server.id))
        paneA.shellIntegrationAutoInject = false
        let handleA = try await openAirTTYTestTerminal(paneA, using: service, route: testRoute)
        let paneB = try XCTUnwrap(paneA.splitRight())
        paneB.shellIntegrationAutoInject = false
        let handleB = try await nextAirTTYTestEvent(service.openedPTYHandles, "split pane B PTY")
        await service.emitRouteUpdate(testRoute, forSession: handleB.sessionID)
        await service.emitStateUpdate(.connected, forSession: handleB.sessionID)
        try await waitForAirTTYTerminalState("pane B connected") {
            paneB.status == .connected && paneB.currentAttachmentIdentity != nil
        }

        handleA.emitOutput("FIX2-PANE-A\r\n")
        handleB.emitOutput("FIX2-PANE-B\r\n")
        _ = try await waitForAirTTYTerminalOutput(paneA, containing: "FIX2-PANE-A")
        _ = try await waitForAirTTYTerminalOutput(paneB, containing: "FIX2-PANE-B")
        await paneA.core?.saveCheckpoint()
        await paneB.core?.saveCheckpoint()

        failGate.arm(paneB.id)
        model.requestCloseRemoteTab(paneA.id, in: visibleWindow)
        try await waitForAirTTYTerminalState("pane B removalFailed surfaced") {
            paneB.lastLifecycleNotice == .removalFailed(hostExitConfirmed: true)
        }

        XCTAssertNotNil(model.session(byTabID: paneA.id), "Tab stays open while failed pane B awaits retry")
        XCTAssertEqual(paneA.splitContainer.panes.map(\.id), [paneB.id], "Forgotten pane A must be removed immediately, leaving only B")
        XCTAssertFalse(paneA.splitContainer.hasSplits)
        XCTAssertTrue(paneA.splitContainer.displaySession === paneB)
        XCTAssertEqual(handleA.closeRequestCount, 1)
        XCTAssertEqual(handleB.closeRequestCount, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cpDir.appendingPathComponent("\(paneA.id.uuidString).checkpoint").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: cpDir.appendingPathComponent("\(paneB.id.uuidString).checkpoint").path))

        let retry = try XCTUnwrap(paneB.terminal.sessionCommands().first { $0.action == .retryRemoval })
        retry.perform()
        try await waitForAirTTYTerminalState("tab removed after retrying last pane B") {
            model.session(byTabID: paneA.id) == nil
        }
        XCTAssertTrue(model.terminalSessions.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cpDir.appendingPathComponent("\(paneB.id.uuidString).checkpoint").path))
        XCTAssertEqual(handleB.closeRequestCount, 1, "Retry must not re-terminate host process")

        await model.shutdown()
    }

    // MARK: - Item 4: Normal Window Close Saves Latest Checkpoint & Unbinds Surface Without Detaching

    func test4_ClosingWorkbenchAndWorkspaceWindowSavesLatestStreamOffsetAndUnbindsSurface() async throws {
        _ = NSApplication.shared
        let (serverWB, serverWS) = makeColdRestoreServers(tag: "4")
        let harness = try makeHarness(servers: [serverWB, serverWS], loggedIn: true)
        defer { cleanupHarness(harness) }
        let model = harness.model
        let service = harness.service
        let login = try XCTUnwrap(model.trustedIdentityProvider.activeLogin)

        // 4A. Workbench window close: updates checkpoint streamOffset, unbinds Surface, no detach/kill.
        let wbSession = try XCTUnwrap(model.createAdditionalTerminalSession(for: serverWB.id))
        wbSession.shellIntegrationAutoInject = false
        let wbHandle = try await openAirTTYTestTerminal(wbSession, using: service, route: testRoute)
        let wbInitialPayload = "WB-INITIAL-CHUNK-1\r\n"
        wbHandle.emitOutput(wbInitialPayload)
        _ = try await waitForAirTTYTerminalOutput(wbSession, containing: "WB-INITIAL-CHUNK-1")
        await wbSession.core?.saveCheckpoint()
        let wbSavedBefore = wbSession.checkpointStatus.lastSavedAt
        let wbInitialReads = try await model.terminalCheckpointStore.all(for: login)
        let wbInitialCP = try XCTUnwrap(wbInitialReads.first { $0.checkpoint?.sessionID == wbSession.id }?.checkpoint)

        let wbWindow = model.workbenchRouter.ensureWindow(selecting: serverWB.id, focus: false)
        wbWindow.state.selectedNodeID = serverWB.id
        wbWindow.state.selectedSessionID = wbSession.id
        model.syncWorkbenchPresentedRemoteSession(to: wbSession.id, in: wbWindow.state, activateIn: wbWindow.window, focus: false)
        XCTAssertNotEqual(wbSession.surfaceView.renderSurface.currentBindingIdentity, .unbound)

        let wbExtraPayload = "WB-FRESH-OUTPUT-BEFORE-WINDOW-CLOSE-1234567890\r\n"
        wbHandle.emitOutput(wbExtraPayload)
        _ = try await waitForAirTTYTerminalOutput(wbSession, containing: "WB-FRESH-OUTPUT-BEFORE-WINDOW-CLOSE-1234567890")
        let wbExpectedOffset = UInt64(wbInitialPayload.utf8.count + wbExtraPayload.utf8.count)

        wbWindow.detachAndClose()

        XCTAssertEqual(
            wbSession.surfaceView.renderSurface.currentBindingIdentity,
            .unbound,
            "Closing Workbench window must unbind presented Surface"
        )
        XCTAssertEqual(wbHandle.detachCount, 0, "Window close must NOT detach live session")
        XCTAssertEqual(wbHandle.closeRequestCount, 0, "Window close must NOT terminate live process")
        XCTAssertEqual(wbSession.status, .connected)

        let wbSaveTask = try XCTUnwrap(wbWindow.closeCheckpointTask, "Closing Workbench window must launch checkpoint save task")
        await wbSaveTask.value
        XCTAssertNotEqual(wbSession.checkpointStatus.lastSavedAt, wbSavedBefore)
        let wbAfterReads = try await model.terminalCheckpointStore.all(for: login)
        let wbAfterCP = try XCTUnwrap(wbAfterReads.first { $0.checkpoint?.sessionID == wbSession.id }?.checkpoint)
        XCTAssertGreaterThan(wbAfterCP.streamOffset, wbInitialCP.streamOffset)
        XCTAssertGreaterThanOrEqual(wbAfterCP.streamOffset, wbExpectedOffset)

        let reopenedWB = model.workbenchRouter.ensureWindow(selecting: serverWB.id, focus: false)
        reopenedWB.state.selectedSessionID = wbSession.id
        model.syncWorkbenchPresentedRemoteSession(to: wbSession.id, in: reopenedWB.state, activateIn: reopenedWB.window, focus: false)
        XCTAssertNotEqual(
            wbSession.surfaceView.renderSurface.currentBindingIdentity,
            .unbound,
            "Reopening Workbench window must rebind the live session's Surface"
        )
        reopenedWB.detachAndClose()

        // 4B. Workspace window close: updates checkpoint streamOffset, unbinds Surface, no detach/kill.
        let wsSession = try XCTUnwrap(model.createAdditionalTerminalSession(for: serverWS.id))
        wsSession.shellIntegrationAutoInject = false
        let wsHandle = try await openAirTTYTestTerminal(wsSession, using: service, route: testRoute)
        let wsInitialPayload = "WS-INITIAL-CHUNK-1\r\n"
        wsHandle.emitOutput(wsInitialPayload)
        _ = try await waitForAirTTYTerminalOutput(wsSession, containing: "WS-INITIAL-CHUNK-1")
        await wsSession.core?.saveCheckpoint()
        let wsSavedBefore = wsSession.checkpointStatus.lastSavedAt
        let wsInitialReads = try await model.terminalCheckpointStore.all(for: login)
        let wsInitialCP = try XCTUnwrap(wsInitialReads.first { $0.checkpoint?.sessionID == wsSession.id }?.checkpoint)

        let wsWindow = try XCTUnwrap(model.openWorkspaceTerminal(for: serverWS.id, inNewWindow: true))
        wsWindow.openTabs = [wsSession]
        wsWindow.terminalSession = wsSession
        XCTAssertNotEqual(wsSession.surfaceView.renderSurface.currentBindingIdentity, .unbound)

        let wsExtraPayload = "WS-FRESH-OUTPUT-BEFORE-WINDOW-CLOSE-0987654321\r\n"
        wsHandle.emitOutput(wsExtraPayload)
        _ = try await waitForAirTTYTerminalOutput(wsSession, containing: "WS-FRESH-OUTPUT-BEFORE-WINDOW-CLOSE-0987654321")
        let wsExpectedOffset = UInt64(wsInitialPayload.utf8.count + wsExtraPayload.utf8.count)

        wsWindow.detachAndCloseWindow()

        XCTAssertEqual(
            wsSession.surfaceView.renderSurface.currentBindingIdentity,
            .unbound,
            "Closing Workspace window must unbind owned Surface"
        )
        XCTAssertEqual(wsHandle.detachCount, 0, "Workspace window close must NOT detach live session")
        XCTAssertEqual(wsHandle.closeRequestCount, 0, "Workspace window close must NOT terminate live process")
        XCTAssertEqual(wsSession.status, .connected)

        let wsSaveTask = try XCTUnwrap(wsWindow.closeCheckpointTask, "Closing Workspace window must launch checkpoint save task")
        await wsSaveTask.value
        XCTAssertNotEqual(wsSession.checkpointStatus.lastSavedAt, wsSavedBefore)
        let wsAfterReads = try await model.terminalCheckpointStore.all(for: login)
        let wsAfterCP = try XCTUnwrap(wsAfterReads.first { $0.checkpoint?.sessionID == wsSession.id }?.checkpoint)
        XCTAssertGreaterThan(wsAfterCP.streamOffset, wsInitialCP.streamOffset)
        XCTAssertGreaterThanOrEqual(wsAfterCP.streamOffset, wsExpectedOffset)

        await model.shutdown()
    }

    // MARK: - Helpers

    struct Harness {
        let model: AppModel
        let service: FakeConnectionService
        let stateDir: URL
        let suiteName: String
        let defaults: UserDefaults
    }

    func makeColdRestoreServers(tag: String) -> (ServerDefinition, ServerDefinition) {
        #if SSHMON_MAS
        let a = ServerDefinition(
            name: "fix2-\(tag)-a", host: "peer.local", username: "", usesSSHConfig: false,
            peerNodeID: "peer-fix2-\(tag)-a", isPeerSelfHost: true
        )
        let b = ServerDefinition(
            name: "fix2-\(tag)-b", host: "peer.local", username: "", usesSSHConfig: false,
            peerNodeID: "peer-fix2-\(tag)-b", isPeerSelfHost: true
        )
        return (a, b)
        #else
        let a = ServerDefinition(name: "fix2-\(tag)-a", host: "10.30.1.1", username: "ops", usesSSHConfig: false)
        let b = ServerDefinition(name: "fix2-\(tag)-b", host: "10.30.1.2", username: "ops", usesSSHConfig: false)
        return (a, b)
        #endif
    }

    func makeVisibleTestWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 120, y: 120, width: 480, height: 320),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        return window
    }

    func makeLoggedInStatus(
        servers: [ServerDefinition],
        accountUserID: String = "fix2-user",
        serverURL: String = "https://mesh.airtty.test",
        selfNodeID: String = "node-mac-01"
    ) -> MeshDaemonStatus {
        let peers: [MeshPeerRuntimeStatus] = servers.compactMap { srv in
            guard srv.isPeerSelfHost, let pid = srv.peerNodeID, !pid.isEmpty, pid != selfNodeID else { return nil }
            return MeshPeerRuntimeStatus(node: MeshNodeInfo(id: pid, name: srv.name, online: true, allowHostMetrics: true, allowHostPTY: true))
        }
        return MeshDaemonStatus(
            running: true,
            activePTYCount: 0,
            loggedIn: true,
            serverUrl: serverURL,
            signalConnected: true,
            selfNodeId: selfNodeID,
            selfPublicKey: "ed25519-pub-\(selfNodeID)",
            user: MeshUserInfo(id: accountUserID, username: "alice"),
            peers: peers
        )
    }

    func makeHarness(
        servers: [ServerDefinition],
        service: FakeConnectionService? = nil,
        sharedStateDir: URL? = nil,
        loggedIn: Bool = true,
        closeConfirmation: MacTerminalCloseConfirmation = MacTerminalCloseConfirmation(),
        checkpointStore: TerminalCheckpointStore? = nil
    ) throws -> Harness {
        let suiteName = "com.airtty.tests.fix2.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        let stateDir = sharedStateDir ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-fix2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        let connService = service ?? FakeConnectionService(defaultRoute: testRoute)
        let meshCtrl = MeshDaemonController(
            isDemo: false,
            autoLaunchDaemon: false,
            customSocketPath: stateDir.appendingPathComponent("ctrl.sock").path,
            customStateDirectory: stateDir,
            defaults: defaults
        )
        if loggedIn {
            meshCtrl.applyStatus(makeLoggedInStatus(servers: servers))
        } else {
            meshCtrl.applyStatus(MeshDaemonStatus(running: true, loggedIn: false, serverUrl: "", signalConnected: false, selfNodeId: "", user: nil))
        }
        let model = AppModel(
            isDemo: false,
            sharedDirectory: stateDir.appendingPathComponent("shared", isDirectory: true),
            autoLaunchMeshDaemon: false,
            customDefaults: defaults,
            customMeshController: meshCtrl,
            initialServers: servers,
            connectionService: connService,
            terminalCloseConfirmation: closeConfirmation,
            terminalCheckpointStore: checkpointStore
        )
        return Harness(model: model, service: connService, stateDir: stateDir, suiteName: suiteName, defaults: defaults)
    }

    func cleanupHarness(_ harness: Harness) {
        harness.defaults.removePersistentDomain(forName: harness.suiteName)
        if FileManager.default.fileExists(atPath: harness.stateDir.path) {
            do { try FileManager.default.removeItem(at: harness.stateDir) } catch {
                XCTFail("Failed to remove temp state dir: \(error)")
            }
        }
    }

    func insertLivePTY(ptyID: String, serverID: UUID, into service: FakeConnectionService) async {
        let opener = AirTTYPTYSessionInfo.Opener(kind: .thisDevice, deviceName: "Mac", shareID: nil, shareLabel: nil, shareExpiresAt: nil)
        await service.fakePTYSessions.insert(AirTTYPTYSessionInfo(
            ptySessionID: ptyID, shellGeneration: 1, name: "shell", nameIsDefault: true,
            opener: opener, route: testRoute, serverID: serverID.uuidString,
            labels: nil, attachments: [], cols: 80, rows: 24,
            baseOffset: 0, currentOffset: 100, exited: false, exitCode: nil,
            createdAt: Date(), lastActivityAt: Date(), detachedAt: Date()
        ))
    }
}
