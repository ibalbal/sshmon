import AppKit
import Foundation
import SSHMonTestSupport
import SwiftUI
import XCTest
@testable import SwiftTerm
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class TerminalSplitTreeMigrationTests: XCTestCase {

    private final class MockMenuItem: NSObject, NSValidatedUserInterfaceItem {
        let action: Selector?
        let tag: Int
        init(action: Selector?, tag: Int = 0) {
            self.action = action
            self.tag = tag
        }
    }

    private let testRoute = AirTTYRoute(
        kind: .direct,
        engine: .sshcore,
        rttMs: 8,
        observedAt: Date(timeIntervalSince1970: 1_765_171_200)
    )

    // MARK: - A1: Single-leaf initialization

    @MainActor
    func testA1_InitialSingleLeafMatchesPrimaryAndFocused() {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "a1-host", host: "203.0.113.10", username: "deploy")
        let primary = SSHTerminalSession(server: server, isDemo: true, appearanceStore: makeTestAppearanceStore())
        defer { primary.stop() }

        let container = primary.splitContainer
        XCTAssertEqual(container.splitTree, TerminalSplitTree(leaf: primary.id))
        XCTAssertEqual(container.rootNode, .leaf(primary.id))
        XCTAssertEqual(container.leafIDs, [primary.id])
        XCTAssertEqual(container.focusedSessionID, primary.id)
        XCTAssertTrue(container.focusedSession === primary)
        XCTAssertTrue(container.displaySession === primary)
        XCTAssertEqual(container.paneCount, 1)
        XCTAssertFalse(container.hasSplits)
        XCTAssertTrue(container.canSplit)
        XCTAssertTrue(container.contains(primary.id))
        XCTAssertFalse(container.contains(UUID()))
    }

    // MARK: - A2: Horizontal & vertical splits

    @MainActor
    func testA2_HorizontalAndVerticalSplitsPreserveReadingOrderAxesAndFocus() throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "a2-host", host: "203.0.113.11", username: "deploy")
        let primary = SSHTerminalSession(server: server, isDemo: true, appearanceStore: makeTestAppearanceStore())
        primary.showPreview()
        defer { primary.stop() }

        let container = primary.splitContainer
        let right = try XCTUnwrap(container.split(axis: .horizontal))
        XCTAssertEqual(container.leafIDs, [primary.id, right.id])
        XCTAssertEqual(container.panes.map(\.id), [primary.id, right.id])
        XCTAssertEqual(container.focusedSessionID, right.id)
        XCTAssertTrue(container.focusedSession === right)

        guard case .split(let rootID, let rootAxis, .leaf(let firstLeaf), .leaf(let secondLeaf), let rootRatio) = try XCTUnwrap(container.rootNode) else {
            return XCTFail("Expected horizontal split at root")
        }
        XCTAssertEqual(rootAxis, .horizontal)
        XCTAssertEqual(firstLeaf, primary.id)
        XCTAssertEqual(secondLeaf, right.id)
        XCTAssertEqual(rootRatio, 0.5, accuracy: 1e-9)

        let bottomRight = try XCTUnwrap(container.split(axis: .vertical, from: right.id))
        XCTAssertEqual(container.leafIDs, [primary.id, right.id, bottomRight.id])
        XCTAssertEqual(container.panes.map(\.id), [primary.id, right.id, bottomRight.id])
        XCTAssertEqual(container.focusedSessionID, bottomRight.id)

        guard case .split(
            let outerID,
            .horizontal,
            .leaf(let leftID),
            .split(_, .vertical, .leaf(let topRightID), .leaf(let botRightID), let childRatio),
            _
        ) = try XCTUnwrap(container.rootNode) else {
            return XCTFail("Expected horizontal -> vertical nested split tree")
        }
        XCTAssertEqual(outerID, rootID)
        XCTAssertEqual(leftID, primary.id)
        XCTAssertEqual(topRightID, right.id)
        XCTAssertEqual(botRightID, bottomRight.id)
        XCTAssertEqual(childRatio, 0.5, accuracy: 1e-9)
    }

    // MARK: - A3: Asymmetric nested geometric neighbor vs reading-order cycling

    @MainActor
    func testA3_AsymmetricNestedGeometricNeighborMatchesSharedTreeWhileNextPrevStayReadingOrder() throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "a3-host", host: "203.0.113.12", username: "deploy")
        let paneA = SSHTerminalSession(server: server, isDemo: true, appearanceStore: makeTestAppearanceStore())
        paneA.showPreview()
        defer { paneA.stop() }

        let container = paneA.splitContainer
        let paneB = try XCTUnwrap(container.split(axis: .horizontal, from: paneA.id))
        let paneC = try XCTUnwrap(container.split(axis: .vertical, from: paneB.id))

        guard case .split(_, .horizontal, .leaf(paneA.id), .split(let childSplitID, .vertical, _, _, _), _) = try XCTUnwrap(container.rootNode) else {
            return XCTFail("Expected nested vertical split on right branch")
        }
        container.updateRatio(splitID: childSplitID, ratio: 0.2)
        let paneD = try XCTUnwrap(container.split(axis: .horizontal, from: paneC.id))

        let tree = container.splitTree
        let allIDs = [paneA.id, paneB.id, paneC.id, paneD.id]
        let allDirections: [TerminalSplitTree.Direction] = [.left, .right, .up, .down]
        for id in allIDs {
            for dir in allDirections {
                XCTAssertEqual(
                    container.neighbor(of: id, direction: dir),
                    tree.neighbor(of: id, dir),
                    "Container geometric neighbor must match TerminalSplitTree.neighbor for \(dir)"
                )
            }
        }

        // At ratio 0.2, C occupies 80% of the right height, so A -> right selects C.
        XCTAssertEqual(container.neighbor(of: paneA.id, direction: .right), paneC.id)
        XCTAssertEqual(container.neighbor(of: paneD.id, direction: .left), paneC.id)
        XCTAssertEqual(container.neighbor(of: paneC.id, direction: .up), paneB.id)
        XCTAssertEqual(container.neighbor(of: paneB.id, direction: .down), paneC.id)
        XCTAssertNil(container.neighbor(of: paneA.id, direction: .left))
        XCTAssertNil(container.neighbor(of: paneB.id, direction: .right))

        // Shift ratio to 0.8 -> B now occupies 80% of the right height, so A -> right selects B.
        container.updateRatio(splitID: childSplitID, ratio: 0.8)
        XCTAssertEqual(container.neighbor(of: paneA.id, direction: .right), paneB.id)

        container.focus(paneA.id, makeFirstResponder: false)
        XCTAssertEqual(container.neighbor(direction: .right), paneB.id)
        container.focus(paneB.id, makeFirstResponder: false)
        XCTAssertNil(container.neighbor(direction: .right))
        XCTAssertEqual(container.focusedSessionID, paneB.id)

        // Reading-order wrap-around (`focusNextPane` / `focusPreviousPane`) remains independent of geometry.
        XCTAssertEqual(container.leafIDs, [paneA.id, paneB.id, paneC.id, paneD.id])
        container.focus(paneD.id, makeFirstResponder: false)
        container.focusNextPane()
        XCTAssertEqual(container.focusedSessionID, paneA.id)
        container.focusPreviousPane()
        XCTAssertEqual(container.focusedSessionID, paneD.id)
        container.focusPreviousPane()
        XCTAssertEqual(container.focusedSessionID, paneC.id)
    }

    // MARK: - A4: 8-leaf cap, invalid target & duplicate UUID guard (zero orphans)

    @MainActor
    func testA4_EightLeafCapAndInvalidOrDuplicateSplitsCreateZeroOrphanCompanions() throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "a4-host", host: "203.0.113.13", username: "deploy")
        let primary = SSHTerminalSession(server: server, isDemo: true, appearanceStore: makeTestAppearanceStore())
        primary.showPreview()
        defer { primary.stop() }

        let container = primary.splitContainer
        XCTAssertEqual(TerminalSplitTree.maxLeaves, 8)

        var factoryCalls = 0
        primary.crossServerSessionFactory = { resolvedServer, _, explicitID in
            factoryCalls += 1
            return SSHTerminalSession(id: explicitID ?? UUID(), server: resolvedServer, isDemo: true, appearanceStore: primary.appearanceStore)
        }

        // Invalid explicit target must be rejected BEFORE calling companion factory.
        XCTAssertNil(container.split(axis: .horizontal, from: UUID()))
        XCTAssertEqual(factoryCalls, 0)
        XCTAssertEqual(container.paneCount, 1)
        XCTAssertTrue(container.companions.isEmpty)

        // Duplicate UUID matching primary must be rejected without wiring, starting, or storing.
        var duplicatePrimary: SSHTerminalSession?
        primary.crossServerSessionFactory = { resolvedServer, _, _ in
            factoryCalls += 1
            let dup = SSHTerminalSession(id: primary.id, server: resolvedServer, isDemo: true, appearanceStore: primary.appearanceStore)
            duplicatePrimary = dup
            return dup
        }
        XCTAssertNil(container.split(axis: .horizontal))
        XCTAssertEqual(container.paneCount, 1)
        XCTAssertTrue(container.companions.isEmpty)
        XCTAssertEqual(container.focusedSessionID, primary.id)
        XCTAssertNil(duplicatePrimary?.owningSplitContainer)
        XCTAssertFalse(duplicatePrimary?.hasStarted ?? true)

        // Restore normal factory and split up to 8 leaves (7 companions).
        factoryCalls = 0
        primary.crossServerSessionFactory = { resolvedServer, _, explicitID in
            factoryCalls += 1
            return SSHTerminalSession(id: explicitID ?? UUID(), server: resolvedServer, isDemo: true, appearanceStore: primary.appearanceStore)
        }

        var created: [SSHTerminalSession] = []
        for idx in 0..<7 {
            let pane = try XCTUnwrap(container.split(axis: idx.isMultiple(of: 2) ? .horizontal : .vertical))
            created.append(pane)
        }
        XCTAssertEqual(factoryCalls, 7)
        XCTAssertEqual(container.paneCount, 8)
        XCTAssertEqual(container.companions.count, 7)
        XCTAssertFalse(container.canSplit)

        // 9th pane request MUST be rejected BEFORE calling factory (counter remains 7, never 8).
        XCTAssertNil(container.split(axis: .horizontal))
        XCTAssertNil(container.split(axis: .vertical, from: primary.id))
        XCTAssertEqual(factoryCalls, 7, "9th pane must be rejected before creating a companion session")
        XCTAssertEqual(container.paneCount, 8)
        XCTAssertEqual(container.companions.count, 7)

        // Close one companion, then verify duplicate UUID matching an existing surviving companion is rejected.
        let survivor = created[0]
        primary.requestCloseSplitPane(created[6].id)
        XCTAssertEqual(container.paneCount, 7)

        var duplicateCompanion: SSHTerminalSession?
        primary.crossServerSessionFactory = { resolvedServer, _, _ in
            let dup = SSHTerminalSession(id: survivor.id, server: resolvedServer, isDemo: true, appearanceStore: primary.appearanceStore)
            duplicateCompanion = dup
            return dup
        }
        XCTAssertNil(container.split(axis: .horizontal))
        XCTAssertEqual(container.paneCount, 7)
        XCTAssertEqual(container.companions.count, 6)
        XCTAssertNil(duplicateCompanion?.owningSplitContainer)
        XCTAssertFalse(duplicateCompanion?.hasStarted ?? true)

        // Close primary and verify reusing closed primary's UUID is also rejected cleanly.
        primary.requestCloseSplitPane(primary.id)
        XCTAssertEqual(container.paneCount, 6)
        primary.crossServerSessionFactory = { resolvedServer, _, _ in
            SSHTerminalSession(id: primary.id, server: resolvedServer, isDemo: true, appearanceStore: primary.appearanceStore)
        }
        XCTAssertNil(container.split(axis: .horizontal))
        XCTAssertEqual(container.paneCount, 6)
    }

    // MARK: - A5: Ratio boundaries & single-divider reset

    @MainActor
    func testA5_RatioBoundariesAndSingleDividerReset() throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "a5-host", host: "203.0.113.14", username: "deploy")
        let primary = SSHTerminalSession(server: server, isDemo: true, appearanceStore: makeTestAppearanceStore())
        defer { primary.stop() }

        let container = primary.splitContainer
        let pane2 = try XCTUnwrap(container.split(axis: .horizontal))
        _ = try XCTUnwrap(container.split(axis: .vertical, from: pane2.id))

        guard case .split(let rootID, _, _, .split(let childID, _, _, _, _), _) = try XCTUnwrap(container.rootNode) else {
            return XCTFail("Expected nested split")
        }

        func ratios() throws -> (Double, Double) {
            guard case .split(_, _, _, .split(_, _, _, _, let cRatio), let rRatio) = try XCTUnwrap(container.rootNode) else {
                XCTFail("Expected nested split")
                return (0, 0)
            }
            return (rRatio, cRatio)
        }

        // Clamp bounds: 0.1 and 0.9
        container.updateRatio(splitID: rootID, ratio: 0.01)
        container.updateRatio(splitID: childID, ratio: 0.99)
        var pair = try ratios()
        XCTAssertEqual(pair.0, 0.1, accuracy: 1e-9)
        XCTAssertEqual(pair.1, 0.9, accuracy: 1e-9)

        // Non-finite inputs reset that split to 0.5
        for nonFinite in [Double.nan, Double.infinity, -Double.infinity] {
            container.updateRatio(splitID: rootID, ratio: 0.32)
            container.updateRatio(splitID: rootID, ratio: nonFinite)
            pair = try ratios()
            XCTAssertEqual(pair.0, 0.5, accuracy: 1e-9)
            XCTAssertEqual(pair.1, 0.9, accuracy: 1e-9, "Non-finite root ratio must not alter child ratio")
        }

        // Single-divider double-click reset MUST reset ONLY the target divider, NOT equalize the tree.
        container.updateRatio(splitID: rootID, ratio: 0.25)
        container.updateRatio(splitID: childID, ratio: 0.78)
        container.focus(pane2.id, makeFirstResponder: false)
        container.resetRatio(splitID: rootID)
        pair = try ratios()
        XCTAssertEqual(pair.0, 0.5, accuracy: 1e-9)
        XCTAssertEqual(pair.1, 0.78, accuracy: 1e-9, "resetRatio(splitID:) must NOT call equalize() on sibling/nested dividers")
        XCTAssertEqual(container.focusedSessionID, pane2.id)

        // Resetting only childID restores childID to 0.5 while leaving rootID untouched.
        container.updateRatio(splitID: rootID, ratio: 0.22)
        container.resetRatio(splitID: childID)
        pair = try ratios()
        XCTAssertEqual(pair.0, 0.22, accuracy: 1e-9, "resetRatio(childID) must NOT alter root ratio")
        XCTAssertEqual(pair.1, 0.5, accuracy: 1e-9)
        XCTAssertEqual(container.focusedSessionID, pane2.id)
    }

    // MARK: - A6: Same-host split CWD inheritance

    @MainActor
    func testA6_SameHostSplitInheritsCurrentlyFocusedPaneWorkingDirectory() throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "a6-host", host: "203.0.113.15", username: "deploy")
        let primary = SSHTerminalSession(server: server, isDemo: true, appearanceStore: makeTestAppearanceStore())
        primary.showPreview()
        defer { primary.stop() }

        primary.publishVerifiedDirectory("/srv/app")
        let pane2 = try XCTUnwrap(primary.splitRight())
        XCTAssertEqual(pane2.ownWorkingDirectoryForNewTab, "/srv/app")

        pane2.publishVerifiedDirectory("/var/log/api")
        XCTAssertEqual(primary.currentWorkingDirectoryForNewTab, "/var/log/api")

        // Splitting with pane2 focused inherits pane2's CWD, not primary's.
        let pane3 = try XCTUnwrap(primary.splitDown())
        XCTAssertEqual(pane3.ownWorkingDirectoryForNewTab, "/var/log/api")

        // Focusing back to primary and splitting inherits primary's CWD.
        primary.splitContainer.focus(primary.id, makeFirstResponder: false)
        let pane4 = try XCTUnwrap(primary.splitDown())
        XCTAssertEqual(pane4.ownWorkingDirectoryForNewTab, "/srv/app")
    }

    // MARK: - A7: Cross-host split isolation

    @MainActor
    func testA7_CrossHostSplitIsolatesDirectoryJumpHostAndSessionCallbacks() throws {
        _ = NSApplication.shared
        let jump = SSHJumpChannel(name: "bastion-a", host: "203.0.113.2", username: "jump")
        let serverA = ServerDefinition(name: "host-a", host: "203.0.113.16", username: "deploy", jumpChannelID: jump.id)
        let serverB = ServerDefinition(name: "host-b", host: "203.0.113.17", username: "postgres")
        let primary = SSHTerminalSession(server: serverA, isDemo: true, jumpHost: jump, appearanceStore: makeTestAppearanceStore())
        primary.showPreview()
        defer { primary.stop() }

        var remoteDirsForA: [String] = []
        primary.shouldLiveSyncDirectory = { true }
        primary.onRemoteDirectoryChanged = { remoteDirsForA.append($0) }
        primary.sftpSessionProvider = { nil }
        primary.existingBoundLocalPortProvider = { _ in 9999 }
        primary.publishVerifiedDirectory("/srv/secret-a")
        XCTAssertEqual(remoteDirsForA, ["/srv/secret-a"])
        remoteDirsForA.removeAll()

        let crossPane = try XCTUnwrap(primary.splitRight(server: serverB))
        XCTAssertEqual(crossPane.server.id, serverB.id)
        XCTAssertNil(crossPane.storedJumpHost, "Cross-host split must not inherit source host's jumpHost")
        XCTAssertNotEqual(crossPane.ownWorkingDirectoryForNewTab, "/srv/secret-a")
        XCTAssertNil(crossPane.sftpSessionProvider)
        XCTAssertNil(crossPane.existingBoundLocalPortProvider)

        // Cross-host companion's CWD must NOT bleed into primary.currentWorkingDirectoryForNewTab or A's SFTP sync.
        crossPane.publishVerifiedDirectory("/var/lib/postgresql")
        XCTAssertEqual(crossPane.ownWorkingDirectoryForNewTab, "/var/lib/postgresql")
        XCTAssertEqual(
            primary.currentWorkingDirectoryForNewTab,
            "/srv/secret-a",
            "Cross-server focused pane CWD must not leak into primary host's new-tab CWD"
        )
        XCTAssertTrue(remoteDirsForA.isEmpty, "Cross-server pane must not forward remote CWD into host-a SFTP sync")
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
        model.workbenchRouter.splitActiveRemotePane(axis: .horizontal, in: controller)
        XCTAssertEqual(container.paneCount, 2)
        let pane2 = try XCTUnwrap(container.focusedSession)
        XCTAssertNotEqual(pane2.id, primary.id)

        model.workbenchRouter.splitActiveRemotePane(axis: .vertical, in: controller)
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
        XCTAssertTrue(pane2.inputFocused)
        XCTAssertFalse(pane3.inputFocused)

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

        primary.requestCloseSplitPane(primary.id)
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
        primary.requestCloseSplitPane(comp2.id)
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
        paneA.closeSplitOrTab(targetSessionID: paneC.id)
        XCTAssertEqual(closeTabCount, 0)
        XCTAssertEqual(container.leafIDs, [paneA.id, paneB.id, paneD.id])
        XCTAssertEqual(container.focusedSessionID, paneD.id)

        // Closing B (first child of H(B, D)) moves focus to first leaf of surviving second sibling -> D!
        paneA.closeSplitOrTab(targetSessionID: paneB.id)
        XCTAssertEqual(closeTabCount, 0)
        XCTAssertEqual(container.leafIDs, [paneA.id, paneD.id])
        XCTAssertEqual(container.focusedSessionID, paneD.id)

        // Closing D leaves only A; tab must still NOT close!
        paneA.closeSplitOrTab(targetSessionID: paneD.id)
        XCTAssertEqual(closeTabCount, 0)
        XCTAssertEqual(container.leafIDs, [paneA.id])
        XCTAssertEqual(container.focusedSessionID, paneA.id)

        // Closing the final remaining pane triggers closeCurrentTab!
        paneA.closeSplitOrTab(targetSessionID: paneA.id)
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

        primary.requestCloseSplitPane(comp.id)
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

            primary.requestCloseSplitPane(comp1.id)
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
            let focused: UUID?
        }
        let a = UUID(), b = UUID(), s1 = UUID(), s2 = UUID()
        func makeNineLeafNode() -> TerminalSplitTree.Node {
            var node = TerminalSplitTree.Node.leaf(UUID())
            for _ in 0..<8 {
                node = .split(id: UUID(), axis: .horizontal, first: node, second: .leaf(UUID()), ratio: 0.5)
            }
            return node
        }
        let nineNode = makeNineLeafNode()
        let firstOfNine: UUID = {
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
                    second: .split(id: s1, axis: .vertical, first: .leaf(b), second: .leaf(UUID()), ratio: 0.5),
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

    // MARK: - A15: Divider interaction, tiny-window safety & real view rendering

    @MainActor
    func testA15_DividerDragDoubleClickTinyWindowSafetyAndSplitTreeViewRendering() throws {
        _ = NSApplication.shared
        // 1. Vertical & horizontal SplitDividerGrabNSView double-click and cursor/drag semantics
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let grab = SplitDividerGrabNSView(frame: NSRect(x: 0, y: 146, width: 400, height: 8))
        grab.axis = .vertical
        var doubleClicks = 0
        var dragStarts = 0
        grab.onDoubleClick = { doubleClicks += 1 }
        grab.onDragStart = { dragStarts += 1 }
        window.contentView = grab

        let doubleClick = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: NSPoint(x: 100, y: 4), modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 1, clickCount: 2, pressure: 1
        ))
        grab.mouseDown(with: doubleClick)
        XCTAssertEqual(doubleClicks, 1)
        XCTAssertEqual(dragStarts, 0)
        XCTAssertFalse(grab.isDragging)

        // 2. Real SSHTerminalPane + TerminalSplitTreeView under tiny window sizes (0x0 and 10x10)
        let server = ServerDefinition(name: "a15-host", host: "203.0.113.24", username: "deploy")
        let hostState = HostState(server: server, isDemo: true, defaults: .init())
        let session = SSHTerminalSession(server: server, isDemo: true, appearanceStore: makeTestAppearanceStore())
        session.showPreview()
        defer { session.stop() }

        let p2 = try XCTUnwrap(session.splitRight())
        _ = try XCTUnwrap(session.splitContainer.split(axis: .vertical, from: p2.id))
        guard case .split(let rootID, _, _, .split(let childID, _, _, _, _), _) = try XCTUnwrap(session.splitContainer.rootNode) else {
            return XCTFail("Expected nested split")
        }
        session.splitContainer.updateRatio(splitID: rootID, ratio: 0.30)
        session.splitContainer.updateRatio(splitID: childID, ratio: 0.75)

        let paneView = SSHTerminalPane(
            session: session,
            hostState: hostState,
            tabs: [session],
            availableServers: [server],
            connect: { session.showPreview() },
            collapse: {}
        )
        let hosting = NSHostingView(rootView: paneView)
        for tinySize in [NSSize(width: 0, height: 0), NSSize(width: 10, height: 10), NSSize(width: 900, height: 560)] {
            window.setContentSize(tinySize)
            hosting.frame = NSRect(origin: .zero, size: tinySize)
            window.contentView = hosting
            hosting.layoutSubtreeIfNeeded()
        }
        // Ratios in shared tree must NOT have been mutated by tiny window layout!
        if case .split(_, _, _, .split(_, _, _, _, let cRatio), let rRatio) = try XCTUnwrap(session.splitContainer.rootNode) {
            XCTAssertEqual(rRatio, 0.30, accuracy: 1e-9)
            XCTAssertEqual(cRatio, 0.75, accuracy: 1e-9)
        }
    }

    // MARK: - A16: Same-host split connection service & credential reuse without extra auth

    @MainActor
    func testA16_SameHostSplitReusesConnectionServiceAndCredentialsWithoutExtraAuth() async throws {
        _ = NSApplication.shared
        let fakeService = FakeConnectionService(defaultRoute: testRoute)
        let jump = SSHJumpChannel(name: "bastion-a16", host: "203.0.113.3", username: "jump")
        let serverA = ServerDefinition(
            name: "a16-host-a",
            host: "203.0.113.25",
            username: "alice",
            authentication: .password,
            usesSSHConfig: false,
            jumpChannelID: jump.id
        )
        let serverB = ServerDefinition(
            name: "a16-host-b",
            host: "203.0.113.26",
            username: "bob",
            authentication: .password,
            usesSSHConfig: false
        )

        var savedCredentialReads = 0
        let credProvider: () -> Bool = {
            savedCredentialReads += 1
            return true
        }
        let primary = SSHTerminalSession(
            server: serverA,
            isDemo: false,
            jumpHost: jump,
            useSavedCredentials: credProvider,
            connectionService: fakeService,
            appearanceStore: makeTestAppearanceStore()
        )
        defer { primary.stop() }

        primary.start()
        let firstHandle = try await nextAirTTYTestEvent(fakeService.openedPTYHandles, "primary PTY open")
        try await waitForAirTTYTerminalState("primary attached") { primary.status == .connected }
        XCTAssertEqual(fakeService.openedPTYRequests.count, 1)
        let readsAfterPrimary = savedCredentialReads

        // Same-host split reuses the exact ConnectionService instance, jumpHost, and saved-credentials provider.
        let companion = try XCTUnwrap(primary.splitRight())
        XCTAssertTrue(
            companion.connectionService as AnyObject === fakeService,
            "Same-host split must reuse primary's ConnectionService"
        )
        XCTAssertEqual(companion.storedJumpHost?.id, jump.id)
        _ = companion.useSavedCredentialsProvider()
        XCTAssertGreaterThan(savedCredentialReads, readsAfterPrimary, "Companion must reuse primary's useSavedCredentialsProvider")

        let secondHandle = try await nextAirTTYTestEvent(fakeService.openedPTYHandles, "companion PTY open")
        try await waitForAirTTYTerminalState("companion attached") { companion.status == .connected }

        XCTAssertNotEqual(firstHandle.ptySessionID, secondHandle.ptySessionID)
        XCTAssertEqual(fakeService.openedPTYRequests.count, 2)
        XCTAssertEqual(fakeService.openedPTYRequests[0].target.host, "203.0.113.25")
        XCTAssertEqual(fakeService.openedPTYRequests[0].target.jumpChain?.count, 1)
        XCTAssertEqual(fakeService.openedPTYRequests[1].target.host, "203.0.113.25")
        XCTAssertEqual(fakeService.openedPTYRequests[1].target.username, "alice")
        XCTAssertEqual(fakeService.openedPTYRequests[1].target.jumpChain?.count, 1)
        XCTAssertEqual(fakeService.recordedRenegotiateCount, 0, "Same-host split must not trigger extra renegotiation")
        XCTAssertTrue(fakeService.recordedPromptAnswers.isEmpty, "Same-host split must not trigger extra auth prompts")
        XCTAssertTrue(fakeService.plannedTargets.isEmpty, "Same-host split must not introduce an extra planning/auth path")

        // Cross-host split reuses ConnectionService without inheriting host-a's jumpHost.
        let crossCompanion = try XCTUnwrap(primary.splitRight(server: serverB))
        XCTAssertTrue(crossCompanion.connectionService as AnyObject === fakeService)
        XCTAssertNil(crossCompanion.storedJumpHost)
        let thirdHandle = try await nextAirTTYTestEvent(fakeService.openedPTYHandles, "cross-host PTY open")
        try await waitForAirTTYTerminalState("cross-host attached") { crossCompanion.status == .connected }
        XCTAssertNotEqual(thirdHandle.ptySessionID, secondHandle.ptySessionID)
        XCTAssertEqual(fakeService.openedPTYRequests.count, 3)
        XCTAssertEqual(fakeService.openedPTYRequests[2].target.host, "203.0.113.26")
        XCTAssertEqual(fakeService.openedPTYRequests[2].target.username, "bob")
        XCTAssertNil(fakeService.openedPTYRequests[2].target.jumpChain, "Cross-host PTY target must not inherit source jump chain")
        XCTAssertTrue(fakeService.recordedPromptAnswers.isEmpty)
    }

    // MARK: - Opt-in Post-Migration Screenshot Capture (`AIRTTY_CAPTURE_P205A_AFTER_DIR`)

    @MainActor
    func testCaptureP205AAfterScreenshotsWhenRequested() async throws {
        guard let outputDir = ProcessInfo.processInfo.environment["AIRTTY_CAPTURE_P205A_AFTER_DIR"],
              !outputDir.isEmpty else {
            return
        }
        _ = NSApplication.shared
        let outURL = URL(fileURLWithPath: outputDir, isDirectory: true)
        try FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)

        let serverA = ServerDefinition(name: "prod-api-01", host: "203.0.113.10", username: "deploy")
        let serverB = ServerDefinition(name: "prod-db-02", host: "203.0.113.20", username: "postgres")
        let hostState = HostState(server: serverA, isDemo: true, defaults: .init())
        let size = CGSize(width: 1200, height: 760)

        func makeSession() -> SSHTerminalSession {
            let s = SSHTerminalSession(server: serverA, isDemo: true, appearanceStore: makeTestAppearanceStore())
            s.showPreview()
            s.publishVerifiedDirectory("/srv/airtty-api")
            return s
        }

        // 1. single.png
        do {
            let s = makeSession()
            defer { s.stop() }
            try await capturePane(
                session: s, hostState: hostState, servers: [serverA, serverB],
                size: size, to: outURL.appendingPathComponent("single.png")
            )
        }

        // 2. horizontal.png
        do {
            let s = makeSession()
            defer { s.stop() }
            let right = try XCTUnwrap(s.splitRight())
            right.sendSinglePaneShellCommand("ls -la /srv/airtty-api", execute: true)
            try await capturePane(
                session: s, hostState: hostState, servers: [serverA, serverB],
                size: size, to: outURL.appendingPathComponent("horizontal.png")
            )
        }

        // 3. vertical.png
        do {
            let s = makeSession()
            defer { s.stop() }
            let bottom = try XCTUnwrap(s.splitDown())
            bottom.sendSinglePaneShellCommand("tail -n 5 /var/log/nginx/access.log", execute: true)
            try await capturePane(
                session: s, hostState: hostState, servers: [serverA, serverB],
                size: size, to: outURL.appendingPathComponent("vertical.png")
            )
        }

        // 4. nested.png (asymmetric nested split with cross-server pane + custom ratios)
        do {
            let s = makeSession()
            defer { s.stop() }
            let rightTop = try XCTUnwrap(s.splitRight(server: serverB))
            rightTop.sendSinglePaneShellCommand("psql -c 'SELECT now();'", execute: true)
            let rightBottom = try XCTUnwrap(s.splitContainer.split(axis: .vertical, from: rightTop.id))
            rightBottom.sendSinglePaneShellCommand("pg_stat_activity", execute: true)
            if case .split(let rootID, _, _, .split(let childID, _, _, _, _), _) = s.splitContainer.rootNode {
                s.splitContainer.updateRatio(splitID: rootID, ratio: 0.42)
                s.splitContainer.updateRatio(splitID: childID, ratio: 0.38)
            }
            s.splitContainer.focus(rightBottom.id, makeFirstResponder: false)
            try await capturePane(
                session: s, hostState: hostState, servers: [serverA, serverB],
                size: size, to: outURL.appendingPathComponent("nested.png")
            )
        }

        // 5. eight-panes.png (new TerminalSplitTree.maxLeaves == 8 cap)
        do {
            let s = makeSession()
            defer { s.stop() }
            let p2 = try XCTUnwrap(s.splitContainer.split(axis: .horizontal, from: s.id))
            let p3 = try XCTUnwrap(s.splitContainer.split(axis: .vertical, from: s.id))
            let p4 = try XCTUnwrap(s.splitContainer.split(axis: .vertical, from: p2.id))
            let p5 = try XCTUnwrap(s.splitContainer.split(axis: .horizontal, from: s.id))
            let p6 = try XCTUnwrap(s.splitContainer.split(axis: .horizontal, from: p2.id))
            let p7 = try XCTUnwrap(s.splitContainer.split(axis: .horizontal, from: p3.id))
            let p8 = try XCTUnwrap(s.splitContainer.split(axis: .horizontal, from: p4.id))
            XCTAssertEqual(s.splitContainer.paneCount, TerminalSplitTree.maxLeaves)
            XCTAssertFalse(s.splitContainer.canSplit)
            for (idx, pane) in [s, p5, p2, p6, p3, p7, p4, p8].enumerated() {
                pane.sendSinglePaneShellCommand("echo PANE_\(idx + 1)_OF_8", execute: true)
            }
            try await capturePane(
                session: s, hostState: hostState, servers: [serverA, serverB],
                size: size, to: outURL.appendingPathComponent("eight-panes.png")
            )
        }

        // 6. closed-primary.png (surviving companions after closing original primary)
        do {
            let s = makeSession()
            defer { s.stop() }
            let c1 = try XCTUnwrap(s.splitRight())
            c1.sendSinglePaneShellCommand("echo surviving_companion_1", execute: true)
            let c2 = try XCTUnwrap(s.splitContainer.split(axis: .vertical, from: c1.id))
            c2.sendSinglePaneShellCommand("echo surviving_companion_2", execute: true)
            s.requestCloseSplitPane(s.id)
            XCTAssertEqual(s.splitContainer.paneCount, 2)
            XCTAssertEqual(s.splitContainer.focusedSessionID, c1.id)
            try await capturePane(
                session: s, hostState: hostState, servers: [serverA, serverB],
                size: size, to: outURL.appendingPathComponent("closed-primary.png")
            )
        }

        // 7. broadcast.png (cross-server split with Broadcast Input active)
        do {
            let s = makeSession()
            defer { s.stop() }
            _ = try XCTUnwrap(s.splitRight(server: serverB))
            s.splitContainer.setBroadcastInputEnabled(true)
            s.splitContainer.broadcastShellCommand("uptime", execute: true)
            try await capturePane(
                session: s, hostState: hostState, servers: [serverA, serverB],
                size: size, to: outURL.appendingPathComponent("broadcast.png")
            )
        }
    }

    @MainActor
    private func capturePane(
        session: SSHTerminalSession,
        hostState: HostState,
        servers: [ServerDefinition],
        size: CGSize,
        to url: URL
    ) async throws {
        let intendedFocusID = session.splitContainer.focusedSessionID
        let appearance = NSAppearance(named: .darkAqua)
        let targetFrame = NSRect(x: 60, y: 60, width: size.width, height: size.height)
        let window = NSWindow(
            contentRect: targetFrame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = appearance

        let container = NSView(frame: NSRect(origin: .zero, size: size))
        container.autoresizesSubviews = true
        container.autoresizingMask = [.width, .height]
        container.appearance = appearance

        let paneView = SSHTerminalPane(
            session: session,
            hostState: hostState,
            tabs: [session],
            availableServers: servers,
            connect: { session.showPreview() },
            collapse: {}
        )
        .environment(\.colorScheme, .dark)
        .withAppLanguageEnvironment()

        let hosting = NSHostingView(rootView: paneView)
        hosting.safeAreaRegions = []
        hosting.sizingOptions = []
        hosting.frame = container.bounds
        hosting.autoresizingMask = [.width, .height]
        hosting.appearance = appearance
        container.addSubview(hosting)

        let vc = NSViewController()
        vc.view = container
        window.contentViewController = vc
        window.setFrame(targetFrame, display: false)
        window.orderBack(nil)
        container.frame = NSRect(origin: .zero, size: size)
        hosting.frame = container.bounds
        container.layoutSubtreeIfNeeded()
        session.splitContainer.refreshAllPaneAppearances(isDark: true)
        session.splitContainer.refreshAllPaneDimensions()
        try await Task.sleep(for: .milliseconds(220))
        session.splitContainer.focus(intendedFocusID, makeFirstResponder: false)
        window.setFrame(targetFrame, display: true)
        container.layoutSubtreeIfNeeded()
        session.splitContainer.refreshAllPaneDimensions()
        try await Task.sleep(for: .milliseconds(100))

        let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try png.write(to: url, options: .atomic)

        window.contentViewController = nil
        window.contentView = nil
        window.close()
    }
}
