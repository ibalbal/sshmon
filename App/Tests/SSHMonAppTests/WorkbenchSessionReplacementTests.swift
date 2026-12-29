import AppKit
import XCTest
import SSHMonTestSupport
@testable import SSHMonApp
@testable import SSHMonCore

/// SESSION-list rework 1: "New Shell" swaps a leaf in place through the split
/// container, and a tab's identity never names a pane.
extension MacColdRestoreAndLifecycleTests {
    private var localMac: UUID { WorkbenchNodeItem.localMacNodeID }

    private func demoLocalTab(panes count: Int) async throws -> (AppModel, TerminalSplitContainer<LocalPTYSession>) {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let controller = model.makeWorkbenchWindow()
        model.launchWorkbenchSession(.init(nodeID: localMac, directory: "/tmp", preset: .loginShell, customCommand: ""),
                                     in: controller)
        let tab = try XCTUnwrap(controller.state.selectedSessionID.flatMap { model.workbenchApp.localTabs[$0] })
        while tab.paneCount < count { XCTAssertNotNil(tab.split(axis: .horizontal, from: tab.leafIDs.last)) }
        for pane in tab.panes { await pane.waitForLaunchSettlement() }
        return (model, tab)
    }

    func testNewShellReplacesPaneOfFullSplitInPlace() async throws {
        let (model, tab) = try await demoLocalTab(panes: TerminalSplitTree.maxLeaves)
        let before = tab.leafIDs
        let tree = tab.splitTree
        let old = before[3]

        try await model.startShellReplacing(.init(tabID: tab.id, paneID: old), on: localMac, in: nil)

        XCTAssertEqual(tab.paneCount, TerminalSplitTree.maxLeaves, "Replacing must not need a ninth pane")
        let fresh = tab.leafIDs[3]
        XCTAssertFalse(before.contains(fresh))
        XCTAssertEqual(tab.leafIDs.enumerated().filter { $0.offset != 3 }.map(\.element),
                       before.enumerated().filter { $0.offset != 3 }.map(\.element))
        var expected = tree
        XCTAssertTrue(expected.replaceLeaf(old, with: fresh))
        XCTAssertEqual(tab.splitTree.root, expected.root, "Same slot, same layout")
        XCTAssertEqual(tab.displaySession.id, fresh)
        XCTAssertTrue(model.workbenchApp.localTabs[tab.id] === tab)
        await model.shutdown()
    }

    func testReopeningReplacedFirstPaneKeepsItsFormerTab() async throws {
        let (model, tab) = try await demoLocalTab(panes: 3)
        let ids = tab.leafIDs
        try await model.startShellReplacing(.init(tabID: tab.id, paneID: ids[0]), on: localMac, in: nil)
        let fresh = tab.leafIDs[0]

        // "View last screen" on the replaced pane reopens its archive identity as a tab.
        let reopenedID = model.restoreLocalLeaf(.init(sessionID: ids[0], serverID: localMac, isLocal: true, instanceNumber: 1,
            splitPaneSlot: 0, localDirectory: "/tmp", checkpointRead: nil, openIntent: .new,
            restorationMode: .historyOnly, ptySessionID: nil), trigger: .request)

        let app = model.workbenchApp
        XCTAssertEqual(app.localTabs.count, 2)
        XCTAssertTrue(app.localTabs[tab.id] === tab)
        XCTAssertEqual(tab.leafIDs, [fresh, ids[1], ids[2]], "The other panes stay in their tab")
        let reopened = try XCTUnwrap(reopenedID.flatMap { app.localTabs[$0] })
        XCTAssertFalse(reopened === tab)
        XCTAssertTrue(app.localTab(containingPane: ids[0]) === reopened)
        let paneIDs = app.localTabs.values.flatMap(\.leafIDs)
        XCTAssertEqual(Set(paneIDs).count, paneIDs.count)
        XCTAssertTrue(Set(app.localTabs.keys.map(\.rawValue)).isDisjoint(with: paneIDs.map(\.rawValue)),
                      "A tab identity never names a pane")
        XCTAssertEqual(app.localSessions.map(\.id).count, Set(app.localSessions.map(\.id)).count)
        XCTAssertEqual(Set(app.localSessions.map(\.id)), Set(app.localTabs.keys))
        await model.shutdown()
    }

    func testReplacedLayoutColdRestoresToNewLeaf() async throws {
        let (model, tab) = try await demoLocalTab(panes: 3)
        let old = tab.leafIDs[0]
        try await model.startShellReplacing(.init(tabID: tab.id, paneID: old), on: localMac, in: nil)
        let record = try XCTUnwrap(tab.layoutRecord)
        XCTAssertEqual(record.leaves.map(\.sessionID), tab.leafIDs)
        XCTAssertFalse(record.leaves.contains { $0.sessionID == old })
        XCTAssertEqual(record.tabID, tab.id)

        let reader = AppModel(isDemo: true)
        reader.restoreLocalTab(.init(tabID: record.tabID, serverID: localMac, isLocal: true, isForeground: true,
            splitTree: record.splitTree, leaves: record.leaves.enumerated().map { index, leaf in
                .init(sessionID: leaf.sessionID, serverID: localMac, isLocal: true, instanceNumber: 1,
                      splitPaneSlot: index, localDirectory: leaf.localDirectory, checkpointRead: nil,
                      openIntent: .new, restorationMode: .historyOnly, ptySessionID: nil)
            }))
        let restored = try XCTUnwrap(reader.workbenchApp.localTabs[record.tabID])
        XCTAssertEqual(restored.leafIDs, tab.leafIDs)
        XCTAssertEqual(restored.splitTree, record.splitTree)
        await reader.shutdown()
        await model.shutdown()
    }

    /// The row's close action comes from the Directory and closes that row's pane,
    /// not whichever pane of the tab has focus.
    func testClosingRowClosesItsOwnPaneNotTheFocusedOne() async throws {
        _ = NSApplication.shared
        let h = try makeIsolatedTestHarness(servers: [])
        scheduleDirectoryCleanup(h.stateDir)
        let model = h.model
        func pane() -> LocalPTYSession {
            LocalPTYSession(request: .init(nodeID: localMac, directory: "/tmp", preset: .loginShell, customCommand: ""),
                            isDemo: true, isDark: true, defaults: h.defaults,
                            appearanceStore: model.terminalAppearanceStore, connectionService: nil,
                            localPTYLauncher: nil, checkpoints: model.terminalCheckpointStore)
        }
        let first = pane()
        let second = pane()
        let tabID = TerminalTabID()
        model.registerLocalPTYSession(first, as: tabID)
        let tab = try XCTUnwrap(model.workbenchApp.localTabs[tabID])
        var tree = TerminalSplitTree(leaf: first.id)
        tree.split(first.id, axis: .horizontal, inserting: second.id)
        tab.restoreSplitLayout(tree: tree, companions: [second])
        for item in [first, second] {
            item.start()
            await item.waitForLaunchSettlement()
        }
        tab.focus(second.id, makeFirstResponder: false)
        let row = try XCTUnwrap(model.directoryRows.first { $0.openTab?.paneID == first.id })
        XCTAssertEqual(row.openTab?.tabID, tabID, "A local row names its tab and its pane")
        let commands = model.commands(for: row, in: nil)
        XCTAssertEqual(Set(commands.map(\.action)), row.actions)
        XCTAssertTrue(row.actions.contains(.closeDisplay))

        try await model.manage(.closeDisplay, target: model.managementTarget(row))

        XCTAssertEqual(tab.leafIDs, [second.id])
        XCTAssertTrue(model.workbenchApp.localTabs[tabID] === tab)
        await model.shutdown()
    }
}
