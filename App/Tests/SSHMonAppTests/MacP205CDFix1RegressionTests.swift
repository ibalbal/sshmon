import AppKit
import Foundation
import SSHMonTestSupport
import SwiftTerm
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

/// P2-05C-D Rework 1 (fix1) RED → GREEN regression suite covering items A–E:
/// - A: Process termination requires explicit user confirmation via `MacTerminalCloseConfirmation`;
///      `stop()` / `stopSinglePane()` only detach; invisible/nil windows never terminate live processes;
///      key/main fallback window presents the confirmation sheet cleanly.
/// - B: Secondary Workbench window Diff / SourceControl / CI / AIOps Bot actions target only the
///      initiating window's `WorkbenchState`, never the primary window's active session.
/// - C: Retrying failed checkpoint removal targets only the failed split pane's own `TerminalSessionCore`,
///      leaving sibling split panes and their checkpoints intact.
/// - D: Cold restore triggered by verified-account activation in `observeMeshStatus` (once per activation),
///      multi-window save/restore round trip (primary Workbench, secondary Workbench, Workspace),
///      and cross-server split cold restore through the shared `crossServerSessionFactory`.
/// - E: Unreferenced live PTYs (detached or foreign) are never auto-reattached as orphan tabs.
@MainActor
final class MacP205CDFix1RegressionTests: XCTestCase {
    let testRoute = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 6, observedAt: Date())

    // MARK: - Item A: Confirmation Required For Termination, Detach-Only Teardown & Invisible-Window Guard

    func testA_UnconfirmedTeardownAndInvisibleWindowNeverTerminateLiveProcess() async throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "confirm-guard", host: "10.20.0.1", username: "ops", usesSSHConfig: false)

        var presentedAlerts: [NSAlert] = []
        var nextAlertResponse: NSApplication.ModalResponse = .alertSecondButtonReturn // Cancel by default
        var fallbackWindow: NSWindow?
        let confirmation = MacTerminalCloseConfirmation(
            presentSheet: { alert, _, completion in
                presentedAlerts.append(alert)
                completion(nextAlertResponse)
            },
            fallbackWindowProvider: { fallbackWindow }
        )

        let harness = try makeHarness(servers: [server], closeConfirmation: confirmation)
        defer { cleanupHarness(harness) }
        let model = harness.model
        let service = harness.service

        // A1. `stopSinglePane()` / `stop()` must detach without terminating the hosted process.
        let tabStop = try XCTUnwrap(model.createAdditionalTerminalSession(for: server.id))
        tabStop.shellIntegrationAutoInject = false
        let handleStop = try await openAirTTYTestTerminal(tabStop, using: service, route: testRoute)
        tabStop.stopSinglePane()
        try await waitForAirTTYTerminalState("stopSinglePane detaches") {
            tabStop.currentAttachmentIdentity == nil
        }
        XCTAssertEqual(handleStop.detachCount, 1, "stopSinglePane() must detach the active attachment")
        XCTAssertEqual(handleStop.closeRequestCount, 0, "stopSinglePane() must detach, never terminate host process")
        XCTAssertFalse(handleStop.isClosed, "stopSinglePane() must leave host process alive")

        // A2. `requestCloseRemoteTab` with nil / invisible window (and no visible fallback) must NOT terminate a live process.
        let tabInvisible = try XCTUnwrap(model.createAdditionalTerminalSession(for: server.id))
        tabInvisible.shellIntegrationAutoInject = false
        let handleInvisible = try await openAirTTYTestTerminal(tabInvisible, using: service, route: testRoute)
        let hiddenWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: true
        )
        XCTAssertFalse(hiddenWindow.isVisible)
        model.requestCloseRemoteTab(tabInvisible.id, in: hiddenWindow)
        XCTAssertTrue(presentedAlerts.isEmpty, "Invisible window must not present alert")
        XCTAssertEqual(handleInvisible.closeRequestCount, 0, "Invisible window must not skip confirmation to terminate tab")
        XCTAssertFalse(handleInvisible.isClosed)
        XCTAssertNotNil(model.session(byTabID: tabInvisible.id))

        // A3. `requestCloseSplitPane` with no visible window must NOT terminate a live split pane.
        let splitPane = try XCTUnwrap(tabInvisible.splitRight())
        splitPane.shellIntegrationAutoInject = false
        let handleSplit = try await nextAirTTYTestEvent(service.openedPTYHandles, "live split PTY")
        await service.emitRouteUpdate(testRoute, forSession: handleSplit.sessionID)
        await service.emitStateUpdate(.connected, forSession: handleSplit.sessionID)
        try await waitForAirTTYTerminalState("split connected") {
            splitPane.status == .connected && splitPane.currentAttachmentIdentity != nil
        }
        tabInvisible.requestCloseSplitPane(splitPane.id)
        XCTAssertTrue(presentedAlerts.isEmpty)
        XCTAssertEqual(handleSplit.closeRequestCount, 0, "Invisible window must not skip confirmation to terminate split pane")
        XCTAssertFalse(handleSplit.isClosed)
        XCTAssertTrue(tabInvisible.splitContainer.contains(splitPane.id))

        // A4. With a visible fallback window, Cancel keeps the split pane alive; Confirm produces
        // `MacConfirmedTermination` and terminates ONLY that split pane.
        let visibleWindow = makeVisibleTestWindow()
        defer { visibleWindow.close() }
        fallbackWindow = visibleWindow

        nextAlertResponse = .alertSecondButtonReturn // Cancel
        tabInvisible.requestCloseSplitPane(splitPane.id)
        XCTAssertEqual(presentedAlerts.count, 1)
        XCTAssertTrue(presentedAlerts[0].buttons[0].hasDestructiveAction)
        XCTAssertEqual(presentedAlerts[0].buttons[0].keyEquivalent, "")
        XCTAssertEqual(presentedAlerts[0].buttons[1].keyEquivalent, "\u{1b}")
        XCTAssertEqual(handleSplit.closeRequestCount, 0, "Cancelling alert must not terminate split pane")
        XCTAssertTrue(tabInvisible.splitContainer.contains(splitPane.id))

        nextAlertResponse = .alertFirstButtonReturn // Confirm destructive close
        tabInvisible.requestCloseSplitPane(splitPane.id)
        try await waitForAirTTYTerminalState("confirmed split close settles") {
            !tabInvisible.splitContainer.contains(splitPane.id)
        }
        XCTAssertEqual(presentedAlerts.count, 2)
        XCTAssertEqual(handleSplit.closeRequestCount, 1)
        XCTAssertEqual(handleInvisible.closeRequestCount, 0, "Sibling pane must stay untouched")

        await model.shutdown()
    }

    // MARK: - Item B: Secondary Workbench Window Diff / CI / AIOps Deliver Only To Secondary Session

    func testB_SecondaryWorkbenchWindowDiffAndCIDeliverOnlyToSecondarySession() async throws {
        _ = NSApplication.shared
        let serverMain = ServerDefinition(name: "win-main", host: "10.20.0.10", username: "dev", usesSSHConfig: false)
        let serverSecondary = ServerDefinition(name: "win-secondary", host: "10.20.0.11", username: "dev", usesSSHConfig: false)
        let harness = try makeHarness(servers: [serverMain, serverSecondary])
        defer { cleanupHarness(harness) }
        let model = harness.model
        let service = harness.service

        let mainSession = try XCTUnwrap(model.createAdditionalTerminalSession(for: serverMain.id))
        let secondarySession = try XCTUnwrap(model.createAdditionalTerminalSession(for: serverSecondary.id))
        mainSession.shellIntegrationAutoInject = false
        secondarySession.shellIntegrationAutoInject = false
        let mainPTY = try await openAirTTYTestTerminal(mainSession, using: service, route: testRoute)
        let secondaryPTY = try await openAirTTYTestTerminal(secondarySession, using: service, route: testRoute)

        mainPTY.emitOutput("\u{1b}[?2004h")
        secondaryPTY.emitOutput("\u{1b}[?2004h")
        try await waitForAirTTYTerminalState("bracketed paste ready") {
            mainSession.core?.state.modes.bracketedPasteMode == true
                && secondarySession.core?.state.modes.bracketedPasteMode == true
        }

        // Open primary Workbench selecting mainSession, and secondary Workbench selecting secondarySession.
        let primaryWin = model.workbenchRouter.ensureWindow(selecting: serverMain.id, focus: false)
        primaryWin.state.selectedNodeID = serverMain.id
        primaryWin.state.selectedSessionID = mainSession.id
        primaryWin.window.contentView?.layoutSubtreeIfNeeded()
        let secondaryWin = model.createAdditionalWorkbenchWindow(selecting: serverSecondary.id, focus: false)
        secondaryWin.state.selectedNodeID = serverSecondary.id
        secondaryWin.state.selectedSessionID = secondarySession.id
        secondaryWin.window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertFalse(secondaryWin.state === primaryWin.state)

        // Direct target capture must isolate primary vs secondary window states.
        XCTAssertEqual(
            model.captureActiveWorkbenchWriteTarget(in: primaryWin.state, window: primaryWin.window)?.sessionID,
            mainSession.id
        )
        XCTAssertEqual(
            model.captureActiveWorkbenchWriteTarget(in: secondaryWin.state, window: secondaryWin.window)?.sessionID,
            secondarySession.id
        )

        // 1. Diff review notes submitted from secondary window land ONLY on secondarySession.
        let (secWrites, secReceipt) = AsyncStream<Data>.makeStream()
        defer { secReceipt.finish() }
        secondaryPTY.setWriteAction { secReceipt.yield($0) }

        let diffStore = model.diffReviewPanel(for: secondaryWin.state)
        diffStore.configure(repoPath: "/tmp/airtty-sec-diff", workspaceID: "ws-sec-diff")
        diffStore.beginComment(at: DiffCommentAnchor(filePath: "Main.swift", side: .new, line: 42, anchorText: "return value"))
        let added = await diffStore.submitComment(body: "Fix secondary window target")
        XCTAssertTrue(added)

        let diffTarget = try XCTUnwrap(diffStore.captureActiveWriteTarget?())
        XCTAssertEqual(diffTarget.sessionID, secondarySession.id)
        let delivered = await diffStore.sendOpenNotesToAgent(boundTarget: diffTarget)
        XCTAssertTrue(delivered)
        let diffPayload = try await nextAirTTYTestEvent(secWrites, "secondary session receives Diff note", timeout: .seconds(2))
        XCTAssertTrue(String(decoding: diffPayload, as: UTF8.self).contains("Fix secondary window target"))
        XCTAssertTrue(mainPTY.writtenData.isEmpty, "Primary window session must NOT receive Diff notes submitted from secondary window")

        // 2. SourceControl / CI Checks store for secondary window also captures ONLY secondarySession.
        let scStore = model.sourceControlPanel(for: secondaryWin.state)
        let ciTarget = try XCTUnwrap(scStore.captureActiveWriteTarget?())
        XCTAssertEqual(ciTarget.sessionID, secondarySession.id)
        let ciOutcome = await model.deliverTextToBoundWorkbenchTerminal("ci-fix-secondary", target: ciTarget)
        guard case .written = ciOutcome else {
            return XCTFail("Expected .written for secondary window CI prompt, got \(ciOutcome)")
        }
        let ciPayload = try await nextAirTTYTestEvent(secWrites, "secondary session receives CI prompt", timeout: .seconds(2))
        XCTAssertTrue(String(decoding: ciPayload, as: UTF8.self).contains("ci-fix-secondary"))
        XCTAssertTrue(mainPTY.writtenData.isEmpty, "Primary window session must NOT receive CI prompt from secondary window")

        // 3. AIOps Bot / Orchestration store for secondary window binds fix approval strictly to secondarySession.
        let orchStore = model.orchestrationPanel(for: secondaryWin.state)
        let card = AIOpsDiagnosticCard(
            id: "card-sec-1",
            incidentId: "inc-sec-1",
            nodeId: "win-secondary",
            metricKind: "cpu",
            summaryRedacted: "High load",
            confidence: 0.9,
            createdAtUnixMs: 1_700_000_000_000
        )
        let fix = AIOpsFixSuggestion(command: "uptime")
        orchStore.requestFixCommandApproval(card: card, suggestion: fix)
        XCTAssertEqual(orchStore.pendingFixApproval?.boundWriteTarget?.sessionID, secondarySession.id)

        await model.shutdown()
    }

    // MARK: - Item C: Retry Forget On Failed Split Pane Preserves Sibling Pane History

    func testC_RetryForgetOnFailedSplitPanePreservesSiblingPaneHistory() async throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "retry-split", host: "10.20.0.20", username: "ops", usesSSHConfig: false)
        final class FailOnceForTargetFile: @unchecked Sendable {
            private let lock = NSLock()
            private var targetFileName: String?
            private var remainingFailures = 0

            func arm(sessionID: UUID) {
                lock.withLock {
                    targetFileName = "\(sessionID.uuidString).checkpoint"
                    remainingFailures = 1
                }
            }

            func shouldFail(url: URL) -> Bool {
                lock.withLock {
                    guard remainingFailures > 0, url.lastPathComponent == targetFileName else { return false }
                    remainingFailures -= 1
                    return true
                }
            }
        }
        let failGate = FailOnceForTargetFile()
        let stateDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-fix1-retry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        let cpDir = stateDir.appendingPathComponent("checkpoints", isDirectory: true)

        let customStore = TerminalCheckpointStore(
            directory: cpDir,
            removeFile: { url in
                if failGate.shouldFail(url: url) { throw CocoaError(.fileWriteNoPermission) }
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

        handleA.emitOutput("PANE-A-KEEP-HISTORY\r\n")
        handleB.emitOutput("PANE-B-DELETE-TARGET\r\n")
        _ = try await waitForAirTTYTerminalOutput(paneA, containing: "PANE-A-KEEP-HISTORY")
        _ = try await waitForAirTTYTerminalOutput(paneB, containing: "PANE-B-DELETE-TARGET")
        await paneA.core?.saveCheckpoint()
        await paneB.core?.saveCheckpoint()

        let cpA = cpDir.appendingPathComponent("\(paneA.id.uuidString).checkpoint")
        let cpB = cpDir.appendingPathComponent("\(paneB.id.uuidString).checkpoint")
        XCTAssertTrue(FileManager.default.fileExists(atPath: cpA.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: cpB.path))

        // Arm single failure for pane B's checkpoint removal, then close ONLY pane B with confirmation.
        failGate.arm(sessionID: paneB.id)
        paneA.requestCloseSplitPane(paneB.id, in: visibleWindow)
        try await waitForAirTTYTerminalState("pane B removalFailed surfaced") {
            paneB.lastLifecycleNotice == .removalFailed(hostExitConfirmed: true)
        }
        XCTAssertEqual(handleB.closeRequestCount, 1)
        XCTAssertTrue(paneA.splitContainer.contains(paneB.id), "Pane B stays visible for retry until checkpoint delete succeeds")
        XCTAssertTrue(FileManager.default.fileExists(atPath: cpA.path), "Pane A checkpoint must remain intact")
        XCTAssertNotNil(paneB.onRetryForgetRequested, "Companion split pane must wire its own per-pane onRetryForgetRequested")

        // Click retry on pane B -> ONLY pane B's Core retries forget(.historyOnly); pane A's history stays intact!
        paneB.onRetryForgetRequested?()
        try await waitForAirTTYTerminalState("pane B settled and removed after retry") {
            !paneA.splitContainer.contains(paneB.id)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: cpB.path), "Pane B checkpoint must be deleted after retry")
        XCTAssertEqual(handleB.closeRequestCount, 1, "Retry must NOT re-send host close to pane B")
        XCTAssertTrue(FileManager.default.fileExists(atPath: cpA.path), "Pane A checkpoint MUST still exist on disk after pane B retry")
        XCTAssertEqual(paneA.status, .connected, "Pane A must remain connected and unaffected")
        XCTAssertNotNil(model.session(byTabID: paneA.id))
        let login = try XCTUnwrap(model.trustedIdentityProvider.activeLogin)
        let remainingCheckpoints = try await customStore.all(for: login)
        XCTAssertTrue(remainingCheckpoints.contains { $0.checkpoint?.sessionID == paneA.id }, "Pane A history must remain readable")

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
        accountUserID: String = "fix1-user",
        serverURL: String = "https://mesh.airtty.test",
        selfNodeID: String = "node-mac-01",
        activePTYCount: Int = 0
    ) -> MeshDaemonStatus {
        let peerStatuses: [MeshPeerRuntimeStatus] = servers.compactMap { srv in
            guard srv.isPeerSelfHost, let pid = srv.peerNodeID, !pid.isEmpty, pid != selfNodeID else { return nil }
            return MeshPeerRuntimeStatus(node: MeshNodeInfo(id: pid, name: srv.name, online: true, allowHostMetrics: true, allowHostPTY: true))
        }
        return MeshDaemonStatus(
            running: true,
            activePTYCount: activePTYCount,
            loggedIn: true,
            serverUrl: serverURL,
            signalConnected: true,
            selfNodeId: selfNodeID,
            selfPublicKey: "ed25519-pub-\(selfNodeID)",
            user: MeshUserInfo(id: accountUserID, username: "alice"),
            peers: peerStatuses
        )
    }

    func makeLoggedInMeshController(
        stateDir: URL,
        defaults: UserDefaults,
        servers: [ServerDefinition],
        loggedIn: Bool = true
    ) -> MeshDaemonController {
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
        return meshCtrl
    }

    func makeHarness(
        servers: [ServerDefinition],
        service: FakeConnectionService? = nil,
        sharedStateDir: URL? = nil,
        loggedIn: Bool = true,
        closeConfirmation: MacTerminalCloseConfirmation = MacTerminalCloseConfirmation(),
        checkpointStore: TerminalCheckpointStore? = nil
    ) throws -> Harness {
        let suiteName = "com.airtty.tests.fix1.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        let stateDir = sharedStateDir ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-fix1-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        let connService = service ?? FakeConnectionService(defaultRoute: testRoute)
        let meshCtrl = makeLoggedInMeshController(stateDir: stateDir, defaults: defaults, servers: servers, loggedIn: loggedIn)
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
