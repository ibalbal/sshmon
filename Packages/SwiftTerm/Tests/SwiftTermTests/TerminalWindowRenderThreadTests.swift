import XCTest
import os
@testable import SwiftTerm

final class TerminalWindowRenderThreadTests: XCTestCase {
    private let dummyTick = TerminalDisplayCadenceTick(
        timestamp: 1.0, targetTimestamp: 1.008333, duration: 1.0 / 120.0, tickIndex: 1
    )

    func testS1PerWindowCadenceClockThreadExclusivityImmediateDiscreteAsyncMoveAndO1FrameRate() throws {
        let clock = TestTerminalRenderClock()
        let backend1 = FakeTerminalGPUBackend(clock: clock)
        let backend2 = FakeTerminalGPUBackend(clock: clock)

        let cadence1Box = OSAllocatedUnfairLock<ThreadCheckedCadenceClock?>(initialState: nil)
        let cadence2Box = OSAllocatedUnfairLock<ThreadCheckedCadenceClock?>(initialState: nil)
        let window1 = TerminalWindowRenderThread(name: "test-window-1", clock: clock, gpuBackend: backend1)
        let window2 = TerminalWindowRenderThread(name: "test-window-2", clock: clock, gpuBackend: backend2)
        defer { window1.invalidate(); window2.invalidate() }

        XCTAssertTrue(window1.isRunning && window2.isRunning && !window1.isOnRenderThread)

        // S1: per-window cadence clock factory MUST execute EXCLUSIVELY on the owning window render thread!
        let createdOnOwner1 = OSAllocatedUnfairLock(initialState: false)
        let createdOnOwner2 = OSAllocatedUnfairLock(initialState: false)
        let install1Exp = expectation(description: "Install cadence clock 1")
        let install2Exp = expectation(description: "Install cadence clock 2")
        window1.installCadenceClock(factory: {
            createdOnOwner1.withLock { $0 = window1.isOnRenderThread }
            let c = ThreadCheckedCadenceClock(expectedOwner: window1)
            cadence1Box.withLock { $0 = c }
            return c
        }, completion: { install1Exp.fulfill() })
        window2.installCadenceClock(factory: {
            createdOnOwner2.withLock { $0 = window2.isOnRenderThread }
            let c = ThreadCheckedCadenceClock(expectedOwner: window2)
            cadence2Box.withLock { $0 = c }
            return c
        }, completion: { install2Exp.fulfill() })
        wait(for: [install1Exp, install2Exp], timeout: 5.0)
        XCTAssertTrue(createdOnOwner1.withLock { $0 } && createdOnOwner2.withLock { $0 })
        let cadence1 = try XCTUnwrap(cadence1Box.withLock { $0 })
        let cadence2 = try XCTUnwrap(cadence2Box.withLock { $0 })
        XCTAssertTrue(cadence1.isPaused && cadence2.isPaused)

        let rowModel = FakeTerminalRowModel()
        let presentation = TerminalRenderFixtureBuilder.makePresentation(cols: 40, rows: 10)
        let drawable1 = FakeTerminalDrawableSource(size: presentation.transform.drawableSize, maximumDrawableCount: 3)
        let drawable2 = FakeTerminalDrawableSource(size: presentation.transform.drawableSize, maximumDrawableCount: 3)
        let surface = TerminalRenderSurface(
            rowModel: rowModel, gpuBackend: backend1,
            scheduler: TerminalFrameScheduler(clock: clock), presentation: presentation
        )
        surface.bind(to: ScriptedFrameProvider(
            sourceID: 77, frame: TerminalRenderFixtureBuilder.makeFrame(lines: ["Window1Content"], cols: 40, rows: 10)
        ))

        // Discrete first frame submits IMMEDIATELY on attach/wakeup via nextDrawable() while cadence clock stays PAUSED!
        let attach1Exp = expectation(description: "Async attachPane on window1 completes")
        window1.attachPane(surface: surface, drawableSource: drawable1, completion: { attach1Exp.fulfill() })
        wait(for: [attach1Exp], timeout: 5.0)
        XCTAssertEqual(window1.attachedPaneCount, 1)
        XCTAssertEqual(backend1.submissions.count, 1, "First discrete frame submits immediately without waiting for CADisplayLink")
        XCTAssertEqual(drawable1.acquireCallCount, 1)
        XCTAssertTrue(cadence1.isPaused, "Cadence clock MUST remain paused when no surface is in continuous mode")
        XCTAssertEqual(cadence1.wrongThreadMutationCount, 0)

        // Enter continuous scroll gesture -> unpauses per-window cadence clock; O1 caches unchanged frameRate writes!
        var scrollPres = presentation
        scrollPres.interaction.isInteractiveGestureActive = true
        scrollPres.transform.transformRevision += 1; scrollPres.transform.subrowOffset = 2.0
        surface.updatePresentation(scrollPres)
        window1.drainWakeupsSync()
        XCTAssertFalse(cadence1.isPaused, "Continuous scroll gesture must unpause per-window cadence clock")
        let writesAfterEnter = cadence1.frameRateWriteCount
        window1.drainWakeupsSync()
        window1.drainWakeupsSync()
        XCTAssertEqual(cadence1.frameRateWriteCount, writesAfterEnter, "Unchanged frame-rate range must be cached (O1)")

        // Cadence tick advances continuous frame, then gesture ends + 500 ms -> cadence clock pauses!
        scrollPres.transform.transformRevision += 1; scrollPres.transform.subrowOffset = 4.0
        surface.updatePresentation(scrollPres)
        _ = window1.deliverCadenceTickSync(dummyTick)
        XCTAssertGreaterThanOrEqual(backend1.submissions.count, 2)
        scrollPres.interaction.isInteractiveGestureActive = false
        surface.updatePresentation(scrollPres)
        clock.advance(by: .milliseconds(501))
        _ = window1.deliverCadenceTickSync(dummyTick)
        XCTAssertTrue(cadence1.isPaused, "Cadence clock must pause once continuous window exits")

        // S1: async movePane atomically detaches from window1, hands off renderer ownership to backend2, attaches on window2!
        let genBeforeMove = surface.activeGenerations.surfaceGeneration
        let submitsOn1BeforeMove = backend1.submissions.count
        let moveExp = expectation(description: "Async movePane completes")
        TerminalWindowRenderThread.movePane(
            surface: surface, from: window1, to: window2, drawableSource: drawable2, completion: { moveExp.fulfill() }
        )
        wait(for: [moveExp], timeout: 5.0)
        XCTAssertEqual(window1.attachedPaneCount, 0)
        XCTAssertEqual(window2.attachedPaneCount, 1)
        XCTAssertGreaterThan(surface.activeGenerations.surfaceGeneration, genBeforeMove)
        XCTAssertEqual(backend1.submissions.count, submitsOn1BeforeMove, "Old window backend must stop receiving submissions (S1)")
        XCTAssertEqual(backend2.submissions.count, 1, "Destination window backend owns immediate submission after movePane (S1)")
        XCTAssertEqual(cadence1.wrongThreadMutationCount, 0)
        XCTAssertEqual(cadence2.wrongThreadMutationCount, 0)

        // S1: public async captureOffscreen executes via render thread without blocking caller!
        let capExp = expectation(description: "Async offscreen capture via window thread completes")
        let capturedBox = OSAllocatedUnfairLock<TerminalOffscreenCaptureResult?>(initialState: nil)
        surface.captureOffscreen(on: window2) { result in
            if case .success(let cap) = result { capturedBox.withLock { $0 = cap } }
            capExp.fulfill()
        }
        wait(for: [capExp], timeout: 5.0)
        XCTAssertNotNil(capturedBox.withLock { $0 })
        XCTAssertEqual(backend2.offscreenCaptureRevisions.count, 1)
    }

    func testS1MultipleConcurrentInvalidateCallersAllCompleteWithoutDeadlock() {
        let clock = TestTerminalRenderClock()
        let window = TerminalWindowRenderThread(name: "test-concurrent-stop", clock: clock)
        let asyncDoneExp = expectation(description: "Async invalidate completion fires")
        let callerGroup = DispatchGroup()
        let completedCallers = OSAllocatedUnfairLock(initialState: 0)

        window.invalidate { asyncDoneExp.fulfill() }
        for _ in 0..<8 {
            callerGroup.enter()
            DispatchQueue.global(qos: .userInteractive).async {
                window.invalidate()
                completedCallers.withLock { $0 += 1 }
                callerGroup.leave()
            }
        }
        XCTAssertEqual(callerGroup.wait(timeout: .now() + 5.0), .success)
        wait(for: [asyncDoneExp], timeout: 5.0)
        XCTAssertEqual(completedCallers.withLock { $0 }, 8)
        XCTAssertFalse(window.isRunning)
    }

    func testThreePaneSameWindowRoundRobinFairnessUnderPaneABackpressure() {
        let clock = TestTerminalRenderClock()
        let cadence = FakeTerminalDisplayCadenceClock()
        let window = TerminalWindowRenderThread(name: "test-fairness-window", clock: clock, cadenceClockFactory: { cadence })
        defer { window.invalidate() }

        let presentation = TerminalRenderFixtureBuilder.makePresentation(cols: 40, rows: 10)
        let backendA = FakeTerminalGPUBackend(clock: clock, maxInFlightFrames: 1); backendA.autoCompleteSubmissions = false
        let surfaceA = TerminalRenderSurface(rowModel: FakeTerminalRowModel(), gpuBackend: backendA, scheduler: TerminalFrameScheduler(clock: clock), presentation: presentation)
        let sourceA = ScriptedFrameProvider(sourceID: 1, frame: TerminalRenderFixtureBuilder.makeFrame(lines: ["PaneA-0"], cols: 40, rows: 10))
        surfaceA.bind(to: sourceA)

        let backendB = FakeTerminalGPUBackend(clock: clock, maxInFlightFrames: 3)
        let rowModelB = FakeTerminalRowModel()
        let surfaceB = TerminalRenderSurface(rowModel: rowModelB, gpuBackend: backendB, scheduler: TerminalFrameScheduler(clock: clock), presentation: presentation)
        surfaceB.bind(to: ScriptedFrameProvider(sourceID: 2, frame: TerminalRenderFixtureBuilder.makeFrame(lines: ["PaneB"], cols: 40, rows: 10)))

        let backendC = FakeTerminalGPUBackend(clock: clock, maxInFlightFrames: 3)
        let surfaceC = TerminalRenderSurface(rowModel: FakeTerminalRowModel(), gpuBackend: backendC, scheduler: TerminalFrameScheduler(clock: clock), presentation: presentation)
        let sourceC = ScriptedFrameProvider(sourceID: 3, frame: TerminalRenderFixtureBuilder.makeFrame(lines: ["PaneC"], cols: 40, rows: 10))
        surfaceC.bind(to: sourceC)

        window.attachPane(surface: surfaceA, drawableSource: FakeTerminalDrawableSource(size: presentation.transform.drawableSize))
        window.attachPane(surface: surfaceB, drawableSource: FakeTerminalDrawableSource(size: presentation.transform.drawableSize))
        window.attachPane(surface: surfaceC, drawableSource: FakeTerminalDrawableSource(size: presentation.transform.drawableSize))
        window.drainWakeupsSync()
        XCTAssertEqual(backendA.inFlightCount, 1)
        XCTAssertEqual(backendB.submissions.count, 1)
        XCTAssertEqual(backendC.submissions.count, 1)

        var presB = presentation; presB.interaction.isInteractiveGestureActive = true
        var firstServiceOrders: [UInt64] = []
        for cycle in 1...12 {
            clock.advance(by: .milliseconds(9))
            sourceA.setNextFrame(TerminalRenderFixtureBuilder.makeFrame(lines: ["A-\(cycle)"], cols: 40, rows: 10, updateHint: TerminalFrameUpdateHint(contentRevision: UInt64(cycle + 1))))
            surfaceA.invalidation.invalidate(.content)
            presB.transform.transformRevision = UInt64(cycle + 1); presB.transform.subrowOffset = Double(cycle % 8)
            surfaceB.updatePresentation(presB)
            if cycle % 3 == 0 {
                sourceC.setNextFrame(TerminalRenderFixtureBuilder.makeFrame(lines: ["C-\(cycle)"], cols: 40, rows: 10, updateHint: TerminalFrameUpdateHint(contentRevision: UInt64(cycle + 1))))
                surfaceC.invalidation.invalidate(.content)
            }
            window.drainWakeupsSync()
            if let first = window.lastRoundRobinServiceOrder.first { firstServiceOrders.append(first) }
            let outcomes = window.deliverCadenceTickSync(
                TerminalDisplayCadenceTick(timestamp: clock.mediaTime, targetTimestamp: clock.mediaTime + 0.008333, duration: 1.0 / 120.0, tickIndex: UInt64(cycle))
            )
            XCTAssertNil(outcomes[surfaceA.surfaceID]?.submissionOutcome, "Pane A is saturated at 1 in-flight")
        }
        XCTAssertTrue(firstServiceOrders.contains(surfaceA.surfaceID) && firstServiceOrders.contains(surfaceB.surfaceID) && firstServiceOrders.contains(surfaceC.surfaceID))
        XCTAssertEqual(backendB.submissions.count, 13, "Pane B must never be starved by Pane A backpressure")
        XCTAssertEqual(rowModelB.updateTransformCallCount, 12)
        XCTAssertEqual(backendC.submissions.count, 5, "Pane C must never be starved by Pane A backpressure")

        // #39: Once Pane C exits its 500 ms continuousOutput window while Pane B stays in active scroll,
        // subsequent cadence ticks service Pane B ONLY and never pollute idle/discrete sibling Pane C!
        clock.advance(by: .milliseconds(501))
        _ = window.deliverCadenceTickSync(
            TerminalDisplayCadenceTick(timestamp: clock.mediaTime, targetTimestamp: clock.mediaTime + 0.008333, duration: 1.0 / 120.0, tickIndex: 98)
        )
        let discreteTickOutcomes = window.deliverCadenceTickSync(
            TerminalDisplayCadenceTick(timestamp: clock.mediaTime + 0.008333, targetTimestamp: clock.mediaTime + 0.016666, duration: 1.0 / 120.0, tickIndex: 99)
        )
        XCTAssertNotNil(discreteTickOutcomes[surfaceB.surfaceID], "Active scrolling Pane B still receives cadence ticks")
        XCTAssertNil(discreteTickOutcomes[surfaceC.surfaceID], "Idle/discrete sibling pane must not receive cadence ticks from scrolling siblings (#39)")
    }

    func testC2SharedBackendMultiPaneBackpressureIsolationAndRealPresentedLatency() {
        let clock = TestTerminalRenderClock()
        let window = TerminalWindowRenderThread(name: "test-shared-backend", clock: clock)
        defer { window.invalidate() }

        let sharedBackend = SharedSurfaceScopedFakeBackend(clock: clock, maxInFlightFrames: 1)
        let presentation = TerminalRenderFixtureBuilder.makePresentation(cols: 40, rows: 10)
        let surfaceA = TerminalRenderSurface(rowModel: FakeTerminalRowModel(), gpuBackend: sharedBackend, scheduler: TerminalFrameScheduler(clock: clock), presentation: presentation)
        let surfaceB = TerminalRenderSurface(rowModel: FakeTerminalRowModel(), gpuBackend: sharedBackend, scheduler: TerminalFrameScheduler(clock: clock), presentation: presentation)
        let surfaceC = TerminalRenderSurface(rowModel: FakeTerminalRowModel(), gpuBackend: sharedBackend, scheduler: TerminalFrameScheduler(clock: clock), presentation: presentation)
        let sharedFrame = TerminalRenderFixtureBuilder.makeFrame(lines: ["SharedSession"], cols: 40, rows: 10)
        surfaceA.bind(to: ScriptedFrameProvider(sourceID: 42, frame: sharedFrame))
        surfaceB.bind(to: ScriptedFrameProvider(sourceID: 42, frame: sharedFrame))
        surfaceC.bind(to: ScriptedFrameProvider(sourceID: 99, frame: TerminalRenderFixtureBuilder.makeFrame(lines: ["PaneC"], cols: 40, rows: 10)))

        window.attachPane(surface: surfaceA, drawableSource: FakeTerminalDrawableSource(size: presentation.transform.drawableSize))
        window.attachPane(surface: surfaceB, drawableSource: FakeTerminalDrawableSource(size: presentation.transform.drawableSize))
        window.attachPane(surface: surfaceC, drawableSource: FakeTerminalDrawableSource(size: presentation.transform.drawableSize))
        window.drainWakeupsSync()

        // All 3 surfaces submit immediately on attach without Pane A blocking B or C!
        XCTAssertEqual(sharedBackend.inFlightCount(forSurfaceID: surfaceA.surfaceID), 1)
        XCTAssertEqual(sharedBackend.inFlightCount(forSurfaceID: surfaceB.surfaceID), 1)
        XCTAssertEqual(sharedBackend.inFlightCount(forSurfaceID: surfaceC.surfaceID), 1)

        clock.advance(by: .milliseconds(4))
        sharedBackend.finishAll(forSurfaceID: surfaceB.surfaceID, presentedTime: clock.mediaTime)
        sharedBackend.finishAll(forSurfaceID: surfaceC.surfaceID, presentedTime: clock.mediaTime + 0.001)
        XCTAssertEqual(surfaceB.latestPresentedSnapshot?.visibleText(), "SharedSession")
        XCTAssertEqual(surfaceC.latestPresentedSnapshot?.visibleText(), "PaneC")
        let statsB = surfaceB.diagnostics.snapshot().presentLatencyStats
        XCTAssertGreaterThanOrEqual(statsB.sampleCount, 1)
        XCTAssertGreaterThanOrEqual(statsB.maxNanoseconds, 4_000_000)
    }

    func testC6ConcurrentBindVersusDrainControlNeverFalselyUnbindsSurface() {
        let clock = TestTerminalRenderClock()
        let backend = FakeTerminalGPUBackend(clock: clock)
        let presentation = TerminalRenderFixtureBuilder.makePresentation(cols: 40, rows: 10)
        let target = TerminalGPURenderTarget.headless(drawableID: 1, size: presentation.transform.drawableSize)
        let surface = TerminalRenderSurface(rowModel: FakeTerminalRowModel(), gpuBackend: backend, scheduler: TerminalFrameScheduler(clock: clock), presentation: presentation)
        let provider = MidBindInterleavingProvider(
            sourceID: 321, frame: TerminalRenderFixtureBuilder.makeFrame(lines: ["BoundAfterInterleave"], cols: 40, rows: 10),
            onMidBind: { _ = surface.prepareWakeup() }
        )
        surface.bind(to: provider)
        XCTAssertTrue(provider.lastBinding?.isBound == true)
        let tick = surface.renderTick(tick: dummyTick, target: target)
        XCTAssertTrue(tick.didCopyFrame)
        XCTAssertEqual(surface.latestPresentedSnapshot?.visibleText(), "BoundAfterInterleave")
    }
}

private final class SharedSurfaceScopedFakeBackend: TerminalSurfaceScopedGPUBackend, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock()
    private let clock: any TerminalRenderClock
    let maxInFlightFrames: Int
    private var inFlightBySurface: [UInt64: Int] = [:]
    private var totalInFlight = 0
    private var pending: [UInt64: (surfaceID: UInt64, token: TerminalSubmissionToken, corr: TerminalPresentationCorrelation, onComplete: @Sendable (TerminalGPUCompletionEvent) -> Void, onPresented: @Sendable (TerminalGPUPresentedEvent) -> Void)] = [:]

    init(clock: any TerminalRenderClock, maxInFlightFrames: Int) { self.clock = clock; self.maxInFlightFrames = maxInFlightFrames }
    var deviceGeneration: UInt64 { 1 }
    var inFlightCount: Int { lock.withLockUnchecked { totalInFlight } }
    var glyphAtlasBytes: Int { 0 }; var imageTextureBytes: Int { 0 }
    func inFlightCount(forSurfaceID surfaceID: UInt64) -> Int { lock.withLockUnchecked { inFlightBySurface[surfaceID] ?? 0 } }
    func prepareResources(for scene: TerminalRenderScene) -> TerminalResourcePrepareResult { .ready(atlasGeneration: 1, glyphAtlasBytes: 0, imageTextureBytes: 0) }
    func submit(scene: TerminalRenderScene, cursorBlinkOn: Bool, token: TerminalSubmissionToken, correlation: TerminalPresentationCorrelation, target: TerminalGPURenderTarget, onComplete: @escaping @Sendable (TerminalGPUCompletionEvent) -> Void, onPresented: @escaping @Sendable (TerminalGPUPresentedEvent) -> Void) -> TerminalGPUSubmissionOutcome {
        submit(surfaceID: token.sessionID, scene: scene, cursorBlinkOn: cursorBlinkOn, token: token, correlation: correlation, target: target, onComplete: onComplete, onPresented: onPresented)
    }
    func submit(surfaceID: UInt64, scene: TerminalRenderScene, cursorBlinkOn: Bool, token: TerminalSubmissionToken, correlation: TerminalPresentationCorrelation, target: TerminalGPURenderTarget, onComplete: @escaping @Sendable (TerminalGPUCompletionEvent) -> Void, onPresented: @escaping @Sendable (TerminalGPUPresentedEvent) -> Void) -> TerminalGPUSubmissionOutcome {
        let accepted = lock.withLockUnchecked { () -> Bool in
            let current = inFlightBySurface[surfaceID] ?? 0
            guard current < maxInFlightFrames else { return false }
            inFlightBySurface[surfaceID] = current + 1; totalInFlight += 1
            pending[token.submissionID] = (surfaceID, token, correlation, onComplete, onPresented)
            return true
        }
        return accepted ? .submitted(token: token) : .skipped(reason: .inFlightLimitReached)
    }
    func finishAll(forSurfaceID surfaceID: UInt64, presentedTime: CFTimeInterval) {
        let items = lock.withLockUnchecked { () -> [(token: TerminalSubmissionToken, corr: TerminalPresentationCorrelation, onComplete: @Sendable (TerminalGPUCompletionEvent) -> Void, onPresented: @Sendable (TerminalGPUPresentedEvent) -> Void)] in
            let matching = pending.filter { $0.value.surfaceID == surfaceID }
            for (k, _) in matching { pending.removeValue(forKey: k) }
            inFlightBySurface[surfaceID] = 0
            totalInFlight = max(0, totalInFlight - matching.count)
            return matching.values.map { ($0.token, $0.corr, $0.onComplete, $0.onPresented) }
        }
        for item in items {
            item.onComplete(TerminalGPUCompletionEvent(token: item.token, succeeded: true, submittedTime: item.corr.submittedTime, completedTime: clock.now))
            var corr = item.corr; corr.presentedTime = presentedTime
            item.onPresented(TerminalGPUPresentedEvent(token: item.token, presentedTime: presentedTime, correlation: corr))
        }
    }
    func registerSurfaceWakeHandler(surfaceID: UInt64, activeSessionID: @escaping @Sendable () -> UInt64, onAsyncImageReady: @escaping @Sendable () -> Void) {}
    func unregisterSurfaceWakeHandler(surfaceID: UInt64) {}
    func invalidateDeviceResources() -> UInt64 { 2 }
    func invalidateSessionResources(sessionID: UInt64) {}
    func captureOffscreen(scene: TerminalRenderScene, cursorBlinkOn: Bool) throws -> TerminalOffscreenCaptureResult {
        TerminalOffscreenCaptureResult(width: 1, height: 1, bytesPerRow: 4, bgraPixels: Data(count: 4), sceneRevision: scene.revision)
    }
}

private final class MidBindInterleavingProvider: TerminalFrameProviding, @unchecked Sendable {
    let sourceID: UInt64
    private let frame: TerminalRenderFrame
    private let onMidBind: () -> Void
    private(set) var lastBinding: TerminalRenderBinding?
    init(sourceID: UInt64, frame: TerminalRenderFrame, onMidBind: @escaping () -> Void) { self.sourceID = sourceID; self.frame = frame; self.onMidBind = onMidBind }
    func bind(to invalidation: TerminalRenderInvalidation) -> TerminalRenderBinding {
        onMidBind()
        let binding = TerminalRenderBinding(sourceID: sourceID, generation: 1) {}
        lastBinding = binding; invalidation.invalidate(.content); return binding
    }
    func copyFrame(into frame: inout TerminalRenderFrame, onLock: () -> Void, onUnlock: () -> Void) -> Bool {
        onLock(); defer { onUnlock() }; frame = self.frame; return true
    }
}

private final class ThreadCheckedCadenceClock: TerminalDisplayCadenceClocking, @unchecked Sendable {
    private weak var expectedOwner: TerminalWindowRenderThread?
    private let lock = OSAllocatedUnfairLock(initialState: (paused: true, range: TerminalFrameRateTarget.paused, wrongThread: 0, invalidates: 0, rangeWrites: 0))
    var onTick: ((TerminalDisplayCadenceTick) -> Void)?
    init(expectedOwner: TerminalWindowRenderThread) { self.expectedOwner = expectedOwner }
    var wrongThreadMutationCount: Int { lock.withLock { $0.wrongThread } }
    var invalidateCount: Int { lock.withLock { $0.invalidates } }
    var frameRateWriteCount: Int { lock.withLock { $0.rangeWrites } }
    var isPaused: Bool {
        get { lock.withLock { $0.paused } }
        set {
            let onOwner = expectedOwner?.isOnRenderThread ?? false
            lock.withLock { if !onOwner { $0.wrongThread += 1 }; $0.paused = newValue }
        }
    }
    var preferredFrameRateRange: TerminalFrameRateTarget {
        get { lock.withLock { $0.range } }
        set {
            let onOwner = expectedOwner?.isOnRenderThread ?? false
            lock.withLock { if !onOwner { $0.wrongThread += 1 }; $0.range = newValue; $0.rangeWrites += 1 }
        }
    }
    func attach(to runLoop: RunLoop) { _ = runLoop; if !(expectedOwner?.isOnRenderThread ?? false) { lock.withLock { $0.wrongThread += 1 } } }
    func detach(from runLoop: RunLoop) { _ = runLoop; isPaused = true }
    func invalidate() { lock.withLock { $0.invalidates += 1; $0.paused = true }; onTick = nil }
}
