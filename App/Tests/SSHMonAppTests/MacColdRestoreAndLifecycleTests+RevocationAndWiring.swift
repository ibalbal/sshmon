import SSHMonShared
import AppKit
import Foundation
import SSHMonTestSupport
import SwiftUI
import SwiftTerm
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

/// P2-05C §4.5 RED-GREEN tests 3, 5, 6:
/// 3. Account logout & switch atomic revocation (synchronous render unbind + storage purge + cross-server isolation).
/// 5. Checkpoint failure persistent low-interference banner (`.io` / `.capacityExceeded`, clears on save, policy notes).
/// 6. Diff / Bot real wiring (`platformCallbacks.commandFinished` + `core.commandOutput`; Diff bound-target rejection).
extension MacColdRestoreAndLifecycleTests {

    // MARK: - §4.5 #3: Account Logout / Switch Atomic Revocation

    func testAccountLogoutAndSwitchSynchronouslySealRenderAccessAndPurgeCheckpointsAndLayout() async throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "acct-srv", host: "10.10.0.3", username: "deploy", usesSSHConfig: false)
        let harness = try makeIsolatedTestHarness(
            servers: [server],
            accountUserID: "uid-shared",
            serverURL: "https://server-a.example.com"
        )
        scheduleDirectoryCleanup(harness.stateDir)
        let model = harness.model
        let service = harness.service
        let accountA = try XCTUnwrap(model.trustedIdentityProvider.activeAccountID)

        // Verify cross-server same-userID isolation: server-a and server-b with identical userID produce distinct account keys.
        let statusB = MeshDaemonStatus(
            running: true, loggedIn: true, serverUrl: "https://server-b.example.com",
            signalConnected: true, selfNodeId: "node-mac-01",
            user: MeshUserInfo(id: "uid-shared", username: "alice")
        )
        let accountB = try XCTUnwrap(MacTrustedIdentityProvider.verifiedAccountID(from: statusB))
        XCTAssertNotEqual(accountA, accountB)

        let session = try XCTUnwrap(model.createAdditionalTerminalSession(for: server.id))
        session.shellIntegrationAutoInject = false
        let handle = try await openAirTTYTestTerminal(session, using: service, route: testRoute)
        handle.emitOutput("\u{1b}]7;file://host/srv/secret-a\u{07}\u{1b}]0;secret-account-a-title\u{07}top-secret-output\r\n")
        _ = try await waitForAirTTYTerminalOutput(session, containing: "top-secret-output")
        try await waitForAirTTYTerminalState("title and dir synced") {
            session.activeCommand == "secret-account-a-title" && session.fullRemoteDirectory == "/srv/secret-a"
        }
        await session.core?.saveCheckpoint()
        model.persistWorkspaceLayoutManifest()
        XCTAssertNotNil(model.workspaceLayoutStore.load(forAccountID: accountA))
        XCTAssertNotNil(session.terminal.driver)

        // Trigger account logout -> synchronous unbind & title/dir clear + checkpoint & layout deletion.
        let revokedLogin = try XCTUnwrap(model.trustedIdentityProvider.activeLogin)
        await model.meshController.logout()

        XCTAssertNil(session.terminal.driver, "Surface driver must be unbound on logout")
        XCTAssertNil(session.terminal.latestPresentedSnapshot, "Presented snapshot must be cleared on logout")
        XCTAssertTrue(session.activeCommand.isEmpty, "Old account title must be cleared")
        XCTAssertTrue(session.fullRemoteDirectory.isEmpty, "Old account directory must be cleared")
        XCTAssertTrue(model.terminalSessions.isEmpty, "All remote sessions must be removed from registry")
        XCTAssertNil(model.workspaceLayoutStore.load(forAccountID: accountA), "Layout manifest must be deleted on logout")
        // Revoked login token MUST be rejected by TerminalCheckpointStore (staleWrite), AND disk must have 0 checkpoints.
        do {
            _ = try await model.terminalCheckpointStore.all(for: revokedLogin)
            XCTFail("Revoked login must not be permitted to read checkpoints")
        } catch let error as TerminalCheckpointStoreError {
            XCTAssertEqual(error, .staleWrite)
        }
        let checkpointsDir = harness.stateDir.appendingPathComponent("checkpoints", isDirectory: true)
        let remainingFiles: [String] = FileManager.default.fileExists(atPath: checkpointsDir.path)
            ? try FileManager.default.contentsOfDirectory(atPath: checkpointsDir.path)
            : []
        XCTAssertTrue(remainingFiles.filter { $0.hasSuffix(".checkpoint") }.isEmpty, "Revoked account checkpoints must be removed on disk")

        // Switch to account B, then switch directly to account C via status observation:
        // synchronous seal MUST happen immediately without waiting for any async disk I/O!
        model.meshController.applyStatus(statusB)
        try await waitForAirTTYTerminalState("switched to account B") {
            model.trustedIdentityProvider.activeAccountID == accountB
        }
        let sessionB = try XCTUnwrap(model.createAdditionalTerminalSession(for: server.id))
        sessionB.shellIntegrationAutoInject = false
        let handleB = try await openAirTTYTestTerminal(sessionB, using: service, route: testRoute)
        handleB.emitOutput("account-b\r\n")
        _ = try await waitForAirTTYTerminalOutput(sessionB, containing: "account-b")
        await sessionB.core?.saveCheckpoint()
        XCTAssertNotNil(sessionB.checkpointStatus.lastSavedAt)
        try model.saveSessionLayout()
        XCTAssertNotNil(model.workspaceLayoutStore.load(forAccountID: accountB))
        XCTAssertNotNil(sessionB.terminal.driver)

        let statusC = MeshDaemonStatus(
            running: true, loggedIn: true, serverUrl: "https://server-c.example.com",
            signalConnected: true, selfNodeId: "node-mac-01",
            user: MeshUserInfo(id: "uid-c", username: "bob")
        )
        model.meshController.applyStatus(statusC)
        try await waitForAirTTYTerminalState("account C sealed old session B") {
            model.terminalSessions.isEmpty && sessionB.terminal.driver == nil
        }
        XCTAssertNil(sessionB.terminal.latestPresentedSnapshot)
        await model.shutdown()
        XCTAssertNil(model.workspaceLayoutStore.load(forAccountID: accountB))
        try assertCheckpointDirectoryEmpty(checkpointsDir)
    }

    func testImmediateShutdownAfterAccountSwitchFinishesRevocation() async throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "switch", host: "192.0.2.1", username: "test", usesSSHConfig: false)
        let harness = try makeIsolatedTestHarness(servers: [server])
        scheduleDirectoryCleanup(harness.stateDir)
        let model = harness.model
        let login = try XCTUnwrap(model.trustedIdentityProvider.activeLogin)
        let account = try XCTUnwrap(model.trustedIdentityProvider.activeAccountID)
        let session = try XCTUnwrap(model.createAdditionalTerminalSession(for: server.id))
        session.shellIntegrationAutoInject = false
        let handle = try await openAirTTYTestTerminal(session, using: harness.service, route: testRoute)
        handle.emitOutput("before-switch\r\n")
        _ = try await waitForAirTTYTerminalOutput(session, containing: "before-switch")
        await session.core?.saveCheckpoint()
        try model.saveSessionLayout()
        let fm = FileManager.default
        let directory = harness.stateDir.appendingPathComponent("checkpoints", isDirectory: true)
        let files = try fm.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(files.filter { $0.hasSuffix(".checkpoint") }.count, 1)
        let layout = model.workspaceLayoutStore.fileURL(forAccountID: account)
        XCTAssertTrue(fm.fileExists(atPath: layout.path))

        let next = MeshDaemonStatus(
            running: true, loggedIn: true, serverUrl: "https://mesh.airtty.test",
            signalConnected: true, selfNodeId: "node-mac-01",
            user: MeshUserInfo(id: "user-beta", username: "bob")
        )
        model.meshController.applyStatus(next)
        await model.shutdown()

        XCTAssertFalse(fm.fileExists(atPath: layout.path), "Old layout survived shutdown")
        try assertCheckpointDirectoryEmpty(directory)
        if fm.fileExists(atPath: directory.path) {
            try fm.removeItem(at: directory)
        }
        // Cross the store actor with a revoked login. It must reject reads before opening the directory.
        do {
            _ = try await model.terminalCheckpointStore.all(for: login)
            XCTFail("The old login remained usable after shutdown")
        } catch let error as TerminalCheckpointStoreError {
            XCTAssertEqual(error, .staleWrite)
        }
        XCTAssertFalse(fm.fileExists(atPath: directory.path), "A late operation recreated checkpoints")
    }

    private func assertCheckpointDirectoryEmpty(_ directory: URL) throws {
        if FileManager.default.fileExists(atPath: directory.path) {
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
        }
    }

    // MARK: - §4.5 #5: Checkpoint Failure Persistent Low-Interference Banner & Policy Notes

    func testCheckpointFailurePersistentBannerClearsOnSuccessAndPolicyNotesDoNotMasqueradeAsFailure() async throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "cp-banner-srv", host: "10.10.0.4", username: "deploy", usesSSHConfig: false)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-cp-failure-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            do {
                if FileManager.default.fileExists(atPath: tempDir.path) {
                    try FileManager.default.removeItem(at: tempDir)
                }
            } catch {
                XCTFail("Failed to remove temp dir: \(error)")
            }
        }

        let service = FakeConnectionService(defaultRoute: testRoute)

        // 5A. Inject `.io` failure on first save after one successful save, verify low-interference state,
        // then allow next save to succeed and verify banner clears automatically.
        final class LockedBool: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func get() -> Bool { lock.withLock { value } }
            func set(_ next: Bool) { lock.withLock { value = next } }
        }
        let failWrite = LockedBool()
        let store = TerminalCheckpointStore(
            directory: tempDir.appendingPathComponent("io", isDirectory: true),
            writeState: { handle, data in
                if failWrite.get() { throw CocoaError(.fileWriteOutOfSpace) }
                try handle.write(contentsOf: data)
            }
        )
        let login = try XCTUnwrap(store.signIn(account: "https://mesh.airtty.test|cp-user"))
        let session = SSHTerminalSession(
            server: server,
            isDemo: false,
            connectionService: service,
            appearanceStore: makeTestAppearanceStore(),
            checkpoints: store,
            checkpointingProvider: { TerminalCheckpointContext(login: login, hostNodeID: "node-mac-01", policy: .persist) },
            hostingResolverProvider: { MacTerminalHostingResolver(isDirectDaemon: true) }
        )
        session.shellIntegrationAutoInject = false
        defer { session.stop() }
        let handle = try await openAirTTYTestTerminal(session, using: service, route: testRoute)
        handle.emitOutput("first-saved-snapshot\r\n")
        _ = try await waitForAirTTYTerminalOutput(session, containing: "first-saved-snapshot")
        await session.core?.saveCheckpoint()
        XCTAssertNotNil(session.checkpointStatus.lastSavedAt)
        XCTAssertNil(session.checkpointStatus.failure)

        // Trigger `.io` failure.
        failWrite.set(true)
        handle.emitOutput("second-unsaved-snapshot\r\n")
        _ = try await waitForAirTTYTerminalOutput(session, containing: "second-unsaved-snapshot")
        await session.core?.saveCheckpoint()
        try await waitForAirTTYTerminalState("checkpoint io failure surfaced") {
            session.checkpointStatus.failure != nil
        }
        if case .io = session.checkpointStatus.failure {} else {
            XCTFail("Expected .io checkpoint failure, got \(String(describing: session.checkpointStatus.failure))")
        }
        // Banner must NEVER borrow "需要你" / approval state or block input.
        XCTAssertNotEqual(session.tabActivityState, .waitingApproval)
        XCTAssertTrue(session.terminal.acceptsShellInput)

        // Render TerminalSessionStatusBanner to verify SwiftUI layout & zero crash under failure.
        let banner = TerminalSessionStatusBanner(
            session: session, isDark: true,
            primaryText: .white, secondary: .secondary, mint: .green, lineSeparator: .gray
        )
        let host = NSHostingView(rootView: banner)
        host.frame = NSRect(x: 0, y: 0, width: 640, height: 60)
        host.layoutSubtreeIfNeeded()

        // Next successful save automatically clears checkpoint failure.
        failWrite.set(false)
        await session.core?.saveCheckpoint()
        try await waitForAirTTYTerminalState("checkpoint failure cleared") {
            session.checkpointStatus.failure == nil
        }

        // 5B. Inject `.capacityExceeded` failure (tiny 64-byte budget).
        let tinyStore = TerminalCheckpointStore(
            directory: tempDir.appendingPathComponent("cap", isDirectory: true),
            capacity: 64
        )
        let tinyLogin = try XCTUnwrap(tinyStore.signIn(account: "https://mesh.airtty.test|cap-user"))
        let tinySession = SSHTerminalSession(
            server: server,
            isDemo: false,
            connectionService: service,
            appearanceStore: makeTestAppearanceStore(),
            checkpoints: tinyStore,
            checkpointingProvider: { TerminalCheckpointContext(login: tinyLogin, hostNodeID: "node-mac-01", policy: .persist) },
            hostingResolverProvider: { MacTerminalHostingResolver(isDirectDaemon: true) }
        )
        tinySession.shellIntegrationAutoInject = false
        defer { tinySession.stop() }
        let tinyHandle = try await openAirTTYTestTerminal(tinySession, using: service, route: testRoute)
        tinyHandle.emitOutput(String(repeating: "capacity-payload-", count: 32) + "\r\n")
        _ = try await waitForAirTTYTerminalOutput(tinySession, containing: "capacity-payload-")
        await tinySession.core?.saveCheckpoint()
        try await waitForAirTTYTerminalState("capacityExceeded surfaced") {
            tinySession.checkpointStatus.failure == .capacityExceeded
        }

        // 5C. Sensitive & shared-guest policy notes display policy explanation, NOT failure.
        let sensitiveSession = SSHTerminalSession(
            server: server,
            isDemo: false,
            connectionService: service,
            appearanceStore: makeTestAppearanceStore(),
            checkpoints: store,
            checkpointingProvider: { TerminalCheckpointContext(login: login, hostNodeID: "node-mac-01", policy: .doNotPersist(.sensitive)) },
            hostingResolverProvider: { MacTerminalHostingResolver(isDirectDaemon: true) }
        )
        sensitiveSession.shellIntegrationAutoInject = false
        defer { sensitiveSession.stop() }
        _ = try await openAirTTYTestTerminal(sensitiveSession, using: service, route: testRoute)
        XCTAssertEqual(sensitiveSession.checkpointPolicyNote, "敏感会话 · 不保存画面")
        XCTAssertNil(sensitiveSession.checkpointStatus.failure)

        let guestSession = SSHTerminalSession(
            server: server,
            isDemo: false,
            connectionService: service,
            appearanceStore: makeTestAppearanceStore(),
            checkpoints: store,
            checkpointingProvider: { TerminalCheckpointContext(login: login, hostNodeID: "node-mac-01", policy: .doNotPersist(.guestOfShare)) },
            hostingResolverProvider: { MacTerminalHostingResolver(isDirectDaemon: true) }
        )
        guestSession.shellIntegrationAutoInject = false
        defer { guestSession.stop() }
        _ = try await openAirTTYTestTerminal(guestSession, using: service, route: testRoute)
        XCTAssertEqual(guestSession.checkpointPolicyNote, "共享访客 · 不保存画面")
        XCTAssertNil(guestSession.checkpointStatus.failure)
    }

    // MARK: - §4.5 #6: Diff & Bot Real Wiring (`commandFinished` + `commandOutput` + Bound-Target Diff Delivery)

    func testBotCommandFinishedSyncAndDiffBoundTargetPreventsMisdeliveryAfterFocusSwitch() async throws {
        _ = NSApplication.shared
        let serverA = ServerDefinition(name: "bot-host-a", host: "10.10.0.5", username: "deploy", usesSSHConfig: false)
        let serverB = ServerDefinition(name: "bot-host-b", host: "10.10.0.6", username: "deploy", usesSSHConfig: false)
        let harness = try makeIsolatedTestHarness(servers: [serverA, serverB])
        let stateDirA = harness.stateDir
        addTeardownBlock {
            do {
                if FileManager.default.fileExists(atPath: stateDirA.path) {
                    try FileManager.default.removeItem(at: stateDirA)
                }
            } catch {
                XCTFail("Failed to remove temp state dir: \(error)")
            }
        }
        let model = harness.model
        let service = harness.service

        // 6A. Bot command completion driven by `TerminalSessionCore` `platformCallbacks.commandFinished` + `core.commandOutput`.
        let botSession = try XCTUnwrap(model.createAdditionalTerminalSession(for: serverA.id))
        botSession.shellIntegrationAutoInject = false
        let botPTY = try await openAirTTYTestTerminal(botSession, using: service, route: testRoute)
        model.attachBotCommandSyncHook(toRemote: botSession)

        var receivedCompletions: [TerminalCommandCompletion] = []
        let prevCallback = botSession.onCommandFinished
        let (completionStream, completionReceipt) = AsyncStream<TerminalCommandCompletion>.makeStream()
        defer { completionReceipt.finish() }
        botSession.onCommandFinished = { completion in
            prevCallback?(completion)
            receivedCompletions.append(completion)
            completionReceipt.yield(completion)
        }

        botPTY.emitOutput(
            "\u{1b}]133;A\u{07}deploy@a:~$ \u{1b}]133;B\u{07}pytest -q\r\n"
            + "\u{1b}]133;C\u{07}42 passed in 0.8s\r\n"
            + "\u{1b}]133;D;0\u{07}"
        )
        let completion = try await nextAirTTYTestEvent(completionStream, "OSC 133 commandFinished callback")
        XCTAssertEqual(completion.exitCode, 0)
        XCTAssertEqual(completion.command, "pytest -q")
        let botCore = try XCTUnwrap(botSession.core)
        let extracted = try await botCore.commandOutput(
            blockID: completion.blockID,
            revision: completion.revision,
            includeCommand: false
        )
        XCTAssertTrue(extracted.contains("42 passed in 0.8s"))

        // 6B. Diff review notes bound to captured `writeTarget` NEVER misdeliver after focus switches to another session!
        let sessionB = try XCTUnwrap(model.createAdditionalTerminalSession(for: serverB.id))
        sessionB.shellIntegrationAutoInject = false
        let ptyB = try await openAirTTYTestTerminal(sessionB, using: service, route: testRoute)
        // Enable bracketed paste on both A and B so multiline notes would be accepted if targeted.
        botPTY.emitOutput("\u{1b}[?2004h")
        ptyB.emitOutput("\u{1b}[?2004h")
        try await waitForAirTTYTerminalState("bracketed paste active on A and B") {
            botSession.core?.state.modes.bracketedPasteMode == true
                && sessionB.core?.state.modes.bracketedPasteMode == true
        }

        // Focus A inside a visible Workbench window, capture writeTarget, then switch Workbench focus to B and close A.
        let workbenchWin = model.workbenchRouter.ensureWindow(selecting: serverA.id, focus: false)
        defer { workbenchWin.detachAndClose() }
        workbenchWin.state.selectedNodeID = serverA.id
        workbenchWin.state.selectedSessionID = botSession.id
        model.setActiveTerminalTab(botSession.id)
        workbenchWin.window.contentView?.layoutSubtreeIfNeeded()
        let capturedTargetA = try XCTUnwrap(
            model.captureActiveWorkbenchWriteTarget(in: workbenchWin.state, window: workbenchWin.window)
        )
        XCTAssertEqual(capturedTargetA.sessionID, botSession.id)

        // Switch focus to B while A is still open -> sending to capturedTargetA MUST land on A, NEVER on B!
        workbenchWin.state.selectedNodeID = serverB.id
        workbenchWin.state.selectedSessionID = sessionB.id
        model.setActiveTerminalTab(sessionB.id)
        workbenchWin.window.contentView?.layoutSubtreeIfNeeded()

        let diffStore = model.diffReviewPanel(for: workbenchWin.state)
        diffStore.configure(repoPath: "/tmp/airtty-diff-test", workspaceID: "ws-bound-test")
        diffStore.beginComment(at: DiffCommentAnchor(filePath: "App.swift", side: .new, line: 12, anchorText: "let x = 1"))
        let added1 = await diffStore.submitComment(body: "Check nil guard")
        XCTAssertTrue(added1)
        let (writesA, receiptA) = AsyncStream<Data>.makeStream()
        defer { receiptA.finish() }
        botPTY.setWriteAction { receiptA.yield($0) }
        let deliveredToA = await diffStore.sendOpenNotesToAgent(boundTarget: capturedTargetA)
        XCTAssertTrue(deliveredToA)
        _ = try await nextAirTTYTestEvent(writesA, "diff note delivered strictly to bound A")
        XCTAssertTrue(ptyB.writtenData.isEmpty, "Focused session B must NEVER receive notes bound to A")

        // Close A, then try sending another note to stale `capturedTargetA` while B is focused -> MUST reject with "会话已变化，未执行。".
        await botSession.detach()
        diffStore.beginComment(at: DiffCommentAnchor(filePath: "App.swift", side: .new, line: 18, anchorText: "let y = 2"))
        let added2 = await diffStore.submitComment(body: "Do not leak to B")
        XCTAssertTrue(added2)
        let staleSent = await diffStore.sendOpenNotesToAgent(boundTarget: capturedTargetA)
        XCTAssertFalse(staleSent)
        XCTAssertEqual(diffStore.lastError, "会话已变化，未执行。")
        XCTAssertTrue(ptyB.writtenData.isEmpty, "Stale target must NEVER fall back to newly focused session B")

        await model.shutdown()
    }

    func makeIsolatedTestHarness(
        servers: [ServerDefinition],
        accountUserID: String = "user-alpha",
        serverURL: String = "https://mesh.airtty.test",
        selfNodeID: String = "node-mac-01",
        service: FakeConnectionService? = nil,
        sharedStateDir: URL? = nil,
        closeConfirmation: MacTerminalCloseConfirmation = MacTerminalCloseConfirmation()
    ) throws -> (model: AppModel, service: FakeConnectionService, stateDir: URL, defaults: AirTTYPreferences) {
        let defaults = AirTTYPreferences()

        let stateDir = sharedStateDir ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-coldrestore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)

        let connService = service ?? FakeConnectionService(defaultRoute: testRoute)
        let meshCtrl = MeshDaemonController(
            isDemo: false,
            autoLaunchDaemon: false,
            dataRoot: AirTTYDataRoot.process.paths,
            customSocketPath: stateDir.appendingPathComponent("ctrl.sock").path,
            customStateDirectory: stateDir,
            defaults: defaults
        )
        let peerStatuses: [MeshPeerRuntimeStatus] = servers.compactMap { srv in
            guard srv.isPeerSelfHost, let pid = srv.peerNodeID, !pid.isEmpty, pid != selfNodeID else { return nil }
            return MeshPeerRuntimeStatus(node: MeshNodeInfo(id: pid, name: srv.name, online: true, allowHostMetrics: true, allowHostPTY: true))
        }
        meshCtrl.applyStatus(MeshDaemonStatus(
            running: true,
            loggedIn: true,
            serverUrl: serverURL,
            signalConnected: true,
            selfNodeId: selfNodeID,
            selfPublicKey: "ed25519-pub-\(selfNodeID)",
            user: MeshUserInfo(id: accountUserID, username: "alice"),
            peers: peerStatuses
        ))
        let model = AppModel(
            isDemo: false,
            autoLaunchMeshDaemon: false,
            storage: .memory(defaults: defaults),
            customMeshController: meshCtrl,
            initialServers: servers,
            connectionService: connService,
            terminalCloseConfirmation: closeConfirmation
        )
        return (model, connService, stateDir, defaults)
    }

    func scheduleDirectoryCleanup(_ url: URL) {
        addTeardownBlock {
            do {
                if FileManager.default.fileExists(atPath: url.path) {
                    try FileManager.default.removeItem(at: url)
                }
            } catch {
                XCTFail("Failed to remove temp dir: \(error)")
            }
        }
    }

    func makeHeavyLogPayload(prefix: String, lineCount: Int) -> String {
        var out = ""
        out.reserveCapacity(lineCount * 28)
        for i in 1...lineCount { out += "\(prefix)-line-\(i)\r\n" }
        return out
    }
}
