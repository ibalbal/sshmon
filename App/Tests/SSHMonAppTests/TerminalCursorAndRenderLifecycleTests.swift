import AppKit
import Observation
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
        return SSHTerminalSession(server: server, isDemo: isDemo, presenter: AuthenticationPresenter())
    }

    // MARK: - 1. Stuck AI CLI Mode Reset on Disconnect & Manual Reset

    func testDisconnectAndManualResetClearStuckAICLIModesWhilePreservingScrollback() {
        let session = makeSession()
        let view = session.terminal
        view.frame = NSRect(x: 0, y: 0, width: 720, height: 320)

        // Seed scrollback history before entering an AI CLI session
        for i in 0..<60 {
            view.feed(text: "history-line-\(i)\r\n")
        }
        let historyRowsBefore = view.getTerminal().buffer.yBase
        XCTAssertGreaterThan(historyRowsBefore, 20)

        // Simulate a connected session where an AI CLI activated hidden cursor, DEC 2026 sync output,
        // alt-screen, DECSTBM scroll region, mouse reporting, bracketed paste, and Kitty CSI-u flags.
        session.hasStarted = true
        session.status = .connected
        view.acceptsShellInput = true
        view.feed(text: "\u{1b}[?1049h\u{1b}[2;8r\u{1b}[?1000h\u{1b}[?2004h\u{1b}[>1u\u{1b}[?25l\u{1b}[?2026h")

        XCTAssertTrue(view.isAlternateScreen)
        XCTAssertTrue(view.isCursorHidden)
        XCTAssertTrue(view.getTerminal().isSynchronizedOutputActive)
        XCTAssertNotEqual(view.getTerminal().mouseMode, .off)
        XCTAssertFalse(view.getTerminal().keyboardEnhancementFlags.isEmpty)
        XCTAssertTrue(view.getTerminal().bracketedPasteMode)

        // Unexpected disconnect must automatically recover all transient VT/AI modes so the cursor
        // and prompt are never permanently hidden or locked when reconnecting.
        session.processTerminated(source: view, exitCode: 1)

        XCTAssertEqual(session.status, .failed)
        XCTAssertFalse(view.isAlternateScreen, "Disconnect must exit stuck alt-screen")
        XCTAssertFalse(view.isCursorHidden, "Disconnect must restore hidden DECTCEM cursor")
        XCTAssertFalse(view.getTerminal().isSynchronizedOutputActive, "Disconnect must clear stuck DEC 2026 sync output")
        XCTAssertEqual(view.getTerminal().mouseMode, .off, "Disconnect must disable stuck mouse reporting")
        XCTAssertTrue(view.getTerminal().keyboardEnhancementFlags.isEmpty, "Disconnect must clear Kitty keyboard flags")
        XCTAssertFalse(view.getTerminal().bracketedPasteMode, "Disconnect must disable bracketed paste")
        XCTAssertEqual(view.scrollbackDistance, 0)
        XCTAssertGreaterThanOrEqual(view.getTerminal().buffer.yBase, historyRowsBefore, "Normal scrollback history must be preserved")

        // Manual resetLocalTerminalState() must also recover stuck cursor + sync output + modes cleanly
        view.feed(text: "\u{1b}[?1049h\u{1b}[?25l\u{1b}[?2026h\u{1b}[?1002h\u{1b}[>3u")
        XCTAssertTrue(view.isCursorHidden)
        XCTAssertTrue(view.getTerminal().isSynchronizedOutputActive)
        view.resetLocalTerminalState()
        XCTAssertFalse(view.isCursorHidden)
        XCTAssertFalse(view.isAlternateScreen)
        XCTAssertFalse(view.getTerminal().isSynchronizedOutputActive)
        XCTAssertEqual(view.getTerminal().mouseMode, .off)
        XCTAssertTrue(view.getTerminal().keyboardEnhancementFlags.isEmpty)
    }

    // MARK: - 2. Persistent Container Swap, Re-Attachment Refresh & Deferred Focus

    func testContainerReattachRefreshDeferredFocusAndSafeDismantle() {
        let sessionA = makeSession(name: "tab-a")
        let sessionB = makeSession(name: "tab-b")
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
        let refreshesAfterInitialAttach = viewA.surfaceActivationRefreshCountForTesting
        XCTAssertGreaterThanOrEqual(refreshesAfterInitialAttach, 1)

        // Switch persistent container to Tab B, detaching Tab A cleanly
        container.install(terminal: viewB)
        XCTAssertNil(viewA.superview)
        XCTAssertTrue(viewB.superview === container)

        // Arm deferred focus on Tab A while detached (simulating activate(in:focus:) before SwiftUI mounts)
        viewA.requestFocusWhenAttached()
        XCTAssertTrue(viewA.pendingFocusOnAttach)

        // Switch back to Tab A: must trigger surface refresh AND fulfill deferred firstResponder!
        container.install(terminal: viewA)
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        XCTAssertTrue(viewA.superview === container)
        XCTAssertGreaterThan(viewA.surfaceActivationRefreshCountForTesting, refreshesAfterInitialAttach)
        XCTAssertFalse(viewA.pendingFocusOnAttach)
        XCTAssertTrue(window.firstResponder === viewA, "Deferred focus must be granted once view attaches to visible window")

        // Window occlusion becoming visible triggers a clean surface refresh
        let beforeOcclusion = viewA.surfaceActivationRefreshCountForTesting
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        XCTAssertGreaterThanOrEqual(viewA.surfaceActivationRefreshCountForTesting, beforeOcclusion)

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

    // MARK: - 3. Scrollback Return-To-Latest, DEC 2026 New-Output Tracking & Send Auto-Snap

    func testReturnToLatestSyncOutputTrackingAndSendSessionBytesAutoSnap() {
        let session = makeSession(name: "scroll-host", isDemo: true)
        let view = session.terminal
        view.frame = NSRect(x: 0, y: 0, width: 700, height: 300)
        view.acceptsShellInput = true

        var sentBytes: [[UInt8]] = []
        view.inProcessCallbacks = SSHShellView.InProcessTerminalCallbacks(
            isRunning: { true },
            sendData: { sentBytes.append($0) },
            resize: { _, _ in },
            terminate: {}
        )

        for idx in 0..<80 {
            view.feed(text: "scroll-row-\(idx)\r\n")
        }

        // Scroll up partially (fractional pixel + history rows)
        view.smoothScroll(pixelDeltaY: 42, began: true, ended: true)
        XCTAssertTrue(view.scrollbackDistance > 0 || view.getTerminal().isUserScrolling)

        // Receive output split across DEC 2026 sync frame chunks while scrolled up -> must still surface hasNewOutput!
        let syncStartPayload = Array("\u{1b}[?2026h\r\nAI streamed line during sync frame\r\n".utf8)
        let syncEndPayload = Array("\u{1b}[?2026l".utf8)
        view.dataReceived(slice: syncStartPayload[...])
        XCTAssertTrue(view.getTerminal().isSynchronizedOutputActive)
        XCTAssertTrue(view.pendingSyncNewOutput)
        view.dataReceived(slice: syncEndPayload[...])
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        XCTAssertGreaterThan(session.historyOffset, 0)
        XCTAssertTrue(session.overlayState.isScrolledBack)
        XCTAssertTrue(session.hasNewOutput, "New output delivered inside DEC 2026 while scrolled up must preserve hasNewOutput")

        // Sending session bytes while scrolled up snaps viewport back to live bottom before sending
        view.sendSessionBytes(Array("echo hi\r".utf8))
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        XCTAssertEqual(view.scrollbackDistance, 0)
        XCTAssertFalse(view.getTerminal().isUserScrolling)
        XCTAssertEqual(view.subRowPixelOffset, 0, accuracy: 0.001)
        XCTAssertEqual(sentBytes.count, 1)

        // Sub-row fractional scroll followed by returnToLatest() unconditionally clears userScrolling & subRowPixelOffset
        view.smoothScroll(pixelDeltaY: 7.5, began: true, ended: true)
        XCTAssertTrue(view.getTerminal().isUserScrolling)
        view.returnToLatest()
        XCTAssertEqual(view.scrollbackDistance, 0)
        XCTAssertFalse(view.getTerminal().isUserScrolling)
        XCTAssertEqual(view.subRowPixelOffset, 0, accuracy: 0.001)
    }

    // MARK: - 4. Attached prepareViewport Non-Interference & Idempotent PTY Size Sync

    func testPrepareViewportSkipsAttachedTerminalAndSyncPtyDeduplicates() {
        let session = makeSession(name: "geom-host")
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

        // Verify syncPtyWindowSizeIfNeeded() deduplicates unchanged dimensions and re-sends when forced or reset
        var sentResizes: [(Int, Int)] = []
        view.inProcessCallbacks = SSHShellView.InProcessTerminalCallbacks(
            isRunning: { true },
            sendData: { _ in },
            resize: { cols, rows in sentResizes.append((cols, rows)) },
            terminate: {}
        )
        view.resetSyncedPtyDimensions()
        view.syncPtyWindowSizeIfNeeded()
        XCTAssertEqual(sentResizes.count, 1)

        view.syncPtyWindowSizeIfNeeded()
        XCTAssertEqual(sentResizes.count, 1, "Idempotent syncPtyWindowSizeIfNeeded must not spam duplicate SIGWINCH")

        view.syncPtyWindowSizeIfNeeded(force: true)
        XCTAssertEqual(sentResizes.count, 2, "Forced sync (e.g. Relay<->Direct migration) must resend PTY size")
    }

    // MARK: - 5. Anti-Idle AI CLI Guard & Non-Perturbing Keepalive

    func testAntiIdleGuardBlocksNormalScreenAICLIAndKeepaliveDoesNotPerturbInput() {
        let session = makeSession(name: "anti-idle-host")
        let view = session.terminal
        session.hasStarted = true
        session.status = .connected
        view.acceptsShellInput = true

        // Idle normal shell prompt with no recent typing/output -> allowed
        XCTAssertTrue(session.canSendShellAntiIdleKeepalive)

        // Normal-screen interactive AI CLI -> MUST be blocked (never inject 0x00 into Claude Code / Gemini CLI)
        session.foregroundMode = .interactiveCLI
        XCTAssertFalse(session.canSendShellAntiIdleKeepalive)

        // Back to shellPrompt, but hidden cursor -> blocked
        session.resetToShellPrompt()
        XCTAssertTrue(session.canSendShellAntiIdleKeepalive)
        view.feed(text: "\u{1b}[?25l")
        XCTAssertFalse(session.canSendShellAntiIdleKeepalive)
        view.feed(text: "\u{1b}[?25h")
        XCTAssertTrue(session.canSendShellAntiIdleKeepalive)

        // Kitty keyboard enhancement flags active -> blocked
        view.feed(text: "\u{1b}[>1u")
        XCTAssertFalse(session.canSendShellAntiIdleKeepalive)
        view.feed(text: "\u{1b}[<u")
        XCTAssertTrue(session.canSendShellAntiIdleKeepalive)

        // Recent live output -> blocked
        view.markLiveOutputReceived(.now)
        XCTAssertFalse(session.canSendShellAntiIdleKeepalive)

        // sendKeepaliveBytes must NOT update lastUserTypingAt
        var sent: [[UInt8]] = []
        view.inProcessCallbacks = SSHShellView.InProcessTerminalCallbacks(
            isRunning: { true },
            sendData: { sent.append($0) },
            resize: { _, _ in },
            terminate: {}
        )
        view.markUserTyping(nil)
        view.sendKeepaliveBytes([0x00])
        XCTAssertEqual(sent, [[0x00]])
        XCTAssertNil(view.lastUserTypingAt, "Keepalive NUL must never forge user typing activity")
    }

    // MARK: - 6. Wake Liveness Check Protects Live Output & Retries Transient Timeouts

    func testWakeLivenessCheckProtectsLiveOutputAndRequiresConfirmationRetry() async throws {
        let server = ServerDefinition(name: "wake-host", host: "10.0.0.99", username: "deploy")
        let driver = TerminalConnectionDriver(
            server: server,
            jumpHost: nil,
            presenter: AuthenticationPresenter(),
            useSavedCredentials: { true },
            netdURLProvider: { nil },
            meshControlSocketProvider: { nil },
            ensureMeshDaemonReady: { true }
        )

        // Case 1: Recent live output flowing -> never kills session even if probe would fail
        let view1 = SSHShellView(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
        view1.inProcessCallbacks = SSHShellView.InProcessTerminalCallbacks(
            isRunning: { true }, sendData: { _ in }, resize: { _, _ in }, terminate: {}
        )
        view1.markLiveOutputReceived(.now)
        let broken1 = CounterBox()
        let probe1 = CounterBox()
        driver.scheduleWakeLivenessCheck(
            terminal: view1,
            settleDelay: .milliseconds(10),
            retryDelay: .milliseconds(15),
            isConnected: { true },
            onBroken: { _ in broken1.count += 1 },
            probeAlive: {
                probe1.count += 1
                return false
            }
        )
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(broken1.count, 0, "Actively streaming terminal must never be killed by wake check")
        XCTAssertEqual(probe1.count, 0)

        // Case 2: First probe times out (false), confirmation retry succeeds (true) -> stays alive
        let view2 = SSHShellView(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
        view2.inProcessCallbacks = SSHShellView.InProcessTerminalCallbacks(
            isRunning: { true }, sendData: { _ in }, resize: { _, _ in }, terminate: {}
        )
        let broken2 = CounterBox()
        let probe2 = CounterBox()
        driver.scheduleWakeLivenessCheck(
            terminal: view2,
            settleDelay: .milliseconds(10),
            retryDelay: .milliseconds(15),
            isConnected: { true },
            onBroken: { _ in broken2.count += 1 },
            probeAlive: {
                probe2.count += 1
                return probe2.count >= 2
            }
        )
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(probe2.count, 2, "Single transient timeout must trigger confirmation retry")
        XCTAssertEqual(broken2.count, 0, "Session recovering on confirmation retry must not be torn down")

        // Case 3: Both probes fail with no live output -> cleanly reports broken
        let view3 = SSHShellView(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
        view3.inProcessCallbacks = SSHShellView.InProcessTerminalCallbacks(
            isRunning: { true }, sendData: { _ in }, resize: { _, _ in }, terminate: {}
        )
        let broken3 = CounterBox()
        let probe3 = CounterBox()
        driver.scheduleWakeLivenessCheck(
            terminal: view3,
            settleDelay: .milliseconds(10),
            retryDelay: .milliseconds(15),
            isConnected: { true },
            onBroken: { _ in broken3.count += 1 },
            probeAlive: {
                probe3.count += 1
                return false
            }
        )
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(probe3.count, 2)
        XCTAssertEqual(broken3.count, 1, "Confirmed dead transport must invoke onBroken once")
    }

    // MARK: - 7. ViewportOverlayState Isolation & Opaque Terminal Pane Host

    func testViewportOverlayStateIsolatesScrollPillsFromPerLineScrollOffsetUpdates() {
        let session = makeSession(name: "obs-overlay", isDemo: true)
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
            _ = session.overlayState.directUpgradePhase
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
