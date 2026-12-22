import AppKit
import Observation
import SSHMonTestSupport
import XCTest
@testable import SwiftTerm
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

@MainActor
final class TerminalCursorAndRenderLifecycleTests: XCTestCase {

    private final class CounterBox: @unchecked Sendable {
        var count = 0
    }

    private func makeSession(name: String = "render-host", isDemo: Bool = false) -> SSHTerminalSession {
        _ = NSApplication.shared
        let server = ServerDefinition(name: name, host: "10.0.0.42", username: "deploy")
        return SSHTerminalSession(server: server, isDemo: isDemo, appearanceStore: makeTestAppearanceStore())
    }

    private func makeLiveSession(
        name: String,
        frame: NSRect = NSRect(x: 0, y: 0, width: 720, height: 320)
    ) async throws -> (session: SSHTerminalSession, pty: FakePTYHandle, core: TerminalSessionCore) {
        _ = NSApplication.shared
        let route = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 6, observedAt: .now)
        let service = FakeConnectionService(defaultRoute: route)
        let server = ServerDefinition(name: name, host: "10.0.0.42", username: "deploy")
        let session = SSHTerminalSession(
            server: server,
            isDemo: false,
            connectionService: service,
            appearanceStore: makeTestAppearanceStore()
        )
        session.shellIntegrationAutoInject = false
        session.terminal.frame = frame
        session.refreshDimensions()
        let pty = try await openAirTTYTestTerminal(session, using: service, route: route)
        let core = try XCTUnwrap(session.core)
        return (session, pty, core)
    }

    // MARK: - 1. Stuck AI CLI Mode Reset Preserving Scrollback

    func testManualModeResetClearsStuckAICLIModesWhilePreservingScrollback() async throws {
        let (session, pty, core) = try await makeLiveSession(name: "render-host")
        defer { session.stop() }
        let view = session.terminal

        // Seed scrollback history before entering an AI CLI session
        pty.emitOutput((0..<60).map { "history-line-\($0)\r\n" }.joined())
        _ = try await waitForAirTTYTerminalOutput(session, containing: "history-line-59")
        try await waitForAirTTYTerminalState("scrollback bottomLine published") {
            core.state.scroll.bottomLine > 20
        }
        let historyRowsBefore = core.state.scroll.bottomLine
        XCTAssertGreaterThan(historyRowsBefore, 20)

        // Activate hidden cursor, DEC 2026 sync output, alt-screen, mouse reporting, bracketed paste, Kitty CSI-u.
        pty.emitOutput("\u{1b}[?1049h\u{1b}[2;8r\u{1b}[?1000h\u{1b}[?2004h\u{1b}[>1u\u{1b}[?25l\u{1b}[?2026h")
        try await waitForAirTTYTerminalState("stuck AI modes active") {
            view.isAlternateScreen && view.isCursorHidden && core.state.modes.mouseReportingEnabled
        }

        // Manual resetTerminalState() must recover stuck cursor + sync output + modes cleanly while preserving scrollback.
        session.resetTerminalState()
        try await waitForAirTTYTerminalState("modes recovered") {
            !view.isAlternateScreen && !view.isCursorHidden && !core.state.modes.mouseReportingEnabled
        }
        XCTAssertFalse(core.state.modes.bracketedPasteMode)
        XCTAssertEqual(view.scrollbackDistance, 0)
        XCTAssertGreaterThanOrEqual(core.state.scroll.bottomLine, historyRowsBefore, "Normal scrollback history must be preserved")
    }

    // MARK: - 2. Persistent Container Swap, Deferred Focus & Safe Dismantle

    func testContainerReattachDeferredFocusAndSafeDismantle() async throws {
        let sessionA = makeSession(name: "tab-a")
        let sessionB = makeSession(name: "tab-b")
        defer {
            sessionA.stop()
            sessionB.stop()
        }
        let viewA = sessionA.terminal
        let viewB = sessionB.terminal

        let window = NSWindow(
            contentRect: NSRect(x: 40, y: 40, width: 760, height: 420),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let container = TerminalContainer(terminal: viewA)
        container.frame = NSRect(x: 0, y: 0, width: 760, height: 420)
        window.contentView = container
        window.orderFrontRegardless()
        container.layoutSubtreeIfNeeded()

        XCTAssertTrue(viewA.window === window)

        // Switch persistent container to Tab B, detaching Tab A cleanly
        container.install(terminal: viewB)
        XCTAssertNil(viewA.superview)
        XCTAssertTrue(viewB.superview === container)

        // Arm deferred focus on Tab A while detached (simulating activate(in:focus:) before SwiftUI mounts)
        viewA.requestFocusWhenAttached()
        XCTAssertTrue(viewA.pendingFocusOnAttach)

        // Switch back to Tab A: must fulfill deferred firstResponder!
        container.install(terminal: viewA)
        try await waitForAirTTYTerminalState("deferred focus fulfilled") {
            !viewA.pendingFocusOnAttach && window.firstResponder === viewA
        }
        XCTAssertTrue(viewA.superview === container)

        // Reparenting viewA to a second container while first container dismantles must NOT detach viewA from container2
        let container2 = TerminalContainer(terminal: viewA)
        XCTAssertTrue(viewA.superview === container2)
        container.detachIfOwned()
        XCTAssertTrue(viewA.superview === container2, "Old container dismantle must not steal terminal adopted by new container")

        // Re-installing viewA into container2 if externally detached re-attaches even when terminal === next
        viewA.removeFromSuperview()
        XCTAssertNil(viewA.superview)
        container2.install(terminal: viewA)
        XCTAssertTrue(viewA.superview === container2)
    }

    // MARK: - 3. Scrollback Return-To-Latest & Input Auto-Snap

    func testReturnToLatestSmoothScrollAndInputAutoSnap() async throws {
        let (session, pty, core) = try await makeLiveSession(
            name: "scroll-host",
            frame: NSRect(x: 0, y: 0, width: 700, height: 300)
        )
        defer { session.stop() }
        let view = session.terminal

        pty.emitOutput((0..<80).map { "scroll-row-\($0)\r\n" }.joined())
        _ = try await waitForAirTTYTerminalOutput(session, containing: "scroll-row-79")

        // Scroll up partially (fractional pixel + history rows)
        view.applySmoothScroll(pixelDeltaY: 42, began: true, ended: true)
        XCTAssertGreaterThan(view.scrollbackDistance, 0)

        // Sending input while scrolled up snaps viewport back to live bottom via inputFollowRequested
        core.send(.text("echo hi\r"))
        try await waitForAirTTYTerminalState("input snapped to latest") {
            view.scrollbackDistance == 0 && pty.writtenData.contains(Data("echo hi\r".utf8))
        }
        XCTAssertEqual(view.subrowOffset, 0, accuracy: 0.001)

        // Sub-row fractional scroll followed by returnToLatest() unconditionally clears subrowOffset
        view.applySmoothScroll(pixelDeltaY: 7.5, began: true, ended: true)
        view.returnToLatest()
        XCTAssertEqual(view.scrollbackDistance, 0)
        XCTAssertEqual(view.subrowOffset, 0, accuracy: 0.001)
    }

    // MARK: - 4. Attached prepareViewport Non-Interference

    func testPrepareViewportSkipsAttachedTerminal() {
        let session = makeSession(name: "geom-host")
        defer { session.stop() }
        let view = session.terminal

        // Unattached terminal IS pre-sized by prepareViewport
        XCTAssertNil(view.superview)
        session.prepareViewport(windowSize: CGSize(width: 1_000, height: 600), monitorWidth: 260, sftpWidth: 0)
        XCTAssertEqual(view.frame.size, CGSize(width: 715, height: 528))

        // Once mounted inside TerminalContainer, prepareViewport must NOT fight TerminalContainer.layout()
        let container = TerminalContainer(terminal: view)
        container.frame = NSRect(x: 0, y: 0, width: 640, height: 400)
        container.layoutSubtreeIfNeeded()
        let layoutFrame = view.frame
        XCTAssertEqual(layoutFrame.origin.x, 12, accuracy: 0.5)
        XCTAssertEqual(layoutFrame.origin.y, 4, accuracy: 0.5)

        session.prepareViewport(windowSize: CGSize(width: 1_200, height: 800), monitorWidth: 260, sftpWidth: 0)
        XCTAssertEqual(view.frame, layoutFrame, "prepareViewport must never overwrite an attached terminal's frame or origin")
    }

    // MARK: - 5. ViewportOverlayState Isolation

    func testViewportOverlayStateIsolatesScrollPillsFromPerLineScrollOffsetUpdates() {
        let session = makeSession(name: "obs-overlay", isDemo: true)
        defer { session.stop() }
        session.showPreview()

        // First enter scrolled-back state
        session.updateViewport(offset: 1, newOutput: false)
        XCTAssertTrue(session.overlayState.isScrolledBack)

        let pillsInvalidations = CounterBox()
        withObservationTracking {
            _ = session.overlayState.isScrolledBack
            _ = session.overlayState.hasNewOutput
            _ = session.overlayState.copiedBannerVisible
            _ = session.overlayState.isAutoReconnecting
        } onChange: {
            pillsInvalidations.count += 1
        }

        let offsetInvalidations = CounterBox()
        withObservationTracking {
            _ = session.overlayState.historyOffset
        } onChange: {
            offsetInvalidations.count += 1
        }

        // Scroll across 40 lines while already scrolled back: status bar readout updates,
        // while floating overlay pills receive ZERO invalidations!
        for line in 2...40 {
            session.updateViewport(offset: line, newOutput: false)
        }
        XCTAssertEqual(offsetInvalidations.count, 1)
        XCTAssertEqual(pillsInvalidations.count, 0, "Per-line scroll offset changes must not invalidate floating overlay pills")

        // Returning to latest flips isScrolledBack -> true to false -> notifies overlay pills once
        session.updateViewport(offset: 0, newOutput: false)
        XCTAssertFalse(session.overlayState.isScrolledBack)
        XCTAssertEqual(pillsInvalidations.count, 1)
    }
}
