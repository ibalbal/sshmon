import AppKit
import XCTest
@testable import SwiftTerm
@testable import SSHMonApp
import SSHMonCore
@testable import SSHMonSSHMac

final class TerminalSplitPolishTests: XCTestCase {

    // MARK: - 1. Primary-Pane Close Parity & Single-Pane Disconnect Preservation

    @MainActor
    func testClosePrimaryPanePreservesSurvivingCompanionOnSinglePaneStopAndDirectorySync() throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "split-parity", host: "10.0.0.42", username: "deploy")
        let primary = SSHTerminalSession(server: server, isDemo: false, presenter: AuthenticationPresenter())
        defer { primary.stop() }

        let companion1 = try XCTUnwrap(primary.splitRight())
        let container = primary.splitContainer

        XCTAssertTrue(container.hasSplits)
        XCTAssertEqual(container.panes.map(\.id), [primary.id, companion1.id])
        XCTAssertTrue(container.displaySession === companion1)

        // Close original primarySession (P) -> layoutRoot collapses to .leaf(C1)
        XCTAssertTrue(container.closePane(primary.id))
        XCTAssertFalse(container.hasSplits)
        XCTAssertEqual(container.paneCount, 1)
        XCTAssertEqual(container.panes.count, 1)
        XCTAssertTrue(container.panes.first === companion1)
        XCTAssertTrue(container.displaySession === companion1)

        // Disconnecting C1 via stopSinglePane() must keep layoutRoot on C1 and NOT snap back to dead P!
        companion1.tabState.status = .connected
        companion1.stopSinglePane()
        XCTAssertEqual(container.panes.count, 1)
        XCTAssertTrue(container.panes.first === companion1, "stopSinglePane() on surviving companion must not reset layoutRoot to closed primarySession")
        XCTAssertTrue(container.displaySession === companion1)

        // Split surviving C1 into C1 + C2 and verify focused-pane SFTP directory sync & callbacks
        let companion2 = try XCTUnwrap(container.split(axis: .vertical, from: companion1.id))
        XCTAssertEqual(container.focusedSessionID, companion2.id)

        var recordedDirectories: [String] = []
        var heuristicDirectories: [String] = []
        var connectCount = 0
        primary.shouldLiveSyncDirectory = { true }
        primary.onRemoteDirectoryChanged = { recordedDirectories.append($0) }
        primary.onHeuristicDirectoryChanged = { heuristicDirectories.append($0) }
        primary.didConnect = { connectCount += 1 }

        XCTAssertEqual(companion1.shouldLiveSyncDirectory?(), false, "Unfocused split pane must not drive live directory sync")
        XCTAssertEqual(companion2.shouldLiveSyncDirectory?(), true, "Focused split pane must drive live directory sync")

        // Background pane C1 directory update must NOT hijack SFTP path while C2 is focused
        companion1.hostCurrentDirectoryUpdate(source: companion1.terminal, directory: "file://split-parity/var/log")
        XCTAssertEqual(companion1.fullRemoteDirectory, "/var/log")
        XCTAssertTrue(recordedDirectories.isEmpty, "Unfocused sibling pane must not hijack SFTP live directory sync")

        // Focused pane C2 directory update MUST forward to primary.onRemoteDirectoryChanged
        companion2.hostCurrentDirectoryUpdate(source: companion2.terminal, directory: "file://split-parity/srv/current")
        XCTAssertEqual(recordedDirectories, ["/srv/current"])

        companion2.didConnect?()
        companion2.onHeuristicDirectoryChanged?("/opt/service")
        XCTAssertEqual(connectCount, 1)
        XCTAssertEqual(heuristicDirectories, ["/opt/service"])
    }

    // MARK: - 2. Immediate Preference Sync to Companion Panes in Demo Mode

    @MainActor
    func testPreferenceTogglesSyncImmediatelyToCompanionPanesInDemoMode() throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "demo-prefs", host: "demo.invalid", username: "deploy")
        let primary = SSHTerminalSession(server: server, isDemo: true, presenter: AuthenticationPresenter())
        primary.showPreview()
        let companion = try XCTUnwrap(primary.splitRight())

        // 1. toggleOptionAsMeta
        let expectedMeta = !primary.optionAsMeta
        primary.toggleOptionAsMeta()
        XCTAssertEqual(primary.optionAsMeta, expectedMeta)
        XCTAssertEqual(companion.optionAsMeta, expectedMeta)
        XCTAssertEqual(companion.terminal.optionAsMetaKey, expectedMeta)

        // 2. toggleCopyOnSelect
        let expectedCopy = !primary.copyOnSelect
        primary.toggleCopyOnSelect()
        XCTAssertEqual(primary.copyOnSelect, expectedCopy)
        XCTAssertEqual(companion.copyOnSelect, expectedCopy)
        XCTAssertEqual(companion.terminal.copyOnSelectEnabled, expectedCopy)

        // 3. toggleAllowOSC52Clipboard
        let expectedOSC52 = !primary.allowOSC52Clipboard
        primary.toggleAllowOSC52Clipboard()
        XCTAssertEqual(primary.allowOSC52Clipboard, expectedOSC52)
        XCTAssertEqual(companion.allowOSC52Clipboard, expectedOSC52)
        XCTAssertEqual(companion.terminal.allowOSC52ClipboardEnabled, expectedOSC52)

        // 4. toggleConfirmMultilinePaste (also clears staged multiline paste on companion)
        companion.stageMultilinePaste("echo one\necho two")
        XCTAssertNotNil(companion.pendingMultilinePaste)
        primary.toggleConfirmMultilinePaste()
        XCTAssertFalse(primary.confirmMultilinePaste)
        XCTAssertFalse(companion.confirmMultilinePaste)
        XCTAssertFalse(companion.terminal.confirmMultilinePasteEnabled)
        XCTAssertNil(companion.pendingMultilinePaste)

        // 5. toggleAllowMouseReporting & toggleAllowRightClickMouseReporting
        let expectedMouse = !primary.allowMouseReporting
        primary.toggleAllowMouseReporting()
        XCTAssertEqual(companion.allowMouseReporting, expectedMouse)
        XCTAssertEqual(companion.terminal.allowMouseReporting, expectedMouse)

        let expectedRightClick = !primary.allowRightClickMouseReporting
        primary.toggleAllowRightClickMouseReporting()
        XCTAssertEqual(companion.allowRightClickMouseReporting, expectedRightClick)
        XCTAssertEqual(companion.terminal.allowRightClickMouseReporting, expectedRightClick)

        // 6. toggleAutoReconnect & toggleAntiIdle
        let expectedAutoReconnect = !primary.autoReconnectEnabled
        primary.toggleAutoReconnect()
        XCTAssertEqual(primary.autoReconnectEnabled, expectedAutoReconnect)
        XCTAssertEqual(companion.autoReconnectEnabled, expectedAutoReconnect)

        let expectedAntiIdle = !primary.antiIdleEnabled
        primary.toggleAntiIdle()
        XCTAssertEqual(primary.antiIdleEnabled, expectedAntiIdle)
        XCTAssertEqual(companion.antiIdleEnabled, expectedAntiIdle)

        // Toggling via companion terminal menu callback also keeps primary and companion in sync
        companion.terminal.toggleOptionAsMetaRequested?()
        XCTAssertEqual(primary.optionAsMeta, !expectedMeta)
        XCTAssertEqual(companion.optionAsMeta, !expectedMeta)
    }

    // MARK: - 3. Aggregate Unread Output, Bell & Completed Task Across Split Panes

    @MainActor
    func testUnreadOutputBellAndCompletedTaskAggregateAndClearAcrossCompanionPanes() throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "bg-tab", host: "demo.invalid", username: "deploy")
        let primary = SSHTerminalSession(server: server, isDemo: true, presenter: AuthenticationPresenter())
        primary.showPreview()
        let companion = try XCTUnwrap(primary.splitRight())

        // Simulate background unselected tab
        primary.isPresented = false
        let container = primary.splitContainer

        XCTAssertFalse(container.anyUnreadOutput)
        XCTAssertFalse(container.anyBellActive)
        XCTAssertFalse(container.anyCompletedUnreadTask)

        // Output & bell on companion surface on container aggregates
        companion.terminal.outputActivityReceived?(128, false)
        XCTAssertFalse(primary.hasUnreadOutput)
        XCTAssertTrue(companion.hasUnreadOutput)
        XCTAssertTrue(container.anyUnreadOutput)

        companion.terminal.bellTriggered?()
        XCTAssertTrue(companion.bellActive)
        XCTAssertTrue(container.anyBellActive)

        // Background interactive task completion on companion surfaces on container
        companion.recordSubmittedCommandLine("deploy@bg-tab:~$ claude")
        companion.setTerminalTitle(source: companion.terminal, title: "⠋ 排查连接状态")
        companion.setTerminalTitle(source: companion.terminal, title: "✳ 排查连接状态")
        XCTAssertTrue(companion.hasCompletedUnreadTask)
        XCTAssertTrue(container.anyCompletedUnreadTask)

        // Also mark primary unread, then verify markAllRead() clears every pane + primarySession
        primary.terminal.outputActivityReceived?(64, false)
        XCTAssertTrue(primary.hasUnreadOutput)

        container.markAllRead()
        XCTAssertFalse(primary.hasUnreadOutput)
        XCTAssertFalse(companion.hasUnreadOutput)
        XCTAssertFalse(companion.hasCompletedUnreadTask)
        XCTAssertFalse(container.anyUnreadOutput)
        XCTAssertFalse(container.anyCompletedUnreadTask)
    }

    // MARK: - 4. Workspace Active Connection Count & SplitDividerGrabNSView Cleanup

    @MainActor
    func testWorkspaceWindowControllerActiveConnectionsAndInputFocusAcrossSurvivingCompanion() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let hostID = try XCTUnwrap(model.servers.first?.id)
        let controller = WorkspaceWindowController(model: model, initialHostID: hostID)

        let liveServer = ServerDefinition(name: "live-check", host: "10.0.0.77", username: "root")
        let liveTab = SSHTerminalSession(server: liveServer, isDemo: false, presenter: AuthenticationPresenter())
        let companion = try XCTUnwrap(liveTab.splitRight())

        // Mark both panes connected before mounting so activate() does not spawn external SSH processes
        liveTab.tabState.status = .connected
        companion.tabState.status = .connected

        XCTAssertEqual(liveTab.splitContainer.activeConnectionCount, 2)
        XCTAssertTrue(liveTab.splitContainer.hasActiveConnections)

        controller.openTerminal(for: hostID, session: liveTab, focus: true)
        XCTAssertTrue(controller.hasActiveConnections)

        // Close original primary pane (liveTab) -> surviving companion remains connected!
        XCTAssertTrue(liveTab.splitContainer.closePane(liveTab.id))
        XCTAssertNotEqual(liveTab.status, .connected)
        XCTAssertEqual(companion.status, .connected)
        XCTAssertEqual(liveTab.splitContainer.activeConnectionCount, 1)
        XCTAssertTrue(
            controller.hasActiveConnections,
            "WorkspaceWindowController must detect active surviving companion panes even after primarySession was closed"
        )

        // Input focus sync updates surviving companion AND primarySession tab flag
        controller.window.contentView = companion.terminal
        controller.window.makeFirstResponder(companion.terminal)
        XCTAssertTrue(companion.terminal.ownsInputResponder)

        liveTab.splitContainer.syncInputFocus(windowIsKey: true)
        XCTAssertTrue(companion.inputFocused)
        XCTAssertTrue(liveTab.inputFocused)

        liveTab.splitContainer.syncInputFocus(windowIsKey: false)
        XCTAssertFalse(companion.inputFocused)
        XCTAssertFalse(liveTab.inputFocused)

        // Once surviving companion disconnects, activeConnectionCount drops to 0 and windowShouldClose allows immediate close
        companion.stopSinglePane()
        XCTAssertEqual(liveTab.splitContainer.activeConnectionCount, 0)
        XCTAssertFalse(controller.hasActiveConnections)
        XCTAssertTrue(controller.windowShouldClose(controller.window))

        controller.forceCloseAndDisconnect()
        await model.shutdown()
    }

    @MainActor
    func testSplitDividerGrabNSViewCleansUpDragAndCursorWithoutLeakingCursorStack() throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let containerView = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        let divider = SplitDividerGrabNSView(frame: NSRect(x: 146, y: 0, width: 8, height: 200))
        divider.axis = .horizontal

        var hoverEvents: [Bool] = []
        var dragStarts = 0
        var dragEnds = 0
        var dragDeltas: [CGFloat] = []

        divider.onHoverChanged = { hoverEvents.append($0) }
        divider.onDragStart = { dragStarts += 1 }
        divider.onDragEnd = { dragEnds += 1 }
        divider.onDragDelta = { dragDeltas.append($0) }

        containerView.addSubview(divider)
        window.contentView = containerView

        // Verify hover enter/exit does not push/pop unbalanced entries on NSCursor stack
        NSCursor.crosshair.push()
        let enterEvent = try XCTUnwrap(NSEvent.enterExitEvent(
            with: .mouseEntered,
            location: NSPoint(x: 150, y: 100),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            trackingNumber: 0,
            userData: nil
        ))
        let exitEvent = try XCTUnwrap(NSEvent.enterExitEvent(
            with: .mouseExited,
            location: NSPoint(x: 20, y: 100),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 2,
            trackingNumber: 0,
            userData: nil
        ))
        divider.mouseEntered(with: enterEvent)
        XCTAssertEqual(hoverEvents.last, true)
        divider.mouseExited(with: exitEvent)
        XCTAssertEqual(hoverEvents.last, false)
        NSCursor.pop()

        // Start a drag, exit the 8pt hit strip mid-drag, drag further, then detach view from window mid-drag
        divider.mouseEntered(with: enterEvent)
        let downEvent = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 150, y: 100),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 3,
            clickCount: 1,
            pressure: 1
        ))
        let dragEvent = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDragged,
            location: NSPoint(x: 190, y: 100),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 4,
            clickCount: 1,
            pressure: 1
        ))

        divider.mouseDown(with: downEvent)
        XCTAssertTrue(divider.isDragging)
        XCTAssertEqual(dragStarts, 1)

        divider.mouseExited(with: exitEvent)
        XCTAssertTrue(divider.isDragging, "Exiting the 8pt strip during active drag must preserve drag state")

        divider.mouseDragged(with: dragEvent)
        XCTAssertEqual(dragDeltas.count, 1)
        XCTAssertEqual(NSCursor.current, NSCursor.resizeLeftRight)

        // Removing the divider view mid-drag (e.g., closing split pane via ⌘W) must end drag and reset cursor cleanly
        divider.removeFromSuperview()
        XCTAssertNil(divider.window)
        XCTAssertFalse(divider.isDragging)
        XCTAssertEqual(dragEnds, 1, "viewWillMove(toWindow: nil) must invoke onDragEnd when removed mid-drag")
        XCTAssertEqual(hoverEvents.last, false)
        XCTAssertEqual(NSCursor.current, NSCursor.arrow)
    }
}
