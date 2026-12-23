import AppKit
import Foundation
import SSHMonTestSupport
import SwiftTerm
import SwiftUI
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

/// P2-05C-D fix4 RED -> GREEN regression suite:
/// 1. Under production wiring (`diffReviewPanel(for:)` / `sourceControlPanel(for:)`), the Diff
///    and CI Checks send buttons are enabled and deliver strictly to the displayed terminal;
///    when no terminal is displayed, the buttons remain enabled and clicking reports
///    "没有可投递的终端。" in place.
/// 2. Clicking Diff / Checks binds `TerminalWriteTarget` synchronously BEFORE the async `Task`
///    executes: switching stage before the `Task` runs still delivers to the clicked terminal,
///    and if the clicked terminal changes/invalidates before the `Task` runs, delivery is
///    rejected without leaking to the newly displayed terminal.
/// 3. Opening a normal remote terminal via `WorkbenchCommandRouter` (and sibling standalone
///    session lookups) when a host only has Bot-owned sessions creates a fresh standalone
///    session so the stage is never `.empty`.
@MainActor
final class MacP205CDFix4RegressionTests: XCTestCase {
    private let testRoute = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 6, observedAt: Date())

    // MARK: - 1. Production-Wired Diff & Checks Send Buttons Enabled & Deliver To Displayed Terminal

    func test1_ProductionWiredDiffAndChecksButtonsAreEnabledAndDeliverToDisplayedTerminal() async throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "fix4-prod", host: "10.32.0.1", username: "dev", usesSSHConfig: false)
        let harness = try makeHarness(servers: [server])
        defer { cleanupHarness(harness) }
        let model = harness.model
        let service = harness.service

        let sessionA = try XCTUnwrap(model.createAdditionalTerminalSession(for: server.id))
        sessionA.shellIntegrationAutoInject = false
        let ptyA = try await openAirTTYTestTerminal(sessionA, using: service, route: testRoute)
        ptyA.emitOutput("\u{1b}[?2004h")
        try await waitForAirTTYTerminalState("sessionA bracketed paste ready") {
            sessionA.core?.state.modes.bracketedPasteMode == true
        }

        let controller = model.workbenchRouter.ensureWindow(selecting: server.id, focus: false)
        defer { controller.detachAndClose() }
        controller.state.selectedNodeID = server.id
        controller.state.selectedSessionID = sessionA.id
        controller.window.contentView?.layoutSubtreeIfNeeded()

        // Unwired store disables Diff send button.
        let unwiredDiff = DiffReviewStore(diffLoader: { _ in DiffReviewLoadResult(document: .empty, truncated: false) }).makePanel()
        unwiredDiff.configure(repoPath: "/tmp/airtty-fix4-unwired", workspaceID: "ws-unwired")
        unwiredDiff.beginComment(at: DiffCommentAnchor(filePath: "U.swift", side: .new, line: 1, anchorText: "x"))
        let addedUnwired = await unwiredDiff.submitComment(body: "unwired")
        XCTAssertTrue(addedUnwired)
        XCTAssertFalse(DiffReviewView(store: unwiredDiff).canSendOpenNotes)

        // Production-wired DiffReviewPanelState enables button and delivers to displayed terminal.
        let diffStore = model.diffReviewPanel(for: controller.state)
        diffStore.configure(repoPath: "/tmp/airtty-fix4-diff", workspaceID: "ws-fix4-diff")
        diffStore.beginComment(at: DiffCommentAnchor(
            filePath: "Sources/Main.swift", side: .new, line: 10, anchorText: "let value = 1"
        ))
        let added = await diffStore.submitComment(body: "Deliver via production Diff send button")
        XCTAssertTrue(added)

        let diffView = DiffReviewView(store: diffStore)
        let diffHost = NSHostingView(rootView: diffView)
        diffHost.frame = NSRect(x: 0, y: 0, width: 640, height: 420)
        diffHost.layoutSubtreeIfNeeded()
        XCTAssertTrue(diffView.canSendOpenNotes, "Production-wired Diff send button must be enabled")

        let (writesA, receiptA) = AsyncStream<Data>.makeStream()
        defer { receiptA.finish() }
        ptyA.setWriteAction { receiptA.yield($0) }

        diffView.sendOpenNotesFromButton()
        let diffBytes = try await nextAirTTYTestEvent(writesA, "sessionA receives Diff note", timeout: .seconds(2))
        XCTAssertTrue(String(decoding: diffBytes, as: UTF8.self).contains("Deliver via production Diff send button"))
        try await waitForAirTTYTerminalState("Diff comment marked sentToAgent") {
            diffStore.comments.first?.status == .sentToAgent && !diffStore.isSendingNotes
        }

        // Empty stage: Diff send button stays enabled; clicking reports "没有可投递的终端。" in place.
        controller.state.selectedSessionID = nil
        controller.window.contentView?.layoutSubtreeIfNeeded()
        diffStore.beginComment(at: DiffCommentAnchor(
            filePath: "Sources/Main.swift", side: .new, line: 14, anchorText: "return value"
        ))
        let addedEmpty = await diffStore.submitComment(body: "Report missing terminal on click")
        XCTAssertTrue(addedEmpty)
        XCTAssertTrue(diffView.canSendOpenNotes, "Diff button must NOT pre-disable when no terminal is displayed")
        diffView.sendOpenNotesFromButton()
        XCTAssertEqual(diffStore.lastError, "没有可投递的终端。")
        XCTAssertEqual(diffStore.comments.last?.status, .open)

        // Production-wired Checks store: button enabled, delivers to displayed terminal, stays enabled on empty stage.
        controller.state.selectedSessionID = sessionA.id
        controller.window.contentView?.layoutSubtreeIfNeeded()
        let prodSCStore = model.sourceControlPanel(for: controller.state)
        XCTAssertTrue(prodSCStore.hasTerminalDeliveryWiring)

        let checksStore = makeProductionWiredChecksStore(model: model, state: controller.state)
        checksStore.configure(repoPath: "/tmp/airtty-fix4-checks")
        await checksStore.refreshChecks()
        XCTAssertEqual(checksStore.failingChecks.count, 1)

        let checksView = ChecksPanelView(store: checksStore)
        let checksHost = NSHostingView(rootView: checksView)
        checksHost.frame = NSRect(x: 0, y: 0, width: 420, height: 320)
        checksHost.layoutSubtreeIfNeeded()
        XCTAssertTrue(checksView.canSendFailingChecks, "Production-wired Checks button must be enabled")

        checksView.sendFailingChecksFromButton()
        let checksBytes = try await nextAirTTYTestEvent(writesA, "sessionA receives Checks prompt", timeout: .seconds(2))
        XCTAssertTrue(String(decoding: checksBytes, as: UTF8.self).contains("macOS Unit Tests"))
        try await waitForAirTTYTerminalState("Checks send settled") { !checksStore.isSendingChecksPrompt }

        controller.state.selectedSessionID = nil
        controller.window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(checksView.canSendFailingChecks, "Checks button must NOT pre-disable when stage is empty")
        checksView.sendFailingChecksFromButton()
        XCTAssertEqual(checksStore.lastError, "没有可投递的终端。")

        await model.shutdown()
    }

    // MARK: - 2. Click Synchronously Binds Target Before Task Runs

    func test2_DiffAndChecksClickBindTargetSynchronouslyBeforeStageSwitchOrTargetInvalidation() async throws {
        _ = NSApplication.shared
        let serverA = ServerDefinition(name: "fix4-a", host: "10.32.0.10", username: "dev", usesSSHConfig: false)
        let serverB = ServerDefinition(name: "fix4-b", host: "10.32.0.11", username: "dev", usesSSHConfig: false)
        let harness = try makeHarness(servers: [serverA, serverB])
        defer { cleanupHarness(harness) }
        let model = harness.model
        let service = harness.service

        let sessionA = try XCTUnwrap(model.createAdditionalTerminalSession(for: serverA.id))
        let sessionB = try XCTUnwrap(model.createAdditionalTerminalSession(for: serverB.id))
        sessionA.shellIntegrationAutoInject = false
        sessionB.shellIntegrationAutoInject = false
        let ptyA = try await openAirTTYTestTerminal(sessionA, using: service, route: testRoute)
        let ptyB = try await openAirTTYTestTerminal(sessionB, using: service, route: testRoute)
        ptyA.emitOutput("\u{1b}[?2004h")
        ptyB.emitOutput("\u{1b}[?2004h")
        try await waitForAirTTYTerminalState("A and B bracketed paste ready") {
            sessionA.core?.state.modes.bracketedPasteMode == true
                && sessionB.core?.state.modes.bracketedPasteMode == true
        }

        let controller = model.workbenchRouter.ensureWindow(selecting: serverA.id, focus: false)
        defer { controller.detachAndClose() }
        controller.state.selectedNodeID = serverA.id
        controller.state.selectedSessionID = sessionA.id
        controller.window.contentView?.layoutSubtreeIfNeeded()

        let diffStore = model.diffReviewPanel(for: controller.state)
        diffStore.configure(repoPath: "/tmp/airtty-fix4-race", workspaceID: "ws-fix4-race")
        diffStore.beginComment(at: DiffCommentAnchor(
            filePath: "Sources/Race.swift", side: .new, line: 5, anchorText: "let x = 1"
        ))
        let added1 = await diffStore.submitComment(body: "Note captured on A before stage switch")
        XCTAssertTrue(added1)

        let diffView = DiffReviewView(store: diffStore)
        XCTAssertTrue(diffView.canSendOpenNotes)

        let (writesA, receiptA) = AsyncStream<Data>.makeStream()
        defer { receiptA.finish() }
        ptyA.setWriteAction { receiptA.yield($0) }

        // 2A (Diff): Click while A is shown, then SYNCHRONOUSLY switch stage A -> B before Task executes.
        diffView.sendOpenNotesFromButton()
        controller.state.selectedNodeID = serverB.id
        controller.state.selectedSessionID = sessionB.id
        controller.window.contentView?.layoutSubtreeIfNeeded()

        let receivedOnA = try await nextAirTTYTestEvent(writesA, "sessionA receives synchronously bound Diff note", timeout: .seconds(2))
        XCTAssertTrue(String(decoding: receivedOnA, as: UTF8.self).contains("Note captured on A before stage switch"))
        try await waitForAirTTYTerminalState("first note settled on A") {
            diffStore.comments.first?.status == .sentToAgent && !diffStore.isSendingNotes
        }
        XCTAssertTrue(ptyB.writtenData.isEmpty, "Newly switched terminal B must receive ZERO bytes")

        // 2B (Checks): Switch to A, click Checks button, synchronously switch stage A -> B before Task executes.
        controller.state.selectedNodeID = serverA.id
        controller.state.selectedSessionID = sessionA.id
        controller.window.contentView?.layoutSubtreeIfNeeded()

        let checksStore = makeProductionWiredChecksStore(model: model, state: controller.state)
        checksStore.configure(repoPath: "/tmp/airtty-fix4-checks-race")
        await checksStore.refreshChecks()
        let checksView = ChecksPanelView(store: checksStore)
        XCTAssertTrue(checksView.canSendFailingChecks)

        checksView.sendFailingChecksFromButton()
        controller.state.selectedNodeID = serverB.id
        controller.state.selectedSessionID = sessionB.id
        controller.window.contentView?.layoutSubtreeIfNeeded()

        let checksOnA = try await nextAirTTYTestEvent(writesA, "sessionA receives synchronously bound Checks prompt", timeout: .seconds(2))
        XCTAssertTrue(String(decoding: checksOnA, as: UTF8.self).contains("macOS Unit Tests"))
        try await waitForAirTTYTerminalState("Checks settled on A") { !checksStore.isSendingChecksPrompt }
        XCTAssertTrue(ptyB.writtenData.isEmpty, "Terminal B must receive ZERO bytes from Checks click bound to A")

        // 2C (Diff + Checks): Return to A, click button, then SYNCHRONOUSLY invalidate A and switch to B
        // BEFORE the queued Task runs -> MUST reject with "会话已变化，未执行。" and NOT deliver to B!
        controller.state.selectedNodeID = serverA.id
        controller.state.selectedSessionID = sessionA.id
        controller.window.contentView?.layoutSubtreeIfNeeded()

        diffStore.beginComment(at: DiffCommentAnchor(
            filePath: "Sources/Race.swift", side: .new, line: 9, anchorText: "let y = 2"
        ))
        let added2 = await diffStore.submitComment(body: "Must reject when A invalidates before Task runs")
        XCTAssertTrue(added2)

        let writesABeforeInvalidation = ptyA.writtenData.count
        diffView.sendOpenNotesFromButton()
        checksView.sendFailingChecksFromButton()
        sessionA.revokeRenderAccessAndUnbind()
        controller.state.selectedNodeID = serverB.id
        controller.state.selectedSessionID = sessionB.id
        controller.window.contentView?.layoutSubtreeIfNeeded()

        try await waitForAirTTYTerminalState("stale Diff and Checks deliveries both rejected") {
            diffStore.lastError == "会话已变化，未执行。"
                && !diffStore.isSendingNotes
                && checksStore.lastError == "会话已变化，未执行。"
                && !checksStore.isSendingChecksPrompt
        }
        XCTAssertEqual(ptyA.writtenData.count, writesABeforeInvalidation, "Invalidated sessionA must receive no new bytes")
        XCTAssertTrue(ptyB.writtenData.isEmpty, "Switched-to sessionB must receive ZERO bytes when clicked target changed")
        XCTAssertEqual(diffStore.comments.last?.status, .open, "Rejected note must stay .open")

        await model.shutdown()
    }

    // MARK: - 3. Opening Remote Terminal When Host Only Has Bot-Owned Sessions Creates Standalone

    func test3_OpeningRemoteTerminalWhenOnlyBotOwnedSessionExistsCreatesStandaloneAndStageIsNotEmpty() async throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "fix4-bot-only", host: "10.32.0.20", username: "ops", usesSSHConfig: false)
        let serverWorkspace = ServerDefinition(name: "fix4-ws-bot-only", host: "10.32.0.21", username: "ops", usesSSHConfig: false)
        let harness = try makeHarness(servers: [server, serverWorkspace])
        defer { cleanupHarness(harness) }
        let model = harness.model

        let botSession = try XCTUnwrap(model.createAdditionalTerminalSession(for: server.id))
        let bot = model.workbenchBotStore.createBot(
            name: "RemoteBot",
            goal: "",
            primaryNodeID: server.id,
            workingDirectory: "~",
            engine: "claude",
            initialSessionID: botSession.id
        )
        XCTAssertTrue(model.workbenchBotStore.ownedSessionIDs.contains(botSession.id))
        XCTAssertEqual(model.sessions(for: server.id).map(\.id), [botSession.id])

        // Open a normal remote terminal via WorkbenchCommandRouter (createNewTab == false).
        let controller = try XCTUnwrap(
            model.workbenchRouter.openTerminal(for: server.id, createNewTab: false, focus: false)
        )
        defer { controller.detachAndClose() }

        XCTAssertNil(controller.state.selectedBotID)
        XCTAssertEqual(controller.state.selectedNodeID, server.id)
        let standaloneID = try XCTUnwrap(controller.state.selectedSessionID)
        XCTAssertNotEqual(standaloneID, botSession.id, "Opening a normal remote terminal must NEVER reuse a Bot-owned session")
        XCTAssertEqual(model.sessions(for: server.id).count, 2, "Must create a new standalone session for the host")
        XCTAssertTrue(
            WorkbenchStageResolution.isStandaloneSession(
                standaloneID,
                botOwnedSessionIDs: model.workbenchBotStore.ownedSessionIDs
            )
        )
        XCTAssertEqual(
            model.resolveWorkbenchStage(in: controller.state),
            .remoteTerminal(tabID: standaloneID, paneID: standaloneID),
            "Workbench stage must resolve to the newly created standalone remote terminal, never .empty"
        )

        // Even after a second Bot session is attached to the same host (updating activeTerminalByHost),
        // opening a normal terminal reuses the standalone session rather than a Bot session or spawning a duplicate.
        let botSession2 = try XCTUnwrap(model.createAdditionalTerminalSession(for: server.id))
        model.workbenchBotStore.attachNode(server.id, sessionID: botSession2.id, to: bot.id)
        let controllerReused = try XCTUnwrap(
            model.workbenchRouter.openTerminal(for: server.id, in: controller, createNewTab: false, focus: false)
        )
        XCTAssertEqual(controllerReused.state.selectedSessionID, standaloneID)
        XCTAssertEqual(model.sessions(for: server.id).count, 3)
        XCTAssertEqual(
            model.resolveWorkbenchStage(in: controllerReused.state),
            .remoteTerminal(tabID: standaloneID, paneID: standaloneID)
        )

        // Sibling standalone display callers (`existingTerminalSession`, `prepareSharedTerminal`,
        // `obtainTerminalSessionForWorkspace`) enforce the same predicate.
        let wsBotSession = try XCTUnwrap(model.createAdditionalTerminalSession(for: serverWorkspace.id))
        _ = model.workbenchBotStore.createBot(
            name: "WorkspaceHostBot",
            goal: "",
            primaryNodeID: serverWorkspace.id,
            workingDirectory: "~",
            engine: "claude",
            initialSessionID: wsBotSession.id
        )
        XCTAssertNil(
            model.existingTerminalSession(for: serverWorkspace.id),
            "existingTerminalSession(for:) must exclude Bot-owned sessions"
        )
        let wsController = WorkspaceWindowController(model: model, initialHostID: serverWorkspace.id)
        defer { wsController.detachAndCloseWindow() }
        let wsStandalone = try XCTUnwrap(
            model.obtainTerminalSessionForWorkspace(hostID: serverWorkspace.id, in: wsController)
        )
        XCTAssertNotEqual(wsStandalone.id, wsBotSession.id)
        XCTAssertTrue(
            WorkbenchStageResolution.isStandaloneSession(
                wsStandalone.id,
                botOwnedSessionIDs: model.workbenchBotStore.ownedSessionIDs
            )
        )
        let prepared = try XCTUnwrap(model.prepareSharedTerminal(for: serverWorkspace.id))
        XCTAssertEqual(prepared.id, wsStandalone.id)

        await model.shutdown()
    }

    // MARK: - Helpers

    private struct Harness {
        let model: AppModel
        let service: FakeConnectionService
        let stateDir: URL
        let suiteName: String
        let defaults: UserDefaults
    }

    private func makeHarness(servers: [ServerDefinition]) throws -> Harness {
        let suiteName = "com.airtty.tests.fix4.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        let stateDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-fix4-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        let service = FakeConnectionService(defaultRoute: testRoute)
        let meshCtrl = MeshDaemonController(
            isDemo: false,
            autoLaunchDaemon: false,
            customSocketPath: stateDir.appendingPathComponent("ctrl.sock").path,
            customStateDirectory: stateDir,
            defaults: defaults
        )
        meshCtrl.applyStatus(MeshDaemonStatus(
            running: true,
            activePTYCount: 0,
            loggedIn: true,
            serverUrl: "https://mesh.airtty.test",
            signalConnected: true,
            selfNodeId: "node-mac-01",
            selfPublicKey: "ed25519-pub-node-mac-01",
            user: MeshUserInfo(id: "fix4-user", username: "alice"),
            peers: []
        ))
        let model = AppModel(
            isDemo: false,
            sharedDirectory: stateDir.appendingPathComponent("shared", isDirectory: true),
            autoLaunchMeshDaemon: false,
            customDefaults: defaults,
            customMeshController: meshCtrl,
            initialServers: servers,
            connectionService: service
        )
        return Harness(model: model, service: service, stateDir: stateDir, suiteName: suiteName, defaults: defaults)
    }

    private func cleanupHarness(_ harness: Harness) {
        harness.defaults.removePersistentDomain(forName: harness.suiteName)
        if FileManager.default.fileExists(atPath: harness.stateDir.path) {
            do { try FileManager.default.removeItem(at: harness.stateDir) } catch {
                XCTFail("Failed to remove temp state dir: \(error)")
            }
        }
    }

    private func makeProductionWiredChecksStore(
        model: AppModel,
        state: WorkbenchState
    ) -> SourceControlPanelState {
        let store = SourceControlStore(github: Fix4FailingChecksGitHubRunner()).makePanel()
        store.captureActiveWriteTarget = { [weak model, weak state] in
            guard let model, let state else { return nil }
            return model.captureActiveWorkbenchWriteTarget(
                in: state,
                window: model.workbenchWindow(for: state)?.window
            )
        }
        store.sendToBoundTarget = { [weak model] text, boundTarget in
            guard let model else { return .rejected(.closed) }
            return await model.deliverTextToBoundWorkbenchTerminal(text, target: boundTarget)
        }
        return store
    }
}

private final class Fix4FailingChecksGitHubRunner: GitHubCLIRunning, @unchecked Sendable {
    func prStatus(in repo: URL) async throws -> PRSummary {
        PRSummary(number: 99, title: "Fix4 Checks", url: "https://github.com/org/repo/pull/99", state: "OPEN")
    }

    func prChecks(in repo: URL, prNumber: Int?) async throws -> [PRCheckItem] {
        [
            PRCheckItem(
                name: "macOS Unit Tests",
                state: "FAILURE",
                bucket: .fail,
                workflow: "CI",
                link: "https://github.com/org/repo/actions/runs/99",
                summary: "exit 65"
            )
        ]
    }

    func createPR(in repo: URL, title: String, body: String, base: String?, draft: Bool, confirmed: Bool) async throws -> String {
        "https://github.com/org/repo/pull/99"
    }
}
