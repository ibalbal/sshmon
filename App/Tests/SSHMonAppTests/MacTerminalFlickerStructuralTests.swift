import AppKit
import Foundation
import Observation
import os
import SSHMonCore
import SSHMonTestSupport
@testable import SwiftTerm
import SwiftUI
import XCTest
@testable import SSHMonApp

/// Deterministic structural regression suite for TERM-flicker-fix (F1 + F3 + F4).
/// Uses an injectable `ManualViewportFitClock` with zero `Task.sleep` and zero `Task.yield`.
@MainActor
final class MacTerminalFlickerStructuralTests: XCTestCase {
    @MainActor
    final class ManualViewportFitClock: ViewportFitClock {
        private final class EntryToken: ViewportFitTimerToken {
            private let cancelledFlag = OSAllocatedUnfairLock(initialState: false)
            var isCancelled: Bool { cancelledFlag.withLock { $0 } }
            func cancel() { cancelledFlag.withLock { $0 = true } }
        }

        private struct ScheduledEntry {
            let deadline: ContinuousClock.Instant
            let token: EntryToken
            let handler: @MainActor () -> Void
        }

        private(set) var now: ContinuousClock.Instant
        private var entries: [ScheduledEntry] = []
        private(set) var scheduledCount = 0

        init(start: ContinuousClock.Instant = .now) {
            self.now = start
        }

        var activeTimerCount: Int {
            entries.filter { !$0.token.isCancelled }.count
        }

        func scheduleOneShot(
            after delay: Duration,
            handler: @escaping @MainActor () -> Void
        ) -> any ViewportFitTimerToken {
            scheduledCount += 1
            let token = EntryToken()
            let clamped = delay < .zero ? .zero : delay
            entries.append(ScheduledEntry(deadline: now.advanced(by: clamped), token: token, handler: handler))
            return token
        }

        func advance(by duration: Duration) {
            now = now.advanced(by: duration)
            var due: [ScheduledEntry] = []
            entries.removeAll { entry in
                if entry.token.isCancelled { return true }
                if entry.deadline <= now {
                    due.append(entry)
                    return true
                }
                return false
            }
            for entry in due where !entry.token.isCancelled {
                entry.handler()
            }
        }
    }

    // MARK: - F1: Drag + Non-Drag Resize -> .converging (No Banner, Scale 1.0, 1 Resize) -> Deterministic Settle

    func testControllerNonDragAndDragResizeConvergeWithoutBannerOscillationAndSettleAtDeadline() async throws {
        let route = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 5, observedAt: .now)
        let service = FakeConnectionService(defaultRoute: route)
        service.scriptPTYMetadata([.init(
            ptySessionID: "pty-f1-ctrl", resumed: false, shellGeneration: 1,
            control: AirTTYPTYControlState(role: .controller, writeMode: "exclusive", controllerDeviceName: "This Mac"),
            accessScope: .owner, detachOffset: 0, exitCode: 0
        )])
        let session = SSHTerminalSession(
            server: ServerDefinition(name: "f1-ctrl", host: "127.0.0.1"),
            isDemo: false, connectionService: service, appearanceStore: makeTestAppearanceStore()
        )
        defer { session.stop() }
        let clock = ManualViewportFitClock()
        session.host.setViewportFitClock(clock, settleWindow: .milliseconds(500))

        let pty = try await openAirTTYTestTerminal(session, using: service, route: route)
        let initialSize = session.localViewportCapacity
        pty.emitEvent(.outputSize(cols: initialSize.cols, rows: initialSize.rows, atOffset: 0))
        try await waitForAirTTYTerminalState("controller attached at matching size") {
            session.viewportFit == .matched && session.remoteGridSize == initialSize
        }

        let resizes = OSAllocatedUnfairLock(initialState: [TerminalSize]())
        let (resizeStream, resizeCont) = AsyncStream<TerminalSize>.makeStream()
        defer { resizeCont.finish() }
        pty.setResizeAction { sz in
            resizes.withLock { $0.append(sz) }
            resizeCont.yield(sz)
        }

        // Non-drag resize (e.g. sidebar toggle / font zoom / tab switch) shrinks frame:
        session.terminal.frame = NSRect(x: 0, y: 0, width: 380, height: 220)
        session.terminal.layoutSubtreeIfNeeded()

        let shrunkSize = session.localViewportCapacity
        XCTAssertNotEqual(shrunkSize, initialSize)
        XCTAssertEqual(session.viewportFit, .converging(target: shrunkSize))
        XCTAssertEqual(session.surfaceView.presentationState.transform.viewportScalePolicy, .naturalScale)

        let banner = TerminalSessionStatusBanner(
            session: session, isDark: true,
            primaryText: .white, secondary: .secondary, mint: .green, lineSeparator: .gray
        )
        XCTAssertNil(banner.primaryState, "Controller converging resize must emit zero top layout banner")
        XCTAssertNil(TerminalViewportFitHUD.hudText(for: session.viewportFit), "HUD stays hidden while converging")
        XCTAssertEqual(clock.activeTimerCount, 1, "Single bounded settle timer armed")

        // Verify exactly 1 transport resize delivered (no oscillation cascade).
        let receivedResize = try await nextAirTTYTestEvent(resizeStream, "single controller resize sent")
        XCTAssertEqual(receivedResize, shrunkSize)
        XCTAssertEqual(resizes.withLock { $0 }.count, 1)

        // Advance 499ms: still converging (no flicker).
        clock.advance(by: .milliseconds(499))
        XCTAssertEqual(session.viewportFit, .converging(target: shrunkSize))
        XCTAssertEqual(session.surfaceView.presentationState.transform.viewportScalePolicy, .naturalScale)

        // Advance 1ms to 500ms deadline while host stayed clamped -> deterministically settles to .constrained!
        let fitInvalidations = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking { _ = session.viewportFit } onChange: {
            fitInvalidations.withLock { $0 += 1 }
        }
        clock.advance(by: .milliseconds(1))
        XCTAssertEqual(fitInvalidations.withLock { $0 }, 1)
        XCTAssertEqual(session.viewportFit, .constrained(remote: initialSize, reason: .differentGrid))
        XCTAssertEqual(session.surfaceView.presentationState.transform.viewportScalePolicy, .autoFit)
        XCTAssertNil(banner.primaryState, "Writable constrained state never inserts a top layout banner")
        XCTAssertEqual(
            TerminalViewportFitHUD.hudText(for: session.viewportFit),
            TerminalSessionStatusBanner.constrainedWritableBannerText(remoteSize: initialSize)
        )
        XCTAssertEqual(clock.activeTimerCount, 0)

        // Drag active holds .converging without arming a timer, then settles cleanly when drag ends.
        session.terminal.isInteractiveDividerResizing = true
        XCTAssertEqual(session.viewportFit, .converging(target: shrunkSize))
        XCTAssertEqual(session.surfaceView.presentationState.transform.viewportScalePolicy, .naturalScale)
        XCTAssertEqual(clock.activeTimerCount, 0)
        session.terminal.isInteractiveDividerResizing = false
        XCTAssertEqual(session.viewportFit, .constrained(remote: initialSize, reason: .differentGrid))

        // Host echoes exact matching size -> .matched, scale returns to .naturalScale, HUD clears.
        pty.emitEvent(.outputSize(cols: shrunkSize.cols, rows: shrunkSize.rows, atOffset: 0))
        try await waitForAirTTYTerminalState("controller echoed matching size") {
            session.viewportFit == .matched
        }
        XCTAssertEqual(session.surfaceView.presentationState.transform.viewportScalePolicy, .naturalScale)
        XCTAssertNil(TerminalViewportFitHUD.hudText(for: session.viewportFit))
    }

    // MARK: - F1: Mid-Drag Tab Switch (A -> B -> A) Releases Old Split Interaction & Settles Out of .converging

    func testMidDragTabSwitchReleasesOriginalSplitInteractionAndNeverSticksInConverging() async throws {
        _ = NSApplication.shared
        let route = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 5, observedAt: .now)
        let service = FakeConnectionService(defaultRoute: route)
        service.scriptPTYMetadata([
            .init(
                ptySessionID: "pty-drag-a", resumed: false, shellGeneration: 1,
                control: AirTTYPTYControlState(role: .controller, writeMode: "exclusive", controllerDeviceName: "This Mac"),
                accessScope: .owner, detachOffset: 0, exitCode: 0
            )
        ])
        let appearance = makeTestAppearanceStore()
        let server = ServerDefinition(name: "drag-host", host: "127.0.0.1")
        let tabA = SSHTerminalSession(server: server, isDemo: false, connectionService: service, appearanceStore: appearance)
        let tabB = SSHTerminalSession(server: server, isDemo: true, appearanceStore: appearance)
        defer { tabA.stop(); tabB.stop() }
        let clock = ManualViewportFitClock()
        tabA.host.setViewportFitClock(clock, settleWindow: .milliseconds(500))

        let ptyA = try await openAirTTYTestTerminal(tabA, using: service, route: route)
        let clampedRemote = TerminalSize(cols: 120, rows: 36)
        ptyA.emitEvent(.outputSize(cols: clampedRemote.cols, rows: clampedRemote.rows, atOffset: 0))
        try await waitForAirTTYTerminalState("tabA attached") { tabA.remoteGridSize == clampedRemote }

        tabA.splitContainer.splitFocused(.horizontal)
        tabB.splitContainer.splitFocused(.horizontal)
        let hostState = HostState(server: server, defaults: .init())

        func makeConfig(for session: SSHTerminalSession) -> WorkbenchTerminalStageHost.Configuration {
            .remote(.init(
                session: session, hostState: hostState, tabs: [tabA, tabB], availableServers: [server],
                toggleSFTP: {}, selectTab: { _ in }, closeTab: { _ in }, addSameServerTab: {},
                openTabInCurrentDirectory: { _ in }, openServerTab: { _ in },
                stepSession: { _ in }, selectSessionIndex: { _ in }, connect: {}
            ))
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 420),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let hosting = NSHostingView(rootView: WorkbenchTerminalStageHost(configuration: makeConfig(for: tabA)))
        hosting.frame = NSRect(x: 0, y: 0, width: 760, height: 420)
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()

        // Start dragging Tab A's split divider (enters interactive resize -> .converging).
        let grabA = try XCTUnwrap(findFirst(SplitDividerGrabNSView.self, in: hosting))
        let downEvent = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: NSPoint(x: 380, y: 200), modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
        ))
        grabA.mouseDown(with: downEvent)
        XCTAssertTrue(grabA.isDragging)
        XCTAssertTrue(tabA.terminal.isInteractiveDividerResizing)
        XCTAssertTrue(tabA.viewportFit.isConverging)

        // Switch Tab A -> Tab B MID-DRAG (without releasing mouseUp first)!
        hosting.rootView = WorkbenchTerminalStageHost(configuration: makeConfig(for: tabB))
        hosting.layoutSubtreeIfNeeded()

        XCTAssertFalse(tabA.terminal.isInteractiveDividerResizing, "Tab switch mid-drag MUST release Tab A's drag state")
        XCTAssertFalse(tabB.terminal.isInteractiveDividerResizing, "Tab B must never inherit Tab A's active drag")

        // Also test reusing the exact same SplitDividerGrabNSView with a new splitID directly:
        let reusedGrab = SplitDividerGrabNSView(frame: NSRect(x: 0, y: 0, width: 8, height: 300))
        let splitIDA = UUID()
        let splitIDB = UUID()
        reusedGrab.updateTarget(
            splitID: splitIDA, axis: .horizontal, onHoverChanged: { _ in },
            onBeginDrag: {
                TerminalSplitTreeView<EmptyView>.makeSplitDragSession(
                    splitContainer: tabA.splitContainer, splitID: splitIDA, initialRatio: 0.5, dragSpan: 700
                )
            },
            onDoubleClick: {}
        )
        reusedGrab.mouseDown(with: downEvent)
        XCTAssertTrue(tabA.terminal.isInteractiveDividerResizing)
        reusedGrab.updateTarget(
            splitID: splitIDB, axis: .horizontal, onHoverChanged: { _ in },
            onBeginDrag: {
                TerminalSplitTreeView<EmptyView>.makeSplitDragSession(
                    splitContainer: tabB.splitContainer, splitID: splitIDB, initialRatio: 0.5, dragSpan: 700
                )
            },
            onDoubleClick: {}
        )
        XCTAssertFalse(reusedGrab.isDragging)
        XCTAssertFalse(tabA.terminal.isInteractiveDividerResizing)

        // Switch back to Tab A and advance past settleWindow -> Tab A MUST settle to .constrained (never stuck)!
        hosting.rootView = WorkbenchTerminalStageHost(configuration: makeConfig(for: tabA))
        hosting.layoutSubtreeIfNeeded()
        clock.advance(by: .milliseconds(501))
        XCTAssertEqual(tabA.viewportFit, .constrained(remote: clampedRemote, reason: .differentGrid))
        XCTAssertEqual(clock.activeTimerCount, 0)
    }

    // MARK: - F1: Sticky Command Banner Hidden at Bottom, Floating Overlay When Scrolled Back

    func testStickyCommandBannerHiddenAtBottomForRunningCommandAndOverlayWithoutFrameShiftWhenScrolledBack() async throws {
        let driver = RecordingMacTerminalSessionDriver(writable: true)
        driver.state.modes = TerminalModeSnapshot(alternateScreen: false)
        driver.state.semanticRevision = 1
        driver.semanticSnapshotResult = TerminalSemanticSnapshot(
            sessionID: driver.id, revision: 1, bufferGeneration: 1, reflowGeneration: 0, historyTrimBaseline: 0,
            blocks: [
                SemanticCommandBlock(
                    id: 101, phase: .running, promptRowRange: 0...0, promptStartCol: 0,
                    commandRowRange: 0...0, commandStartCol: 2, outputRowRange: 1...60,
                    commandText: "claude", exitCode: nil, startTime: Date().addingTimeInterval(-10), endTime: nil
                )
            ]
        )

        let shell = SSHShellView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        let surface = StubMacTerminalSurfaceHost(frame: shell.bounds)
        shell.bind(driver: driver, surfaceHost: surface)
        await shell.refreshSemanticSnapshot(force: true)

        driver.state.scroll = TerminalScrollState(
            topLine: 40, bottomLine: 40, isUserScrolling: false, unseenLinesBelow: 0, scrollbackLimit: 10_000
        )
        XCTAssertEqual(shell.scrollbackDistance, 0)
        XCTAssertNil(shell.resolveStickyCommandBanner(), "Sticky banner must stay hidden at bottom for a running TUI")

        driver.state.scroll = TerminalScrollState(
            topLine: 20, bottomLine: 40, isUserScrolling: true, unseenLinesBelow: 0, scrollbackLimit: 10_000
        )
        XCTAssertEqual(shell.scrollbackDistance, 20)
        let banner = try XCTUnwrap(shell.resolveStickyCommandBanner())
        XCTAssertEqual(banner.commandText, "claude")

        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sticky-overlay-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            if FileManager.default.fileExists(atPath: tempDir.path) {
                try FileManager.default.removeItem(at: tempDir)
            }
        }
        let localSession = LocalPTYSession(
            request: WorkbenchLaunchRequest(nodeID: WorkbenchNodeItem.localMacNodeID, directory: "~", preset: .loginShell, customCommand: ""),
            isDemo: true, isDark: true, defaults: .init(), appearanceStore: makeTestAppearanceStore(),
            connectionService: nil, localPTYLauncher: nil, checkpoints: TerminalCheckpointStore(directory: tempDir)
        )
        let hostView = NSHostingView(rootView: WorkbenchLocalTerminalPane(activeSession: localSession, onRestartSession: {}))
        hostView.frame = NSRect(x: 0, y: 0, width: 640, height: 360)
        hostView.layoutSubtreeIfNeeded()
        let frameWithoutBanner = localSession.terminal.frame

        localSession.host.overlay.stickyCommandBanner = banner
        hostView.layoutSubtreeIfNeeded()
        XCTAssertEqual(localSession.terminal.frame, frameWithoutBanner, "Floating sticky overlay must never shift terminal frame")
    }

    // MARK: - F1: Narrow Split + Long Device Name Observer Banner Keeps Terminal Frame Invariant

    func testNarrowSplitObserverMatchedVsMismatchedKeepsTerminalFrameHeightInvariant() async throws {
        _ = NSApplication.shared
        let longDeviceName = "Engineering-UltraWide-MacBook-Pro-16-Inch-With-Extremely-Long-Hostname-For-Wrapping-Check"
        let route = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 5, observedAt: .now)
        let service = FakeConnectionService(defaultRoute: route)
        service.scriptPTYMetadata([.init(
            ptySessionID: "pty-narrow-obs", resumed: false, shellGeneration: 1,
            control: AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: longDeviceName),
            accessScope: .owner, detachOffset: 0, exitCode: 0
        )])
        let server = ServerDefinition(name: "narrow-obs", host: "127.0.0.1")
        let remote = SSHTerminalSession(
            server: server, isDemo: false, connectionService: service, appearanceStore: makeTestAppearanceStore()
        )
        defer { remote.stop() }
        let pty = try await openAirTTYTestTerminal(remote, using: service, route: route)

        let narrowRect = NSRect(x: 0, y: 0, width: 220, height: 260)
        let remoteWin = NSWindow(contentRect: narrowRect, styleMask: [.titled], backing: .buffered, defer: false)
        remoteWin.isReleasedWhenClosed = false
        defer { remoteWin.close() }
        let remoteHost = NSHostingView(rootView: TerminalStageView(
            session: remote, hostState: HostState(server: server, defaults: .init()), connect: {}
        ))
        remoteHost.frame = narrowRect
        remoteWin.contentView = remoteHost
        remoteHost.layoutSubtreeIfNeeded()
        let matchedCapacity = remote.localViewportCapacity

        pty.emitEvent(.outputSize(cols: matchedCapacity.cols, rows: matchedCapacity.rows, atOffset: 0))
        try await waitForAirTTYTerminalState("remote observer matched") { remote.viewportFit == .matched }
        remoteHost.layoutSubtreeIfNeeded()
        let remoteFrameMatched = remote.terminal.frame

        pty.emitEvent(.outputSize(cols: 200, rows: 60, atOffset: 0))
        try await waitForAirTTYTerminalState("remote observer mismatched") {
            remote.viewportFit == .constrained(remote: TerminalSize(cols: 200, rows: 60), reason: .notResizable)
        }
        remoteHost.layoutSubtreeIfNeeded()
        XCTAssertEqual(
            remote.terminal.frame,
            remoteFrameMatched,
            "Narrow remote observer banner must NEVER wrap or change terminal frame between matched and mismatched"
        )

        // Same narrow-pane invariance for local observer pane (`WorkbenchLocalTerminalPane`).
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-narrow-obs-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            if FileManager.default.fileExists(atPath: tempDir.path) {
                try FileManager.default.removeItem(at: tempDir)
            }
        }
        let local = LocalPTYSession(
            request: WorkbenchLaunchRequest(nodeID: WorkbenchNodeItem.localMacNodeID, directory: "~", preset: .loginShell, customCommand: ""),
            isDemo: false, isDark: true, defaults: .init(), appearanceStore: makeTestAppearanceStore(),
            connectionService: nil, localPTYLauncher: nil, checkpoints: TerminalCheckpointStore(directory: tempDir)
        )
        let fakeLocal = FakeTerminalPTYTransport(script: [
            .attached(AirTTYTerminalAttachedInfo(
                sessionID: "local-narrow", ptySessionID: "pty-local-narrow", route: route,
                resumed: false, replayFrom: 0, replayUntil: 0, shellGeneration: 1, replacedSession: false, accessScope: .owner
            )),
            .controlChanged(AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: longDeviceName)),
            .replayEnded(at: 0)
        ])
        local.controller.startCustomTransport(fakeLocal)
        try await waitForAirTTYTerminalState("local observer attached") { local.isObserverReadOnly }

        let localWin = NSWindow(contentRect: narrowRect, styleMask: [.titled], backing: .buffered, defer: false)
        localWin.isReleasedWhenClosed = false
        defer { localWin.close() }
        let localHost = NSHostingView(rootView: WorkbenchLocalTerminalPane(activeSession: local, onRestartSession: {}))
        localHost.frame = narrowRect
        localWin.contentView = localHost
        localHost.layoutSubtreeIfNeeded()
        let localMatched = local.currentTerminalSize

        await fakeLocal.inject(.outputSize(cols: localMatched.cols, rows: localMatched.rows, atOffset: 0))
        try await waitForAirTTYTerminalState("local observer matched") { local.viewportFit == .matched }
        localHost.layoutSubtreeIfNeeded()
        let localFrameMatched = local.terminal.frame
        if case .observer = WorkbenchLocalTerminalPane.resolvePrimaryBanner(for: local) {
            // Expected floating observer capsule is active.
        } else {
            XCTFail("Expected floating observer banner to remain active")
        }
        XCTAssertEqual(
            localFrameMatched.height,
            narrowRect.height - 8,
            accuracy: 0.5,
            "Floating observer capsule must never shrink terminal canvas height"
        )

        await fakeLocal.inject(.outputSize(cols: 200, rows: 60, atOffset: 0))
        try await waitForAirTTYTerminalState("local observer mismatched") {
            local.viewportFit == .constrained(remote: TerminalSize(cols: 200, rows: 60), reason: .notResizable)
        }
        localHost.layoutSubtreeIfNeeded()
        XCTAssertEqual(
            local.terminal.frame,
            localFrameMatched,
            "Narrow local observer banner must NEVER wrap or change terminal frame between matched and mismatched"
        )
        await local.detach()
    }

    func findFirst<T: NSView>(_ type: T.Type, in root: NSView) -> T? {
        if let match = root as? T { return match }
        for child in root.subviews {
            if let found = findFirst(type, in: child) { return found }
        }
        return nil
    }

    func findAll<T: NSView>(_ type: T.Type, in root: NSView) -> [T] {
        var result: [T] = []
        if let match = root as? T { result.append(match) }
        for child in root.subviews {
            result.append(contentsOf: findAll(type, in: child))
        }
        return result
    }
}
