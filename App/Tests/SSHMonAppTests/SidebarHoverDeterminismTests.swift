import AppKit
import SSHMonTestSupport
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore

final class SidebarHoverDeterminismTests: XCTestCase {
    @MainActor
    func testExternalAppActivationDismissesPreviewAndRetractsDrawerAndCancelsPendingHover() throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let outside = CGPoint(x: -9_000, y: -9_000)
        let environment = ControlledMonitorDockEnvironment(pointer: outside, reduceMotion: false)
        let strip = MultiHostStripController(model: model, environment: environment)
        defer { strip.shutdown() }

        strip.show()
        environment.pointer = CGPoint(x: strip.edge.handleFrame.midX, y: strip.edge.handleFrame.midY)
        strip.edge.pointerChanged()
        environment.advance(by: 0.25)
        XCTAssertTrue(strip.edge.drawerOpen)
        XCTAssertFalse(strip.edge.isAnimating)

        // 1. External app activation during the 120ms hover dwell cancels pending hover cleanly.
        let host = try XCTUnwrap(model.servers.first?.id)
        environment.pointer = CGPoint(x: strip.edge.drawerFrame.midX, y: strip.edge.drawerFrame.midY)
        strip.syncPointerFromCurrentMouseLocation()
        strip.session.hoverServer(host, entered: true)
        environment.advance(by: 0.05)
        environment.emit(.otherApplicationActivated(ProcessInfo.processInfo.processIdentifier + 999))
        environment.advance(by: 0.25)
        XCTAssertNil(strip.session.previewID)
        XCTAssertFalse(strip.preview.isVisible)

        // 2. External app activation while pointer is over hover preview dismisses preview and retracts drawer after 380ms.
        strip.session.hoverServer(host, entered: true)
        environment.advance(by: 0.125)
        XCTAssertEqual(strip.session.previewID, host)
        XCTAssertTrue(strip.preview.isVisible)
        environment.pointer = CGPoint(x: strip.preview.frame.midX, y: strip.preview.frame.midY)
        strip.syncPointerFromCurrentMouseLocation()
        XCTAssertTrue(strip.session.interaction.overPreview)

        environment.emit(.otherApplicationActivated(ProcessInfo.processInfo.processIdentifier + 999))
        XCTAssertNil(strip.session.previewID)
        XCTAssertFalse(strip.preview.isVisible)
        environment.advance(by: 0.37)
        XCTAssertTrue(strip.edge.drawerOpen)
        environment.advance(by: 0.20)
        XCTAssertFalse(strip.edge.drawerOpen)
        XCTAssertFalse(strip.edge.presentation.mountsDrawer)
    }

    @MainActor
    func testFastHoverSwitchReschedulesExactDeadlineToSecondHost() throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        XCTAssertGreaterThanOrEqual(model.servers.count, 2)
        let firstHost = model.servers[0].id
        let secondHost = model.servers[1].id
        let outside = CGPoint(x: -9_000, y: -9_000)
        let environment = ControlledMonitorDockEnvironment(pointer: outside, reduceMotion: true)
        let strip = MultiHostStripController(model: model, environment: environment)
        defer { strip.shutdown() }

        strip.show()
        environment.pointer = CGPoint(x: strip.edge.handleFrame.midX, y: strip.edge.handleFrame.midY)
        strip.edge.pointerChanged()
        environment.advance(by: 0.065)
        XCTAssertTrue(strip.edge.drawerOpen)

        environment.pointer = CGPoint(x: strip.edge.drawerFrame.midX, y: strip.edge.drawerFrame.midY)
        strip.syncPointerFromCurrentMouseLocation()
        strip.session.hoverServer(firstHost, entered: true)
        environment.advance(by: 0.06)
        strip.session.hoverServer(firstHost, entered: false)
        strip.session.hoverServer(secondHost, entered: true)

        // Past firstHost's original 120ms deadline (60 + 70 = 130ms), secondHost is still only at 70ms.
        environment.advance(by: 0.07)
        XCTAssertNil(strip.session.previewID)

        // At 121ms after entering secondHost, secondHost presents cleanly.
        environment.advance(by: 0.051)
        XCTAssertEqual(strip.session.previewID, secondHost)
        XCTAssertTrue(strip.preview.isVisible)
        XCTAssertFalse(strip.hasActiveTimerForTesting)
    }

    @MainActor
    func testOutsideMouseDownUsesEnvironmentPointerLocation() throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let outside = CGPoint(x: -9_000, y: -9_000)
        let environment = ControlledMonitorDockEnvironment(pointer: outside, reduceMotion: true)
        let strip = MultiHostStripController(model: model, environment: environment)
        defer { strip.shutdown() }

        strip.show()
        environment.pointer = CGPoint(x: strip.edge.handleFrame.midX, y: strip.edge.handleFrame.midY)
        strip.edge.pointerChanged()
        environment.advance(by: 0.07)
        XCTAssertTrue(strip.edge.drawerOpen)

        let host = try XCTUnwrap(model.servers.first?.id)
        environment.pointer = CGPoint(x: strip.edge.drawerFrame.midX, y: strip.edge.drawerFrame.midY)
        strip.syncPointerFromCurrentMouseLocation()
        strip.session.hoverServer(host, entered: true)
        environment.advance(by: 0.125)
        XCTAssertTrue(strip.preview.isVisible)

        // Mouse down reported with pointer inside preview must not dismiss regardless of physical cursor location.
        environment.pointer = CGPoint(x: strip.preview.frame.midX, y: strip.preview.frame.midY)
        strip.syncPointerFromCurrentMouseLocation()
        environment.emit(.mouseDown(window: nil))
        XCTAssertTrue(strip.preview.isVisible)
        XCTAssertTrue(strip.edge.drawerOpen)

        // Mouse down with pointer outside immediately dismisses preview and retracts drawer.
        environment.pointer = outside
        environment.emit(.mouseDown(window: nil))
        XCTAssertNil(strip.session.previewID)
        XCTAssertFalse(strip.preview.isVisible)
        XCTAssertFalse(strip.edge.drawerOpen)
        XCTAssertFalse(strip.edge.presentation.mountsDrawer)
    }

    @MainActor
    func testReduceMotionRevealsAndRetractsDrawerSynchronouslyWithoutAnimationTimer() {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let outside = CGPoint(x: -9_000, y: -9_000)
        let environment = ControlledMonitorDockEnvironment(pointer: outside, reduceMotion: true)
        let strip = MultiHostStripController(model: model, environment: environment)
        defer { strip.shutdown() }

        strip.show()
        environment.pointer = CGPoint(x: strip.edge.handleFrame.midX, y: strip.edge.handleFrame.midY)
        strip.edge.pointerChanged()
        environment.advance(by: 0.065)
        XCTAssertTrue(strip.edge.drawerOpen)
        XCTAssertFalse(strip.edge.isAnimating)
        XCTAssertEqual(strip.panel.frame.width, strip.edge.geometry.expandedFrame.width, accuracy: 0.5)

        environment.pointer = outside
        strip.syncPointerFromCurrentMouseLocation()
        environment.advance(by: 0.38)
        XCTAssertFalse(strip.edge.drawerOpen)
        XCTAssertFalse(strip.edge.isAnimating)
        XCTAssertFalse(strip.edge.presentation.mountsDrawer)
        XCTAssertEqual(strip.panel.frame.width, strip.edge.handleFrame.width, accuracy: 0.5)
    }

    @MainActor
    func testShutdownCancelsPendingTimersAndDetachesSystemObservers() {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let outside = CGPoint(x: -9_000, y: -9_000)
        let environment = ControlledMonitorDockEnvironment(pointer: outside, reduceMotion: false)
        let strip = MultiHostStripController(model: model, environment: environment)

        strip.show()
        XCTAssertEqual(environment.activeEventObserverCount, 1)
        environment.pointer = CGPoint(x: strip.edge.handleFrame.midX, y: strip.edge.handleFrame.midY)
        strip.edge.pointerChanged()
        XCTAssertGreaterThan(environment.pendingScheduledCount, 0)

        strip.shutdown()
        XCTAssertEqual(environment.activeEventObserverCount, 0)
        XCTAssertEqual(environment.pendingScheduledCount, 0)
        XCTAssertFalse(strip.hasActiveTimerForTesting)

        environment.advance(by: 1.0)
        XCTAssertFalse(strip.edge.drawerOpen)
        XCTAssertFalse(strip.panel.isVisible)
    }

    @MainActor
    func testMenuOpenAcrossHoverDeadlinePausesTimerWithoutSpinningAndResumesAfterMenuCloses() throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let outside = CGPoint(x: -9_000, y: -9_000)
        let environment = ControlledMonitorDockEnvironment(pointer: outside, reduceMotion: true)
        let strip = MultiHostStripController(model: model, environment: environment)
        defer { strip.shutdown() }

        strip.show()
        environment.pointer = CGPoint(x: strip.edge.handleFrame.midX, y: strip.edge.handleFrame.midY)
        strip.edge.pointerChanged()
        environment.advance(by: 0.065)
        XCTAssertTrue(strip.edge.drawerOpen)

        let host = try XCTUnwrap(model.servers.first?.id)
        environment.pointer = CGPoint(x: strip.edge.drawerFrame.midX, y: strip.edge.drawerFrame.midY)
        strip.syncPointerFromCurrentMouseLocation()
        strip.session.hoverServer(host, entered: true)
        XCTAssertTrue(strip.hasActiveTimerForTesting)

        // Opening a menu 50ms into the 120ms hover dwell suspends the executable deadline and stops the timer.
        environment.advance(by: 0.05)
        environment.emit(.menuTrackingChanged(true))
        XCTAssertFalse(strip.hasActiveTimerForTesting)
        XCTAssertEqual(environment.pendingScheduledCount, 0)

        // Advancing well past the original 120ms deadline must neither present preview nor spin timers.
        environment.advance(by: 0.50)
        XCTAssertNil(strip.session.previewID)
        XCTAssertFalse(strip.preview.isVisible)
        XCTAssertFalse(strip.hasActiveTimerForTesting)

        // Closing the menu restores scheduling and presents the pending preview cleanly in one step.
        environment.emit(.menuTrackingChanged(false))
        XCTAssertTrue(strip.hasActiveTimerForTesting)
        XCTAssertEqual(environment.pendingScheduledCount, 1)
        environment.advance(by: 0)
        XCTAssertEqual(strip.session.previewID, host)
        XCTAssertTrue(strip.preview.isVisible)
        XCTAssertFalse(strip.hasActiveTimerForTesting)
        XCTAssertEqual(environment.pendingScheduledCount, 0)
    }

    @MainActor
    func testLiveMonitorDockEnvironmentSchedulesTimersAndForwardsSystemEvents() async throws {
        @MainActor final class StateBox {
            var createdTimers: [Timer] = []
            var cancelledOneShotFired = false
            var repeatingTicks: [Int] = []
            var repeatingHandle: MonitorDockCancellationHandle?
            var cancelledObserverDelivered = false
            var queuedScreenDeliveredAfterCancel = false
            var receivedSystemEvents: [String] = []
        }

        _ = NSApplication.shared
        let state = StateBox()
        let isolatedCenter = NotificationCenter()
        let isolatedWorkspaceCenter = NotificationCenter()
        let environment = LiveMonitorDockEnvironment(
            notificationCenter: isolatedCenter,
            workspaceNotificationCenter: isolatedWorkspaceCenter,
            makeTimer: { interval, repeats, block in
                let timer = Timer(timeInterval: interval, repeats: repeats, block: block)
                state.createdTimers.append(timer)
                return timer
            }
        )
        let t0 = environment.currentTime
        XCTAssertGreaterThan(t0, 0)

        // Cancelled one-shot invalidates its RunLoop timer immediately and never fires; active one-shot fires.
        let cancelled = environment.schedule(after: 0) { state.cancelledOneShotFired = true }
        let cancelledOneShotTimer = try XCTUnwrap(state.createdTimers.last)
        XCTAssertTrue(cancelledOneShotTimer.isValid)
        cancelled.cancel()
        XCTAssertFalse(cancelledOneShotTimer.isValid)

        let (oneShotEvents, oneShotContinuation) = AsyncStream<Void>.makeStream()
        let activeOneShot = environment.schedule(after: 0) { oneShotContinuation.yield(()) }
        let activeOneShotTimer = try XCTUnwrap(state.createdTimers.last)
        defer { activeOneShot.cancel(); oneShotContinuation.finish() }
        try await nextAirTTYTestEvent(oneShotEvents, "live one-shot timer")
        XCTAssertFalse(state.cancelledOneShotFired)
        XCTAssertFalse(activeOneShotTimer.isValid)
        XCTAssertGreaterThanOrEqual(environment.currentTime, t0)

        // Repeating timer genuinely fires 3 consecutive times and invalidates its underlying Timer on in-callback cancel.
        let (tickEvents, tickContinuation) = AsyncStream<Int>.makeStream()
        let repeating = environment.scheduleRepeating(interval: 0.002, tolerance: 0) {
            let next = state.repeatingTicks.count + 1
            state.repeatingTicks.append(next)
            if next == 3 {
                state.repeatingHandle?.cancel()
            }
            tickContinuation.yield(next)
        }
        let repeatingTimer = try XCTUnwrap(state.createdTimers.last)
        XCTAssertTrue(repeatingTimer.isValid)
        state.repeatingHandle = repeating
        defer {
            repeating.cancel()
            state.repeatingHandle = nil
            tickContinuation.finish()
        }
        let finalTick = try await nextAirTTYTestEvent(tickEvents, "three repeating timer ticks") { $0 == 3 }
        XCTAssertEqual(finalTick, 3)
        XCTAssertEqual(state.repeatingTicks, [1, 2, 3])
        XCTAssertFalse(repeatingTimer.isValid, "In-callback cancellation must deterministically invalidate the repeating RunLoop timer")

        // Cancelled observer receives nothing; queued async screen-change task is suppressed on cancel.
        let cancelledObserver = environment.observeSystemEvents { _ in state.cancelledObserverDelivered = true }
        cancelledObserver.cancel()

        let queuedCancelObserver = environment.observeSystemEvents { event in
            if case .screenParametersChanged = event {
                state.queuedScreenDeliveredAfterCancel = true
            }
        }
        isolatedCenter.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
        queuedCancelObserver.cancel()

        let (systemEvents, systemContinuation) = AsyncStream<Int>.makeStream()
        let observerToken = environment.observeSystemEvents { event in
            switch event {
            case .menuTrackingChanged(let open):
                state.receivedSystemEvents.append("menu:\(open)")
                systemContinuation.yield(state.receivedSystemEvents.count)
            case .screenParametersChanged:
                state.receivedSystemEvents.append("screen")
                systemContinuation.yield(state.receivedSystemEvents.count)
            case .otherApplicationActivated, .mouseDown:
                break
            }
        }
        defer { observerToken.cancel(); systemContinuation.finish() }

        let dummyMenu = NSMenu(title: "LiveEnvironmentTest")
        isolatedCenter.post(name: NSMenu.didBeginTrackingNotification, object: dummyMenu)
        isolatedCenter.post(name: NSMenu.didEndTrackingNotification, object: dummyMenu)
        isolatedCenter.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
        let deliveredCount = try await nextAirTTYTestEvent(systemEvents, "isolated menu and screen events") { $0 >= 3 }
        XCTAssertEqual(deliveredCount, 3)
        XCTAssertEqual(state.receivedSystemEvents, ["menu:true", "menu:false", "screen"])
        XCTAssertFalse(state.cancelledObserverDelivered)
        XCTAssertFalse(state.queuedScreenDeliveredAfterCancel)
        XCTAssertEqual(state.repeatingTicks, [1, 2, 3])

        observerToken.cancel()
    }
}
