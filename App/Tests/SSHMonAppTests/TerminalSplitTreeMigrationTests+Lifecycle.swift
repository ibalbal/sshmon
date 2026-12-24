import AppKit
import Foundation
import SSHMonTestSupport
import SwiftUI
import XCTest
@testable import SwiftTerm
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

extension TerminalSplitTreeMigrationTests {
    private final class MockMenuItem: NSObject, NSValidatedUserInterfaceItem {
        let action: Selector?
        let tag: Int
        init(action: Selector?, tag: Int = 0) {
            self.action = action
            self.tag = tag
        }
    }

    // MARK: - A8: Focus consistency across shortcuts, router, menus & AppKit firstResponder

    @MainActor
    func testA8_FocusConsistencyAcrossShortcutsRouterMenuActionsAndFirstResponder() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let server = try XCTUnwrap(model.servers.first)
        let controller = try XCTUnwrap(model.workbenchRouter.openTerminal(for: server.id, focus: true))
        defer {
            controller.detachAndClose()
        }

        let remoteID = try XCTUnwrap(model.activeWorkbenchRemoteSessionID(in: controller.state))
        let primary = try XCTUnwrap(model.session(byTabID: remoteID))
        primary.showPreview()
        let container = primary.splitContainer

        // 1. WorkbenchCommandRouter split & adjacent focus & close
        model.workbenchRouter.splitActivePane(axis: .horizontal, in: controller)
        XCTAssertEqual(container.paneCount, 2)
        let pane2 = try XCTUnwrap(container.focusedSession)
        XCTAssertNotEqual(pane2.id, primary.id)

        model.workbenchRouter.splitActivePane(axis: .vertical, in: controller)
        XCTAssertEqual(container.paneCount, 3)
        let pane3 = try XCTUnwrap(container.focusedSession)
        XCTAssertEqual(container.leafIDs, [primary.id, pane2.id, pane3.id])

        model.workbenchRouter.focusAdjacentPane(delta: 1, in: controller)
        XCTAssertEqual(container.focusedSessionID, primary.id)
        model.workbenchRouter.focusAdjacentPane(delta: -1, in: controller)
        XCTAssertEqual(container.focusedSessionID, pane3.id)

        // 2. Menu actions & validation
        XCTAssertTrue(pane3.terminal.validateUserInterfaceItem(MockMenuItem(action: #selector(SSHShellView.sshmonFocusNextPane(_:)))))
        XCTAssertTrue(pane3.terminal.validateUserInterfaceItem(MockMenuItem(action: #selector(SSHShellView.sshmonFocusPreviousPane(_:)))))
        pane3.terminal.sshmonFocusNextPane(nil)
        XCTAssertEqual(container.focusedSessionID, primary.id)
        primary.terminal.sshmonFocusPreviousPane(nil)
        XCTAssertEqual(container.focusedSessionID, pane3.id)

        // 3. AppKit firstResponder & keyboard shortcuts (`⌥⌘→`, `⌥⌘←`, `⌘D`, `⇧⌘D`, `⌘W`)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let hostView = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
        primary.terminal.frame = NSRect(x: 0, y: 0, width: 400, height: 500)
        pane2.terminal.frame = NSRect(x: 400, y: 250, width: 400, height: 250)
        pane3.terminal.frame = NSRect(x: 400, y: 0, width: 400, height: 250)
        hostView.addSubview(primary.terminal)
        hostView.addSubview(pane2.terminal)
        hostView.addSubview(pane3.terminal)
        window.contentView = hostView
        window.makeKeyAndOrderFront(nil)

        // Mouse/responder focus updates splitContainer.focusedSessionID
        XCTAssertTrue(window.makeFirstResponder(pane2.terminal))
        XCTAssertEqual(container.focusedSessionID, pane2.id)
        container.syncInputFocus(windowIsKey: true)
        XCTAssertTrue(pane2.host.inputFocused)
        XCTAssertFalse(pane3.host.inputFocused)

        let optCmdRight = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.command, .option], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "",
            charactersIgnoringModifiers: String(UnicodeScalar(NSRightArrowFunctionKey)!), isARepeat: false, keyCode: 124
        ))
        XCTAssertTrue(pane2.terminal.performKeyEquivalent(with: optCmdRight))
        XCTAssertEqual(container.focusedSessionID, pane3.id)

        let optCmdLeft = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.command, .option], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "",
            charactersIgnoringModifiers: String(UnicodeScalar(NSLeftArrowFunctionKey)!), isARepeat: false, keyCode: 123
        ))
        XCTAssertTrue(window.makeFirstResponder(pane3.terminal))
        XCTAssertTrue(pane3.terminal.performKeyEquivalent(with: optCmdLeft))
        XCTAssertEqual(container.focusedSessionID, pane2.id)

        let cmdD = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "d",
            charactersIgnoringModifiers: "d", isARepeat: false, keyCode: 2
        ))
        XCTAssertTrue(window.makeFirstResponder(pane2.terminal))
        XCTAssertTrue(pane2.terminal.performKeyEquivalent(with: cmdD))
        XCTAssertEqual(container.paneCount, 4)

        let cmdShiftD = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.command, .shift], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "D",
            charactersIgnoringModifiers: "D", isARepeat: false, keyCode: 2
        ))
        let pane4 = try XCTUnwrap(container.focusedSession)
        hostView.addSubview(pane4.terminal)
        XCTAssertTrue(window.makeFirstResponder(pane4.terminal))
        XCTAssertTrue(pane4.terminal.performKeyEquivalent(with: cmdShiftD))
        XCTAssertEqual(container.paneCount, 5)

        // Router closeActiveTabOrWindow closes split panes one by one before closing the tab.
        XCTAssertEqual(model.workbenchRouter.closeActiveTabOrWindow(in: controller), .closedSplitPane)
        XCTAssertEqual(container.paneCount, 4)
        while container.hasSplits {
            XCTAssertEqual(model.workbenchRouter.closeActiveTabOrWindow(in: controller), .closedSplitPane)
        }
        XCTAssertEqual(container.paneCount, 1)
        XCTAssertEqual(model.workbenchRouter.closeActiveTabOrWindow(in: controller), .closedSessionTab(remoteID))

        await model.shutdown()
    }

    // MARK: - A9: Closing primary pane

    @MainActor
    func testA9_ClosingPrimaryPreservesSurvivingCompanionsWithoutResurrectingPrimary() throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "a9-host", host: "203.0.113.18", username: "deploy")
        let primary = SSHTerminalSession(server: server, isDemo: false, appearanceStore: makeTestAppearanceStore())
        defer { primary.stop() }

        let comp1 = try XCTUnwrap(primary.splitRight())
        let comp2 = try XCTUnwrap(primary.splitContainer.split(axis: .vertical, from: comp1.id))
        let container = primary.splitContainer
        primary.tabState.status = .connected
        comp1.tabState.status = .connected
        comp2.tabState.status = .connected

        primary.splitContainer.requestClosePane(primary.id)
        XCTAssertFalse(container.contains(primary.id))
        XCTAssertEqual(container.leafIDs, [comp1.id, comp2.id])
        XCTAssertEqual(container.focusedSessionID, comp1.id)
        XCTAssertNotEqual(primary.status, .connected)
        XCTAssertEqual(comp1.status, .connected)
        XCTAssertEqual(comp2.status, .connected)

        // Splitting from closed primary must be rejected.
        XCTAssertNil(container.split(axis: .horizontal, from: primary.id))
        XCTAssertEqual(container.leafIDs, [comp1.id, comp2.id])

        // Close comp2 down to single surviving comp1; stopping single pane must never resurrect closed primary.
        primary.splitContainer.requestClosePane(comp2.id)
        XCTAssertEqual(container.leafIDs, [comp1.id])
        comp1.stopSinglePane()
        XCTAssertEqual(container.leafIDs, [comp1.id])
        XCTAssertTrue(container.displaySession === comp1)
        XCTAssertFalse(container.contains(primary.id))
    }

    // MARK: - A10: Closing non-primary pane & tab-close boundary

    @MainActor
    func testA10_ClosingNonPrimaryMovesFocusToSiblingEdgeAndOnlyLastPaneClosesTab() throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "a10-host", host: "203.0.113.19", username: "deploy")
        let paneA = SSHTerminalSession(server: server, isDemo: true, appearanceStore: makeTestAppearanceStore())
        paneA.showPreview()
        defer { paneA.stop() }

        var closeTabCount = 0
        paneA.onTabShortcut = { action in
            if action == .closeCurrentTab { closeTabCount += 1 }
        }

        let container = paneA.splitContainer
        let paneB = try XCTUnwrap(container.split(axis: .horizontal, from: paneA.id))
        let paneC = try XCTUnwrap(container.split(axis: .vertical, from: paneB.id))
        let paneD = try XCTUnwrap(container.split(axis: .horizontal, from: paneB.id))
        // Tree: H(A, V(H(B, D), C)); leaves = [A, B, D, C]
        XCTAssertEqual(container.leafIDs, [paneA.id, paneB.id, paneD.id, paneC.id])

        // Closing C (second child of V) moves focus to last leaf of surviving first sibling H(B, D) -> D!
        paneA.splitContainer.requestClosePane(paneC.id)
        XCTAssertEqual(closeTabCount, 0)
        XCTAssertEqual(container.leafIDs, [paneA.id, paneB.id, paneD.id])
        XCTAssertEqual(container.focusedSessionID, paneD.id)

        // Closing B (first child of H(B, D)) moves focus to first leaf of surviving second sibling -> D!
        paneA.splitContainer.requestClosePane(paneB.id)
        XCTAssertEqual(closeTabCount, 0)
        XCTAssertEqual(container.leafIDs, [paneA.id, paneD.id])
        XCTAssertEqual(container.focusedSessionID, paneD.id)

        // Closing D leaves only A; tab must still NOT close!
        paneA.splitContainer.requestClosePane(paneD.id)
        XCTAssertEqual(closeTabCount, 0)
        XCTAssertEqual(container.leafIDs, [paneA.id])
        XCTAssertEqual(container.focusedSessionID, paneA.id)

        // Closing the final remaining pane triggers closeCurrentTab!
        paneA.splitContainer.requestClosePane(paneA.id)
        XCTAssertEqual(closeTabCount, 1)
    }

    // MARK: - A11: Broadcast input & shell command delivery

    @MainActor
    func testA11_BroadcastInputAndCommandDeliverOncePerTargetWithoutEchoingSource() async throws {
        _ = NSApplication.shared
        let service = FakeConnectionService(defaultRoute: testRoute)
        let server = ServerDefinition(name: "a11-host", host: "203.0.113.20", username: "deploy")
        let primary = SSHTerminalSession(
            server: server,
            isDemo: false,
            connectionService: service,
            appearanceStore: makeTestAppearanceStore()
        )
        primary.shellIntegrationAutoInject = false
        defer { primary.stop() }

        let ptyPrimary = try await openAirTTYTestTerminal(primary, using: service, route: testRoute)
        let comp1 = try XCTUnwrap(primary.splitRight())
        comp1.shellIntegrationAutoInject = false
        let pty1 = try await nextAirTTYTestEvent(service.openedPTYHandles, "comp1 PTY open")
        await service.emitRouteUpdate(testRoute, forSession: pty1.sessionID)
        await service.emitStateUpdate(.connected, forSession: pty1.sessionID)
        try await waitForAirTTYTerminalState("comp1 connected") { comp1.status == .connected }

        let comp2 = try XCTUnwrap(primary.splitDown())
        comp2.shellIntegrationAutoInject = false
        let pty2 = try await nextAirTTYTestEvent(service.openedPTYHandles, "comp2 PTY open")
        await service.emitRouteUpdate(testRoute, forSession: pty2.sessionID)
        await service.emitStateUpdate(.connected, forSession: pty2.sessionID)
        try await waitForAirTTYTerminalState("comp2 connected") { comp2.status == .connected }

        let container = primary.splitContainer
        container.setBroadcastInputEnabled(true)
        XCTAssertTrue(container.isBroadcastInputEnabled)

        // Emit first output so startup settles on all panes.
        for handle in [ptyPrimary, pty1, pty2] {
            handle.emitOutput("$ ")
        }
        try await waitForAirTTYTerminalState("all panes settled") {
            primary.canSubmitShellCommand && comp1.canSubmitShellCommand && comp2.canSubmitShellCommand
        }

        // Raw interactive bytes dispatched from primary -> every pane receives ONCE without double delivery.
        let (allWrites, writeReceipt) = AsyncStream<(Int, Data)>.makeStream()
        defer { writeReceipt.finish() }
        ptyPrimary.setWriteAction { writeReceipt.yield((0, $0)) }
        pty1.setWriteAction { writeReceipt.yield((1, $0)) }
        pty2.setWriteAction { writeReceipt.yield((2, $0)) }

        let payload = Data("whoami\r".utf8)
        primary.terminal.dispatchInteractiveInput(.bytes(payload), recordActivity: true)
        try await nextAirTTYTestEvent(allWrites, "broadcast bytes delivered", timeout: .seconds(3), matching: { _ -> Void? in
            (ptyPrimary.writtenData.contains(payload)
                && pty1.writtenData.contains(payload)
                && pty2.writtenData.contains(payload)) ? () : nil
        })
        XCTAssertEqual(ptyPrimary.writtenData.filter { $0 == payload }.count, 1)
        XCTAssertEqual(pty1.writtenData.filter { $0 == payload }.count, 1)
        XCTAssertEqual(pty2.writtenData.filter { $0 == payload }.count, 1)

        // Broadcast shell command delivers exactly once to every pane without re-entrant duplication.
        let expectedCmd = Data("echo ok\r".utf8)
        container.broadcastShellCommand("echo ok", execute: true)
        try await nextAirTTYTestEvent(allWrites, "broadcast shell command delivered", timeout: .seconds(3), matching: { _ -> Void? in
            (ptyPrimary.writtenData.contains(expectedCmd)
                && pty1.writtenData.contains(expectedCmd)
                && pty2.writtenData.contains(expectedCmd)) ? () : nil
        })
        XCTAssertEqual(ptyPrimary.writtenData.filter { $0 == expectedCmd }.count, 1)
        XCTAssertEqual(pty1.writtenData.filter { $0 == expectedCmd }.count, 1)
        XCTAssertEqual(pty2.writtenData.filter { $0 == expectedCmd }.count, 1)
    }

    // MARK: - A12: Single-pane disables broadcast & control consistency

    @MainActor
    func testA12_SinglePaneDisablesBroadcastAndKeepsControlsConsistent() throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "a12-host", host: "203.0.113.21", username: "deploy")
        let primary = SSHTerminalSession(server: server, isDemo: true, appearanceStore: makeTestAppearanceStore())
        defer { primary.stop() }

        let container = primary.splitContainer
        XCTAssertFalse(container.hasSplits)
        container.setBroadcastInputEnabled(true)
        XCTAssertFalse(container.isBroadcastInputEnabled)
        container.toggleBroadcastInput()
        XCTAssertFalse(container.isBroadcastInputEnabled)
        XCTAssertEqual(primary.terminal.isBroadcastInputActiveProvider?(), false)

        let comp = try XCTUnwrap(primary.splitRight())
        container.toggleBroadcastInput()
        XCTAssertTrue(container.isBroadcastInputEnabled)
        XCTAssertEqual(primary.terminal.isBroadcastInputActiveProvider?(), true)
        XCTAssertEqual(comp.terminal.isBroadcastInputActiveProvider?(), true)

        primary.splitContainer.requestClosePane(comp.id)
        XCTAssertFalse(container.hasSplits)
        XCTAssertFalse(container.isBroadcastInputEnabled)
        XCTAssertEqual(primary.terminal.isBroadcastInputActiveProvider?(), false)
        container.setBroadcastInputEnabled(true)
        XCTAssertFalse(container.isBroadcastInputEnabled)
    }

    // MARK: - A13: Lifecycle cleanup, weak deallocation & no double stop

    @MainActor
    func testA13_CloseAndStopAllDeallocateCompanionsWithoutDoubleStop() throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "a13-host", host: "203.0.113.22", username: "deploy")
        let primary = SSHTerminalSession(server: server, isDemo: false, appearanceStore: makeTestAppearanceStore())
        defer { primary.stop() }

        var comp1StopCalls = 0
        var comp2StopCalls = 0
        weak var weakComp1: SSHTerminalSession?
        weak var weakComp2: SSHTerminalSession?

        try autoreleasepool {
            let comp1 = try XCTUnwrap(primary.splitRight())
            let comp2 = try XCTUnwrap(primary.splitDown())
            weakComp1 = comp1
            weakComp2 = comp2
            comp1.onCleanupEphemeralPortForwards = { comp1StopCalls += 1 }
            comp2.onCleanupEphemeralPortForwards = { comp2StopCalls += 1 }

            primary.splitContainer.requestClosePane(comp1.id)
            XCTAssertNil(comp1.owningSplitContainer)
            XCTAssertFalse(primary.splitContainer.companions.contains(where: { $0.id == comp1.id }))
            XCTAssertEqual(comp1StopCalls, 1)
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        XCTAssertNil(weakComp1, "Closed companion session must deallocate with zero retain cycles")

        // Stopping all companions stops comp2 once and never re-stops already-closed comp1.
        autoreleasepool {
            primary.splitContainer.stopAllCompanionsAndReset()
            XCTAssertTrue(primary.splitContainer.companions.isEmpty)
            XCTAssertEqual(primary.splitContainer.leafIDs, [primary.id])
            XCTAssertEqual(comp1StopCalls, 1, "Closed companion must never be stopped a second time")
            XCTAssertEqual(comp2StopCalls, 1)
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        XCTAssertNil(weakComp2, "Reset companion session must deallocate with zero retain cycles")

        // Repeated stop() must not double-stop any previously owned companion.
        primary.stop()
        XCTAssertEqual(comp1StopCalls, 1)
        XCTAssertEqual(comp2StopCalls, 1)
    }

    // MARK: - A14: Split tree Codable round-trip & invalid JSON rejection

    @MainActor
    func testA14_SplitTreeCodableRoundTripAndInvalidLayoutRejection() throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "a14-host", host: "203.0.113.23", username: "deploy")
        let primary = SSHTerminalSession(server: server, isDemo: true, appearanceStore: makeTestAppearanceStore())
        defer { primary.stop() }

        let container = primary.splitContainer
        let pane2 = try XCTUnwrap(container.split(axis: .horizontal))
        _ = try XCTUnwrap(container.split(axis: .vertical, from: pane2.id))
        guard case .split(let rootID, _, _, .split(let childID, _, _, _, _), _) = try XCTUnwrap(container.rootNode) else {
            return XCTFail("Expected nested split")
        }
        container.updateRatio(splitID: rootID, ratio: 0.35)
        container.updateRatio(splitID: childID, ratio: 0.72)
        container.focus(pane2.id, makeFirstResponder: false)

        let encoded = try JSONEncoder().encode(container.splitTree)
        let decoded = try JSONDecoder().decode(TerminalSplitTree.self, from: encoded)
        XCTAssertEqual(decoded, container.splitTree)
        XCTAssertEqual(decoded.focused, pane2.id)

        // Reject invalid payloads: missing focus, unknown focus, duplicate leaf, duplicate splitID, out-of-range ratios, >8 leaves.
        struct RawTree: Encodable {
            let root: TerminalSplitTree.Node
            let focused: TerminalPaneID?
        }
        let a = TerminalPaneID(), b = TerminalPaneID(), s1 = UUID(), s2 = UUID()
        func makeNineLeafNode() -> TerminalSplitTree.Node {
            var node = TerminalSplitTree.Node.leaf(TerminalPaneID())
            for _ in 0..<8 {
                node = .split(id: UUID(), axis: .horizontal, first: node, second: .leaf(TerminalPaneID()), ratio: 0.5)
            }
            return node
        }
        let nineNode = makeNineLeafNode()
        let firstOfNine: TerminalPaneID = {
            var cur = nineNode
            while case .split(_, _, let first, _, _) = cur { cur = first }
            if case .leaf(let id) = cur { return id }
            return a
        }()

        let invalidPayloads: [RawTree] = [
            RawTree(root: .leaf(a), focused: nil),
            RawTree(root: .leaf(a), focused: b),
            RawTree(root: .split(id: s1, axis: .horizontal, first: .leaf(a), second: .leaf(a), ratio: 0.5), focused: a),
            RawTree(
                root: .split(
                    id: s1, axis: .horizontal, first: .leaf(a),
                    second: .split(id: s1, axis: .vertical, first: .leaf(b), second: .leaf(TerminalPaneID()), ratio: 0.5),
                    ratio: 0.5
                ),
                focused: a
            ),
            RawTree(root: .split(id: s2, axis: .horizontal, first: .leaf(a), second: .leaf(b), ratio: 0.05), focused: a),
            RawTree(root: .split(id: s2, axis: .horizontal, first: .leaf(a), second: .leaf(b), ratio: 0.95), focused: a),
            RawTree(root: nineNode, focused: firstOfNine),
        ]
        for invalid in invalidPayloads {
            let data = try JSONEncoder().encode(invalid)
            XCTAssertThrowsError(try JSONDecoder().decode(TerminalSplitTree.self, from: data))
        }
    }
}
