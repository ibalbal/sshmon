import AppKit
import Foundation
import SSHMonTestSupport
import SwiftTerm
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

extension MacP205CDFix1RegressionTests {
    // MARK: - Item D.1: Cold Restore Triggered By Verified Account Activation Once Per Activation

    func testD1_ColdRestoreTriggeredByVerifiedAccountActivationOncePerActivation() async throws {
        _ = NSApplication.shared
        #if SSHMON_MAS
        let server = ServerDefinition(
            name: "d1-peer", host: "peer.local", username: "", usesSSHConfig: false,
            peerNodeID: "peer-d1", isPeerSelfHost: true
        )
        #else
        let server = ServerDefinition(name: "d1-srv", host: "10.20.0.30", username: "ops", usesSSHConfig: false)
        #endif
        let stateDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-fix1-d1-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)

        // Phase 1: Write one checkpoint + layout manifest for accountA.
        let writer = try makeHarness(servers: [server], sharedStateDir: stateDir, loggedIn: true)
        let tab = try XCTUnwrap(writer.model.createAdditionalTerminalSession(for: server.id))
        tab.shellIntegrationAutoInject = false
        let handle = try await openAirTTYTestTerminal(tab, using: writer.service, route: testRoute)
        handle.emitOutput("D1-ACTIVATION-RESTORE-MARKER\r\n")
        _ = try await waitForAirTTYTerminalOutput(tab, containing: "D1-ACTIVATION-RESTORE-MARKER")
        await tab.core?.saveCheckpoint()
        let ptyID = try XCTUnwrap(handle.ptySessionID)
        await writer.model.shutdown()
        writer.defaults.removePersistentDomain(forName: writer.suiteName)

        // Phase 2: Start brand-new AppModel in LOGGED-OUT state (daemon hasn't finished auth yet).
        let readerService = FakeConnectionService(defaultRoute: testRoute)
        await insertLivePTY(ptyID: ptyID, serverID: server.id, into: readerService)
        let reader = try makeHarness(servers: [server], service: readerService, sharedStateDir: stateDir, loggedIn: false)
        defer { cleanupHarness(reader) }

        // Repeated unlogged-in statuses must not restore anything.
        let revBeforeUnlogged = reader.model.statusRevision
        reader.model.meshController.applyStatus(MeshDaemonStatus(running: true, activePTYCount: 1, loggedIn: false, serverUrl: "", signalConnected: false, selfNodeId: "", user: nil))
        try await waitForAirTTYTerminalState("unlogged-in status observed") {
            reader.model.statusRevision > revBeforeUnlogged
        }
        XCTAssertNil(reader.model.coldRestoreTask)
        XCTAssertTrue(reader.model.terminalSessions.isEmpty, "Unlogged-in startup must not restore sessions")
        XCTAssertTrue(readerService.openedPTYRequests.isEmpty)

        // Push verified login status -> observeMeshStatus triggers cold restore automatically!
        reader.model.meshController.applyStatus(makeLoggedInStatus(servers: [server], activePTYCount: 1))
        try await waitForAirTTYTerminalState("cold restore triggered on account activation", timeout: .seconds(3)) {
            reader.model.session(byTabID: tab.id) != nil
        }
        await reader.model.coldRestoreTask?.value
        let restored = try XCTUnwrap(reader.model.session(byTabID: tab.id))
        let screen = try await waitForAirTTYTerminalOutput(restored, containing: "D1-ACTIVATION-RESTORE-MARKER", timeout: .seconds(3))
        XCTAssertTrue(screen.contains("D1-ACTIVATION-RESTORE-MARKER"))
        let opensAfterFirstActivation = readerService.openedPTYRequests.count
        let firstTask = reader.model.coldRestoreTask

        // Repeated status updates for the SAME verified account must NOT re-trigger cold restore.
        let revBeforeDup = reader.model.statusRevision
        reader.model.meshController.applyStatus(makeLoggedInStatus(servers: [server], activePTYCount: 2))
        try await waitForAirTTYTerminalState("duplicate status #1 observed") {
            reader.model.statusRevision > revBeforeDup
        }
        let revBeforeDup2 = reader.model.statusRevision
        reader.model.meshController.applyStatus(makeLoggedInStatus(servers: [server], activePTYCount: 3))
        try await waitForAirTTYTerminalState("duplicate status #2 observed") {
            reader.model.statusRevision > revBeforeDup2
        }
        XCTAssertEqual(readerService.openedPTYRequests.count, opensAfterFirstActivation, "Duplicate same-account status must not re-run cold restore")
        XCTAssertEqual(reader.model.coldRestoreTask, firstTask, "Same verified account must not spawn a second coldRestoreTask")

        await reader.model.shutdown()
    }

    // MARK: - Item D.2: Multi-Window Save & Cold Restore Round Trip

    func testD2_MultiWindowSaveAndColdRestoreRoundTrip() async throws {
        _ = NSApplication.shared
        #if SSHMON_MAS
        let serverA = ServerDefinition(
            name: "mw-a", host: "peer.local", username: "", usesSSHConfig: false,
            peerNodeID: "peer-mw-a", isPeerSelfHost: true
        )
        let serverB = ServerDefinition(
            name: "mw-b", host: "peer.local", username: "", usesSSHConfig: false,
            peerNodeID: "peer-mw-b", isPeerSelfHost: true
        )
        #else
        let serverA = ServerDefinition(name: "mw-a", host: "10.20.0.40", username: "ops", usesSSHConfig: false)
        let serverB = ServerDefinition(name: "mw-b", host: "10.20.0.41", username: "ops", usesSSHConfig: false)
        #endif
        let stateDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-fix1-d2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)

        // Phase 1: Open 3 windows: Primary Workbench (tab1), Secondary Workbench (tab2), Workspace window (tab3 + tab4).
        let writer = try makeHarness(servers: [serverA, serverB], sharedStateDir: stateDir, loggedIn: true)
        let tab1 = try XCTUnwrap(writer.model.createAdditionalTerminalSession(for: serverA.id))
        let tab2 = try XCTUnwrap(writer.model.createAdditionalTerminalSession(for: serverB.id))
        let tab3 = try XCTUnwrap(writer.model.createAdditionalTerminalSession(for: serverA.id))
        let tab4 = try XCTUnwrap(writer.model.createAdditionalTerminalSession(for: serverB.id))
        for t in [tab1, tab2, tab3, tab4] { t.shellIntegrationAutoInject = false }
        let h1 = try await openAirTTYTestTerminal(tab1, using: writer.service, route: testRoute)
        let h2 = try await openAirTTYTestTerminal(tab2, using: writer.service, route: testRoute)
        let h3 = try await openAirTTYTestTerminal(tab3, using: writer.service, route: testRoute)
        let h4 = try await openAirTTYTestTerminal(tab4, using: writer.service, route: testRoute)
        for (t, h, marker) in [(tab1, h1, "MW-WB1"), (tab2, h2, "MW-WB2"), (tab3, h3, "MW-WS3"), (tab4, h4, "MW-WS4")] {
            h.emitOutput("\(marker)\r\n")
            _ = try await waitForAirTTYTerminalOutput(t, containing: marker)
            await t.core?.saveCheckpoint()
        }

        let wb1Frame = NSRect(x: 90, y: 110, width: 920, height: 640)
        let wb2Frame = NSRect(x: 210, y: 150, width: 860, height: 590)
        let wsFrame = NSRect(x: 320, y: 180, width: 820, height: 560)

        let wb1 = writer.model.workbenchRouter.ensureWindow(selecting: serverA.id, focus: false)
        wb1.state.selectedNodeID = serverA.id
        wb1.state.selectedSessionID = tab1.id
        wb1.window.setFrame(wb1Frame, display: false)

        let wb2 = writer.model.createAdditionalWorkbenchWindow(selecting: serverB.id, focus: false)
        wb2.state.selectedNodeID = serverB.id
        wb2.state.selectedSessionID = tab2.id
        wb2.window.setFrame(wb2Frame, display: false)

        let ws = try XCTUnwrap(writer.model.openWorkspaceTerminal(for: serverA.id, inNewWindow: true))
        ws.openTabs = [tab3, tab4]
        ws.terminalSession = tab3
        ws.currentHostID = serverA.id
        ws.window.setFrame(wsFrame, display: false)

        let ptyIDs = try [h1, h2, h3, h4].map { try XCTUnwrap($0.ptySessionID) }
        let accountID = try XCTUnwrap(writer.model.trustedIdentityProvider.activeAccountID)
        await writer.model.shutdown()
        writer.defaults.removePersistentDomain(forName: writer.suiteName)

        // Verify persisted manifest contains all 3 windows with distinct kinds, selections, and frames.
        let savedManifest = try XCTUnwrap(MacWorkspaceLayoutStore(directory: stateDir).load(forAccountID: accountID))
        XCTAssertEqual(savedManifest.windows.count, 3, "Manifest must persist primary Workbench, secondary Workbench, and Workspace window")

        // Phase 2: Cold restore into a brand-new AppModel and verify windows are reconstructed by kind & frame.
        let readerService = FakeConnectionService(defaultRoute: testRoute)
        for (ptyID, srv) in zip(ptyIDs, [serverA, serverB, serverA, serverB]) {
            await insertLivePTY(ptyID: ptyID, serverID: srv.id, into: readerService)
        }
        let reader = try makeHarness(servers: [serverA, serverB], service: readerService, sharedStateDir: stateDir, loggedIn: false)
        defer { cleanupHarness(reader) }

        reader.model.meshController.applyStatus(makeLoggedInStatus(servers: [serverA, serverB]))
        try await waitForAirTTYTerminalState("account activated for multi-window restore") {
            reader.model.trustedIdentityProvider.activeAccountID != nil
        }
        await reader.model.coldRestoreTask?.value
        XCTAssertEqual(reader.model.workbenchWindows.count, 2)
        XCTAssertEqual(reader.model.workspaceWindows.count, 1)

        let restoredPrimary = try XCTUnwrap(reader.model.workbenchWindows.last { $0.state.selectedSessionID == tab1.id })
        let restoredSecondary = try XCTUnwrap(reader.model.workbenchWindows.last { $0.state.selectedSessionID == tab2.id })
        let restoredWorkspace = try XCTUnwrap(reader.model.workspaceWindows.first)

        XCTAssertEqual(reader.model.selectedID, serverA.id)
        XCTAssertEqual(restoredPrimary.state.selectedSessionID, tab1.id)
        XCTAssertEqual(restoredSecondary.state.selectedSessionID, tab2.id)
        XCTAssertEqual(restoredWorkspace.openTabs.map(\.id), [tab3.id, tab4.id])
        XCTAssertEqual(restoredWorkspace.terminalSession?.id, tab3.id)
        XCTAssertEqual(restoredPrimary.window.frame.size.width, wb1Frame.width, accuracy: 2)
        XCTAssertEqual(restoredSecondary.window.frame.size.width, wb2Frame.width, accuracy: 2)
        XCTAssertEqual(restoredWorkspace.window.frame.size.width, wsFrame.width, accuracy: 2)
        // Background tab4 inside Workspace window stays deferred until selected!
        let restoredTab4 = try XCTUnwrap(reader.model.session(byTabID: tab4.id))
        XCTAssertTrue(restoredTab4.isAwaitingDeferredAttach)
        XCTAssertFalse(readerService.openedPTYRequests.contains { $0.resume?.ptySessionID == ptyIDs[3] })

        await reader.model.shutdown()
    }

    // MARK: - Item D.3: Cross-Server Split Cold Restore Uses Shared Factory & Restores Screen

    func testD3_CrossServerSplitColdRestoreUsesFactoryAndRestoresScreen() async throws {
        _ = NSApplication.shared
        #if SSHMON_MAS
        let primaryServer = ServerDefinition(
            name: "cross-primary", host: "peer.local", username: "", usesSSHConfig: false,
            peerNodeID: "peer-node-alpha", isPeerSelfHost: true
        )
        #else
        let primaryServer = ServerDefinition(name: "cross-primary", host: "10.20.0.50", username: "ops", usesSSHConfig: false)
        #endif
        let peerServer = ServerDefinition(
            name: "cross-peer-gpu", host: "peer.local", username: "", usesSSHConfig: false,
            peerNodeID: "peer-node-gpu-99", isPeerSelfHost: true
        )
        let stateDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-fix1-d3-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)

        let writer = try makeHarness(servers: [primaryServer, peerServer], sharedStateDir: stateDir, loggedIn: true)
        let primaryTab = try XCTUnwrap(writer.model.createAdditionalTerminalSession(for: primaryServer.id))
        primaryTab.shellIntegrationAutoInject = false
        let primaryHandle = try await openAirTTYTestTerminal(primaryTab, using: writer.service, route: testRoute)

        let companion = try XCTUnwrap(primaryTab.splitRight(server: peerServer))
        companion.shellIntegrationAutoInject = false
        let companionHandle = try await nextAirTTYTestEvent(writer.service.openedPTYHandles, "cross-server companion PTY")
        await writer.service.emitRouteUpdate(testRoute, forSession: companionHandle.sessionID)
        await writer.service.emitStateUpdate(.connected, forSession: companionHandle.sessionID)
        try await waitForAirTTYTerminalState("cross-server companion connected") { companion.status == .connected }

        primaryHandle.emitOutput("PRIMARY-SPLIT-CONTENT-101\r\n")
        companionHandle.emitOutput("CROSS-SERVER-PEER-GPU-CONTENT-202\r\n")
        _ = try await waitForAirTTYTerminalOutput(primaryTab, containing: "PRIMARY-SPLIT-CONTENT-101")
        _ = try await waitForAirTTYTerminalOutput(companion, containing: "CROSS-SERVER-PEER-GPU-CONTENT-202")
        await primaryTab.core?.saveCheckpoint()
        await companion.core?.saveCheckpoint()

        let primaryPTYID = try XCTUnwrap(primaryHandle.ptySessionID)
        let companionPTYID = try XCTUnwrap(companionHandle.ptySessionID)
        await writer.model.shutdown()
        writer.defaults.removePersistentDomain(forName: writer.suiteName)

        // Cold restore via verified-account activation: companion MUST go through crossServerSessionFactory
        // with `explicitID`, obtaining peerServer's hostNodeID and restoring its checkpoint screen.
        let readerService = FakeConnectionService(defaultRoute: testRoute)
        await insertLivePTY(ptyID: primaryPTYID, serverID: primaryServer.id, into: readerService)
        await insertLivePTY(ptyID: companionPTYID, serverID: peerServer.id, into: readerService)

        let reader = try makeHarness(servers: [primaryServer, peerServer], service: readerService, sharedStateDir: stateDir, loggedIn: false)
        defer { cleanupHarness(reader) }
        reader.model.meshController.applyStatus(makeLoggedInStatus(servers: [primaryServer, peerServer]))
        try await waitForAirTTYTerminalState("cross-server split restored", timeout: .seconds(3)) {
            reader.model.session(byTabID: primaryTab.id) != nil
        }
        await reader.model.coldRestoreTask?.value

        let restoredPrimary = try XCTUnwrap(reader.model.session(byTabID: primaryTab.id))
        let restoredCompanion = try XCTUnwrap(restoredPrimary.splitContainer.session(for: companion.id))
        XCTAssertEqual(restoredCompanion.server.id, peerServer.id)
        XCTAssertEqual(restoredCompanion.checkpointingProvider()?.hostNodeID, "peer-node-gpu-99")
        let companionScreen = try await waitForAirTTYTerminalOutput(
            restoredCompanion,
            containing: "CROSS-SERVER-PEER-GPU-CONTENT-202",
            timeout: .seconds(3)
        )
        XCTAssertTrue(companionScreen.contains("CROSS-SERVER-PEER-GPU-CONTENT-202"))

        await reader.model.shutdown()
    }

    // MARK: - Item E: Orphan Live PTY Not Auto-Reattached On Cold Restore

    func testE_OrphanLivePTYNotAutoReattachedOnColdRestore() async throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "e-srv", host: "10.20.0.60", username: "ops", usesSSHConfig: false)
        let service = FakeConnectionService(defaultRoute: testRoute)
        await insertLivePTY(ptyID: "orphan-detached-pty-001", serverID: server.id, into: service)
        let localRoute = AirTTYRoute(kind: .local, engine: .netd, rttMs: 0, observedAt: Date())
        let opener = AirTTYPTYSessionInfo.Opener(kind: .thisDevice, deviceName: "Mac", shareID: nil, shareLabel: nil, shareExpiresAt: nil)
        await service.fakePTYSessions.insert(AirTTYPTYSessionInfo(
            ptySessionID: "orphan-local-pty-002", shellGeneration: 1, name: "zsh", nameIsDefault: true,
            opener: opener, route: localRoute, serverID: nil,
            labels: ["cwd": "/tmp"], attachments: [], cols: 80, rows: 24,
            baseOffset: 0, currentOffset: 100, exited: false, exitCode: nil,
            createdAt: Date(), lastActivityAt: Date(), detachedAt: Date()
        ))

        let harness = try makeHarness(servers: [server], service: service, loggedIn: false)
        defer { cleanupHarness(harness) }
        harness.model.meshController.applyStatus(makeLoggedInStatus(servers: [server]))
        try await waitForAirTTYTerminalState("account activated") {
            harness.model.trustedIdentityProvider.activeAccountID != nil
        }
        await harness.model.coldRestoreTask?.value

        let plan = await harness.model.coldRestoreCoordinator.buildRestorePlan(
            knownServerIDs: [server.id],
            peerNodeIDByServerID: [:]
        )
        XCTAssertTrue(plan?.isEmpty ?? true, "Unreferenced live PTYs without layout/checkpoint must NOT be auto-reattached")
        XCTAssertTrue(harness.model.terminalSessions.isEmpty)
        XCTAssertTrue(harness.model.workbenchApp.localSessions.isEmpty)
        XCTAssertTrue(service.openedPTYRequests.isEmpty)

        await harness.model.shutdown()
    }
}
