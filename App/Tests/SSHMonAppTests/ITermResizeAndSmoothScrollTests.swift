import AppKit
import Observation
import QuartzCore
import XCTest
@testable import SwiftTerm
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

@MainActor
final class ITermResizeAndSmoothScrollTests: XCTestCase {

    private final class CounterBox: @unchecked Sendable {
        var count = 0
    }

    // MARK: - 1. Opaque Backing Store, Partial Dirty-Rect Redraw, Container Layer Sync & 10,000-Line Scrollback

    func testOpaqueBackingStoreHardwarePartialRedrawContainerSyncAndTenThousandLineScrollback() {
        _ = NSApplication.shared
        let view = SSHShellView(frame: NSRect(x: 0, y: 0, width: 720, height: 380))
        // Seed a small scrollback first to verify SSHTerminalAppearance.apply upgrades it to 10,000
        view.changeScrollback(500)
        XCTAssertEqual(view.getTerminal().options.scrollback, 500)

        SSHTerminalAppearance.apply(
            to: view,
            fontSize: 13,
            fontFamily: SSHTerminalAppearance.autoFontID,
            theme: .p10kDark,
            isDark: true
        )

        XCTAssertTrue(view.isOpaque, "SSHShellView must be opaque so AppKit preserves RGBA8Uint partial-rect backing store")
        XCTAssertFalse(view.clearsDefaultBackground, "SSHShellView must fill default background with solid theme color instead of clearing to transparent")
        XCTAssertTrue(view.disableFullRedrawOnAnyChanges, "SSHShellView must allow partial dirty-rect redraws without forcing full-bounds wipes")
        XCTAssertEqual(view.layerContentsPlacement, .topLeft)
        XCTAssertEqual(view.layerContentsRedrawPolicy, .duringViewResize)
        XCTAssertEqual(view.getTerminal().options.scrollback, 10_000, "SSHTerminalAppearance.apply must ensure at least 10,000 lines of scrollback")

        // Verify custom larger scrollback is preserved without shrinking
        view.changeScrollback(20_000)
        SSHTerminalAppearance.apply(to: view, theme: .p10kDark, isDark: true)
        XCTAssertEqual(view.getTerminal().options.scrollback, 20_000)

        // Verify TerminalContainer layer configuration & background color sync across init, layout, and theme switches
        let container = TerminalContainer(terminal: view)
        container.frame = NSRect(x: 0, y: 0, width: 760, height: 420)
        container.layoutSubtreeIfNeeded()

        XCTAssertTrue(container.wantsLayer)
        XCTAssertEqual(container.layerContentsRedrawPolicy, .onSetNeedsDisplay)
        XCTAssertEqual(container.layerContentsPlacement, .topLeft)
        XCTAssertEqual(container.layer?.backgroundColor, view.nativeBackgroundColor.cgColor)
        XCTAssertTrue(container.layer?.actions?["bounds"] is NSNull)
        XCTAssertTrue(container.layer?.actions?["position"] is NSNull)
        XCTAssertTrue(container.layer?.actions?["backgroundColor"] is NSNull)
        XCTAssertTrue(container.layer?.actions?["sublayers"] is NSNull)

        // Switching to a light theme immediately updates TerminalContainer's inset border layer background
        SSHTerminalAppearance.applyColors(to: view, theme: .catppuccinLatte, isDark: false)
        XCTAssertEqual(container.layer?.backgroundColor, view.nativeBackgroundColor.cgColor)
    }

    // MARK: - 2. Sub-Row Smooth Trackpad Scrolling, Boundary Clamping & iTerm2 Keyboard Navigation

    func testSubRowSmoothTrackpadScrollingClampingAndITermKeyboardNavigation() throws {
        _ = NSApplication.shared
        let view = SSHShellView(frame: NSRect(x: 0, y: 0, width: 700, height: 320))
        SSHTerminalAppearance.apply(to: view, fontSize: 13, theme: .p10kDark, isDark: true)

        let window = NSWindow(
            contentRect: NSRect(x: 80, y: 80, width: 700, height: 320),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }
        XCTAssertTrue(window.makeFirstResponder(view))

        // Feed 80 lines so scrollback history has plenty of rows above the active screen
        for idx in 0..<80 {
            view.feed(text: String(format: "Smooth-Line-%02d\r\n", idx))
        }
        view.updateDisplay(notifyAccessibility: false)

        let term = view.getTerminal()
        let initialYBase = term.buffer.yBase
        XCTAssertGreaterThan(initialYBase, 40)
        XCTAssertEqual(term.buffer.yDisp, initialYBase)
        XCTAssertEqual(view.subRowPixelOffset, 0, accuracy: 0.001)
        XCTAssertGreaterThan(view.rowHeight, 10)

        // 1. Fractional pixel scroll (+6.0 pt, smaller than 1 rowHeight) updates subRowPixelOffset smoothly
        view.smoothScroll(pixelDeltaY: 6.0, began: true, ended: false)
        let offsetAfter6 = view.subRowPixelOffset
        let yDispAfter6 = term.buffer.yDisp
        XCTAssertGreaterThan(abs(offsetAfter6), 0.1, "Sub-row +6.0pt scroll must produce non-zero subRowPixelOffset")
        XCTAssertLessThan(abs(offsetAfter6), view.rowHeight)

        // 2. Continue scrolling (+15.0 pt, cumulative 21.0 pt > 1 rowHeight) -> crosses row boundary smoothly
        view.smoothScroll(pixelDeltaY: 15.0, began: false, ended: false)
        let yDispAfter21 = term.buffer.yDisp
        XCTAssertLessThan(yDispAfter21, initialYBase, "Cumulative +21pt scroll must advance yDisp into history")
        XCTAssertLessThanOrEqual(yDispAfter21, yDispAfter6)
        XCTAssertLessThan(abs(view.subRowPixelOffset), view.rowHeight)

        // 3. Continue scrolling (+25.0 pt, cumulative 46.0 pt > 2 * rowHeight) -> advances further without jumps
        view.smoothScroll(pixelDeltaY: 25.0, began: false, ended: true)
        let yDispAfter46 = term.buffer.yDisp
        XCTAssertLessThan(yDispAfter46, yDispAfter21, "Cumulative +46pt scroll must advance yDisp further up")
        XCTAssertLessThanOrEqual(yDispAfter46, initialYBase - 2)
        XCTAssertLessThan(abs(view.subRowPixelOffset), view.rowHeight)

        // 4. Clamping cleanly at top of scrollback (yDisp == 0, subRowPixelOffset == 0)
        view.smoothScroll(pixelDeltaY: 50_000, began: true, ended: true)
        XCTAssertEqual(term.buffer.yDisp, 0, "Overscrolling past top must clamp yDisp at 0")
        XCTAssertEqual(view.subRowPixelOffset, 0, accuracy: 0.001, "Overscrolling past top must clamp subRowPixelOffset at 0")

        // 5. Partial scroll up then returnToLatest() resets both yDisp and subRowPixelOffset == 0
        view.smoothScroll(pixelDeltaY: -50_000, began: true, ended: true)
        XCTAssertEqual(term.buffer.yDisp, initialYBase)
        XCTAssertEqual(view.subRowPixelOffset, 0, accuracy: 0.001)

        view.smoothScroll(pixelDeltaY: 9.5, began: true, ended: false)
        XCTAssertNotEqual(view.subRowPixelOffset, 0)
        view.returnToLatest()
        XCTAssertEqual(term.buffer.yDisp, initialYBase)
        XCTAssertEqual(view.scrollbackDistance, 0)
        XCTAssertEqual(view.subRowPixelOffset, 0, accuracy: 0.001, "returnToLatest() must reset subRowPixelOffset to 0")

        // 6. Verify precise NSEvent scrollWheel routes through smoothScroll in normal screen
        let cgPreciseScroll = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 1,
            wheel1: 7,
            wheel2: 0,
            wheel3: 0
        ))
        let preciseEvent = try XCTUnwrap(NSEvent(cgEvent: cgPreciseScroll))
        XCTAssertTrue(preciseEvent.hasPreciseScrollingDeltas)
        view.scrollWheel(with: preciseEvent)
        XCTAssertTrue(
            term.buffer.yDisp < initialYBase || abs(view.subRowPixelOffset) > 0.1,
            "Precise trackpad scrollWheel in normal screen must engage sub-row smoothScroll"
        )
        view.returnToLatest()

        // 7. iTerm2 keyboard navigation: ⌘↑ (top), ⌘PageDown, ⌘PageUp, ⌘↓ (bottom)
        func makeCommandKey(keyCode: UInt16, scalar: UnicodeScalar) throws -> NSEvent {
            let str = String(scalar)
            return try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown,
                location: NSPoint(x: 20, y: 20),
                modifierFlags: [.command, .function],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                characters: str,
                charactersIgnoringModifiers: str,
                isARepeat: false,
                keyCode: keyCode
            ))
        }

        let cmdUp = try makeCommandKey(keyCode: 126, scalar: UnicodeScalar(NSUpArrowFunctionKey)!)
        XCTAssertTrue(view.performKeyEquivalent(with: cmdUp))
        XCTAssertEqual(term.buffer.yDisp, 0, "⌘↑ must jump to top of scrollback")
        XCTAssertEqual(view.subRowPixelOffset, 0, accuracy: 0.001)

        let cmdPageDown = try makeCommandKey(keyCode: 121, scalar: UnicodeScalar(NSPageDownFunctionKey)!)
        XCTAssertTrue(view.performKeyEquivalent(with: cmdPageDown))
        XCTAssertGreaterThan(term.buffer.yDisp, 0, "⌘PageDown must advance down one page from top")

        let cmdPageUp = try makeCommandKey(keyCode: 116, scalar: UnicodeScalar(NSPageUpFunctionKey)!)
        XCTAssertTrue(view.performKeyEquivalent(with: cmdPageUp))
        XCTAssertEqual(term.buffer.yDisp, 0, "⌘PageUp must scroll back up one page")

        let cmdDown = try makeCommandKey(keyCode: 125, scalar: UnicodeScalar(NSDownArrowFunctionKey)!)
        XCTAssertTrue(view.performKeyEquivalent(with: cmdDown))
        XCTAssertEqual(term.buffer.yDisp, initialYBase, "⌘↓ must jump back to latest bottom")
        XCTAssertEqual(view.scrollbackDistance, 0)
        XCTAssertEqual(view.subRowPixelOffset, 0, accuracy: 0.001)
    }

    // MARK: - 3. Live-Resize SIGWINCH Coalescing, HUD Pill Lifecycle & ViewportDimensionsState Isolation

    func testLiveResizeSIGWINCHCoalescingHUDPillLifecycleAndViewportDimensionsIsolation() async throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "resize-host", host: "demo.invalid", username: "deploy")
        let session = SSHTerminalSession(server: server, isDemo: true, appearanceStore: makeTestAppearanceStore())
        session.showPreview()
        let view = session.terminal
        view.frame = NSRect(x: 0, y: 0, width: 700, height: 360)

        // 1. Verify ViewportDimensionsState observation isolation:
        // Rapidly mutating columns/rows during live resize MUST NOT invalidate TerminalTabState or CanvasViewState observers!
        let tabAndCanvasInvalidations = CounterBox()
        withObservationTracking {
            _ = session.tabActivityState
            _ = session.tabDisplayLabel()
            _ = session.hasUnreadOutput
            _ = session.hasCompletedUnreadTask
            _ = session.canvasState.hasStarted
            _ = session.canvasState.colorTheme
        } onChange: {
            tabAndCanvasInvalidations.count += 1
        }

        let dimensionsInvalidations = CounterBox()
        withObservationTracking {
            _ = session.dimensionsState.columns
            _ = session.dimensionsState.rows
        } onChange: {
            dimensionsInvalidations.count += 1
        }

        for step in 1...15 {
            session.sizeChanged(source: view, newCols: 80 + step, newRows: 24 + (step % 6))
        }

        XCTAssertEqual(session.columns, 95)
        XCTAssertEqual(session.rows, 27)
        XCTAssertEqual(
            tabAndCanvasInvalidations.count,
            0,
            "Live resize columns/rows updates must NOT invalidate TerminalTabState or CanvasViewState observers"
        )
        XCTAssertEqual(
            dimensionsInvalidations.count,
            1,
            "ViewportDimensionsState observers must receive grid dimension updates"
        )

        // 2. Verify SIGWINCH (setWinSize) coalescing & Live Resize HUD pill lifecycle
        view.simulateRunningProcessForWinSizeTesting = true
        var recordedHUDDimensions: [(cols: Int, rows: Int)?] = []
        view.onLiveResizeDimensionsChanged = { dims in
            recordedHUDDimensions.append(dims)
        }

        // Single discrete resize outside interactive drag sends PTY size immediately (0ms latency) and keeps HUD hidden
        view.sizeChanged(source: view, newCols: 100, newRows: 30)
        XCTAssertEqual(view.winSizeApplyCountForTesting, 1)
        XCTAssertFalse(view.hasPendingWinSizeForTesting)
        XCTAssertFalse(view.isLiveResizeHUDVisible, "Single non-interactive resize must not flash live-resize HUD pill")
        XCTAssertEqual(session.columns, 100)
        XCTAssertEqual(session.rows, 30)

        // Interactive divider drag: 30 rapid 120Hz steps coalesce PTY setWinSize while updating UI & HUD pill in real time
        view.isInteractiveDividerResizing = true
        for step in 1...30 {
            view.sizeChanged(source: view, newCols: 100 + step, newRows: 30 + (step % 8))
        }

        XCTAssertEqual(session.columns, 130, "Local UI columns must update immediately during coalesced drag")
        XCTAssertEqual(session.rows, 36, "Local UI rows must update immediately during coalesced drag")
        XCTAssertTrue(view.isLiveResizeHUDVisible, "Live-resize HUD pill must appear during interactive divider drag")
        XCTAssertEqual(view.liveResizeHUDText, "130 × 36")
        XCTAssertTrue(view.hasPendingWinSizeForTesting, "Rapid drag steps must coalesce into a single pending work item")
        XCTAssertEqual(view.winSizeApplyCountForTesting, 1, "Rapid synchronous burst must not spam synchronous setWinSize syscalls")

        // Ending interactive drag + flushPendingWindowSizeIfNeeded() flushes the final size immediately
        view.isInteractiveDividerResizing = false
        view.flushPendingWindowSizeIfNeeded()
        XCTAssertFalse(view.hasPendingWinSizeForTesting)
        XCTAssertEqual(view.winSizeApplyCountForTesting, 2, "flushPendingWindowSizeIfNeeded() must send final PTY size on drag end")
        XCTAssertTrue(view.isLiveResizeHUDVisible, "HUD pill remains briefly visible right as drag ends")

        // Auto-hides ~450ms after resize stops
        try await Task.sleep(for: .milliseconds(530))
        XCTAssertFalse(view.isLiveResizeHUDVisible, "Live-resize HUD pill must auto-hide 450ms after resize ends")
        XCTAssertNil(view.liveResizeHUDText)
        XCTAssertFalse(recordedHUDDimensions.isEmpty)
        if let lastHUDUpdate = recordedHUDDimensions.last {
            XCTAssertNil(lastHUDUpdate)
        }
    }

    // MARK: - 4. Workspace Divider Cursor Stack Safety & 15s Subagent Busy Title Lease

    func testWorkspaceDividerGrabNSViewCursorSafetyAndSubagentBusyTitleLease() async throws {
        _ = NSApplication.shared

        // 1. DividerGrabNSView must never push/pop unbalanced NSCursor stack entries and must clean up on window detach
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let root = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 200))
        let grab = DividerGrabNSView(frame: NSRect(x: 156, y: 0, width: 7, height: 200))
        var hoverStates: [Bool] = []
        var dragStarts = 0
        var dragEnds = 0
        grab.onHoverChanged = { hoverStates.append($0) }
        grab.onDragStart = { dragStarts += 1 }
        grab.onDragEnd = { dragEnds += 1 }
        root.addSubview(grab)
        window.contentView = root

        NSCursor.crosshair.push()
        let enter = try XCTUnwrap(NSEvent.enterExitEvent(
            with: .mouseEntered, location: NSPoint(x: 159, y: 100), modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 1, trackingNumber: 0, userData: nil
        ))
        let exit = try XCTUnwrap(NSEvent.enterExitEvent(
            with: .mouseExited, location: NSPoint(x: 20, y: 100), modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 2, trackingNumber: 0, userData: nil
        ))
        grab.mouseEntered(with: enter)
        XCTAssertEqual(hoverStates.last, true)
        grab.mouseExited(with: exit)
        XCTAssertEqual(hoverStates.last, false)
        NSCursor.pop()

        let down = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: NSPoint(x: 159, y: 100), modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 3, clickCount: 1, pressure: 1
        ))
        grab.mouseDown(with: down)
        XCTAssertTrue(grab.isDragging)
        XCTAssertEqual(dragStarts, 1)

        // Detaching mid-drag invokes onDragEnd and restores arrow cursor cleanly
        grab.removeFromSuperview()
        XCTAssertFalse(grab.isDragging)
        XCTAssertEqual(dragEnds, 1)
        XCTAssertEqual(hoverStates.last, false)
        XCTAssertEqual(NSCursor.current, NSCursor.arrow)

        // 2. Subagent busy OSC title lease (15,000ms) survives >2.2s thinking pauses while cancelling in 0ms on idle/Ctrl+C
        XCTAssertEqual(SSHTerminalSession.busyTitleLeaseDurationMilliseconds, 15_000)

        let server = ServerDefinition(name: "subagent-lease", host: "demo.invalid", username: "deploy")
        let session = SSHTerminalSession(server: server, isDemo: true, appearanceStore: makeTestAppearanceStore())
        session.showPreview()
        session.recordSubmittedCommandLine("deploy@subagent-lease:~$ claude")
        session.setTerminalTitle(source: session.terminal, title: "⠋ Subagent analyzing codebase")
        XCTAssertEqual(session.tabActivityState, .runningCommand)
        XCTAssertTrue(session.hasActiveBusyTitleLeaseForTesting)

        // Sleep 2.35s (past the old 2.2s premature timeout) and verify 运行中 (.runningCommand) stays active!
        try await Task.sleep(for: .milliseconds(2_350))
        XCTAssertEqual(
            session.tabActivityState,
            .runningCommand,
            "Active AI CLI / subagent thinking pause >2.2s must retain .runningCommand under 15s busy lease"
        )
        XCTAssertTrue(session.hasActiveBusyTitleLeaseForTesting)

        // Explicit idle OSC title cancels lease in 0ms
        session.setTerminalTitle(source: session.terminal, title: "✳ Subagent analyzing codebase")
        XCTAssertEqual(session.tabActivityState, .interactiveIdle)
        XCTAssertFalse(session.hasActiveBusyTitleLeaseForTesting)

        // Ctrl+C (interruptSent) also cancels busy lease in 0ms
        session.setTerminalTitle(source: session.terminal, title: "⠋ Running subagent")
        XCTAssertEqual(session.tabActivityState, .runningCommand)
        XCTAssertTrue(session.hasActiveBusyTitleLeaseForTesting)
        session.terminal.interruptSent?()
        XCTAssertEqual(session.tabActivityState, .interactiveIdle)
        XCTAssertFalse(session.hasActiveBusyTitleLeaseForTesting)
    }
}
