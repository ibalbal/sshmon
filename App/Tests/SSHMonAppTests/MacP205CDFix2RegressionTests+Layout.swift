import AppKit
import Foundation
import SSHMonTestSupport
import SwiftTerm
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

extension MacP205CDFix2RegressionTests {
    // MARK: - Item 2: Multi-Window Layout v2 (Workbench Windows Store Only Frame & Selection)

    func test2a_PrimaryWorkbenchClosedBeforeQuitRestoresSecondaryFrameAndSelection() async throws {
        _ = NSApplication.shared
        let (serverA, serverB) = makeColdRestoreServers(tag: "2a")
        let stateDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-fix2-2a-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)

        let writer = try makeHarness(servers: [serverA, serverB], sharedStateDir: stateDir, loggedIn: true)
        let tab1 = try XCTUnwrap(writer.model.createAdditionalTerminalSession(for: serverA.id))
        let tab2 = try XCTUnwrap(writer.model.createAdditionalTerminalSession(for: serverB.id))
        tab1.shellIntegrationAutoInject = false
        tab2.shellIntegrationAutoInject = false
        let h1 = try await openAirTTYTestTerminal(tab1, using: writer.service, route: testRoute)
        let h2 = try await openAirTTYTestTerminal(tab2, using: writer.service, route: testRoute)
        h1.emitOutput("FIX2-2A-TAB1\r\n")
        h2.emitOutput("FIX2-2A-TAB2\r\n")
        _ = try await waitForAirTTYTerminalOutput(tab1, containing: "FIX2-2A-TAB1")
        _ = try await waitForAirTTYTerminalOutput(tab2, containing: "FIX2-2A-TAB2")
        await tab1.core?.saveCheckpoint()
        await tab2.core?.saveCheckpoint()

        let primaryFrame = NSRect(x: 90, y: 110, width: 1020, height: 680)
        let secondaryFrame = NSRect(x: 240, y: 180, width: 840, height: 560)

        let wb1 = writer.model.workbenchRouter.ensureWindow(selecting: serverA.id, focus: false)
        wb1.state.selectedNodeID = serverA.id
        wb1.state.selectedSessionID = tab1.id
        wb1.window.setFrame(primaryFrame, display: false)

        let wb2 = writer.model.createAdditionalWorkbenchWindow(selecting: serverB.id, focus: false)
        wb2.state.selectedNodeID = serverB.id
        wb2.state.selectedSessionID = tab2.id
        wb2.window.setFrame(secondaryFrame, display: false)

        // Close the primary Workbench window BEFORE quitting, leaving ONLY the secondary window open.
        wb1.detachAndClose()
        XCTAssertEqual(writer.model.workbenchWindows.count, 1)

        let pty1 = try XCTUnwrap(h1.ptySessionID)
        let pty2 = try XCTUnwrap(h2.ptySessionID)
        await writer.model.shutdown()
        writer.defaults.removePersistentDomain(forName: writer.suiteName)

        // Cold restore into a brand-new AppModel: only the surviving secondary window should restore
        // with its exact frame & selection, while both App-level tabs exist (tab2 foreground, tab1 deferred).
        let readerService = FakeConnectionService(defaultRoute: testRoute)
        await insertLivePTY(ptyID: pty1, serverID: serverA.id, into: readerService)
        await insertLivePTY(ptyID: pty2, serverID: serverB.id, into: readerService)
        let reader = try makeHarness(servers: [serverA, serverB], service: readerService, sharedStateDir: stateDir, loggedIn: false)
        defer { cleanupHarness(reader) }

        reader.model.meshController.applyStatus(makeLoggedInStatus(servers: [serverA, serverB]))
        try await waitForAirTTYTerminalState("account activated") {
            reader.model.trustedIdentityProvider.activeAccountID != nil
        }
        await reader.model.coldRestoreTask?.value

        XCTAssertEqual(reader.model.workbenchWindows.count, 1, "Only the unclosed secondary Workbench window should restore")
        let restoredWin = try XCTUnwrap(reader.model.workbenchWindows.last)
        XCTAssertEqual(restoredWin.state.selectedNodeID, serverB.id)
        XCTAssertEqual(restoredWin.state.selectedSessionID, tab2.id)
        XCTAssertEqual(restoredWin.window.frame.size.width, secondaryFrame.width, accuracy: 2)
        XCTAssertEqual(restoredWin.window.frame.size.height, secondaryFrame.height, accuracy: 2)
        XCTAssertNotNil(reader.model.session(byTabID: tab1.id), "App-level workbench tab1 must still restore")
        XCTAssertNotNil(reader.model.session(byTabID: tab2.id))
        XCTAssertTrue(reader.model.session(byTabID: tab1.id)?.isAwaitingDeferredAttach == true)

        await reader.model.shutdown()
    }

    func test2b_TwoWorkbenchWindowsDistinctTabsRoundTripAndSchemaV1Ignored() async throws {
        _ = NSApplication.shared
        let (serverA, serverB) = makeColdRestoreServers(tag: "2b")
        let stateDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-fix2-2b-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)

        let writer = try makeHarness(servers: [serverA, serverB], sharedStateDir: stateDir, loggedIn: true)
        let tab1 = try XCTUnwrap(writer.model.createAdditionalTerminalSession(for: serverA.id))
        let tab2 = try XCTUnwrap(writer.model.createAdditionalTerminalSession(for: serverA.id))
        let tab3 = try XCTUnwrap(writer.model.createAdditionalTerminalSession(for: serverB.id))
        for t in [tab1, tab2, tab3] { t.shellIntegrationAutoInject = false }
        let h1 = try await openAirTTYTestTerminal(tab1, using: writer.service, route: testRoute)
        let h2 = try await openAirTTYTestTerminal(tab2, using: writer.service, route: testRoute)
        let h3 = try await openAirTTYTestTerminal(tab3, using: writer.service, route: testRoute)
        for (t, h, tag) in [(tab1, h1, "2B-T1"), (tab2, h2, "2B-T2"), (tab3, h3, "2B-T3")] {
            h.emitOutput("\(tag)\r\n")
            _ = try await waitForAirTTYTerminalOutput(t, containing: tag)
            await t.core?.saveCheckpoint()
        }

        let wb1Frame = NSRect(x: 100, y: 120, width: 920, height: 620)
        let wb2Frame = NSRect(x: 260, y: 160, width: 860, height: 580)
        let wb1 = writer.model.workbenchRouter.ensureWindow(selecting: serverA.id, focus: false)
        wb1.state.selectedNodeID = serverA.id
        wb1.state.selectedSessionID = tab1.id
        wb1.window.setFrame(wb1Frame, display: false)

        let wb2 = writer.model.createAdditionalWorkbenchWindow(selecting: serverA.id, focus: false)
        wb2.state.selectedNodeID = serverA.id
        wb2.state.selectedSessionID = tab2.id
        wb2.window.setFrame(wb2Frame, display: false)

        let ptyIDs = try [h1, h2, h3].map { try XCTUnwrap($0.ptySessionID) }
        let accountID = try XCTUnwrap(writer.model.trustedIdentityProvider.activeAccountID)
        await writer.model.shutdown()
        writer.defaults.removePersistentDomain(forName: writer.suiteName)

        // Verify v2 manifest format: schemaVersion == 2, workbench window records carry NO `tabs` field.
        let store = MacWorkspaceLayoutStore(directory: stateDir)
        let rawData = try Data(contentsOf: store.fileURL(forAccountID: accountID))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: rawData) as? [String: Any])
        XCTAssertEqual(json["schemaVersion"] as? Int, 2)
        let jsonWindows = try XCTUnwrap(json["windows"] as? [[String: Any]])
        XCTAssertEqual(jsonWindows.count, 2)
        for winObj in jsonWindows {
            XCTAssertEqual(winObj["kind"] as? String, "workbench")
            XCTAssertNil(winObj["tabs"], "Workbench window records must not carry tabs")
        }

        // Verify old v1 manifest is ignored cleanly without migration.
        let v1Dir = stateDir.appendingPathComponent("v1-check", isDirectory: true)
        try FileManager.default.createDirectory(at: v1Dir, withIntermediateDirectories: true)
        let v1Store = MacWorkspaceLayoutStore(directory: v1Dir)
        let v1JSON = """
        {"schemaVersion":1,"savedAt":"2026-12-23T00:00:00Z","windows":[]}
        """
        try Data(v1JSON.utf8).write(to: v1Store.fileURL(forAccountID: accountID))
        XCTAssertNil(v1Store.load(forAccountID: accountID), "Legacy schema v1 manifest must be ignored")

        // Cold restore and assert both Workbench windows preserve their distinct selections without cross-talk.
        let readerService = FakeConnectionService(defaultRoute: testRoute)
        for (ptyID, srv) in zip(ptyIDs, [serverA, serverA, serverB]) {
            await insertLivePTY(ptyID: ptyID, serverID: srv.id, into: readerService)
        }
        let reader = try makeHarness(servers: [serverA, serverB], service: readerService, sharedStateDir: stateDir, loggedIn: false)
        defer { cleanupHarness(reader) }

        reader.model.meshController.applyStatus(makeLoggedInStatus(servers: [serverA, serverB]))
        try await waitForAirTTYTerminalState("account activated") {
            reader.model.trustedIdentityProvider.activeAccountID != nil
        }
        await reader.model.coldRestoreTask?.value

        XCTAssertEqual(reader.model.workbenchWindows.count, 2)
        let restored1 = try XCTUnwrap(reader.model.workbenchWindows.last { $0.state.selectedSessionID == tab1.id })
        let restored2 = try XCTUnwrap(reader.model.workbenchWindows.last { $0.state.selectedSessionID == tab2.id })
        XCTAssertEqual(restored1.state.selectedSessionID, tab1.id)
        XCTAssertEqual(restored2.state.selectedSessionID, tab2.id)
        XCTAssertEqual(restored1.window.frame.size.width, wb1Frame.width, accuracy: 2)
        XCTAssertEqual(restored2.window.frame.size.width, wb2Frame.width, accuracy: 2)
        XCTAssertTrue(reader.model.session(byTabID: tab3.id)?.isAwaitingDeferredAttach == true)

        await reader.model.shutdown()
    }
}
