import XCTest
@testable import SwiftTerm

final class TerminalFrameSchedulerTests: XCTestCase {
    // MARK: - Surface Policy Table & On-Demand vs Cadence Pacing (§5.2.1「取缓冲方式改定」)

    func testSurfacePolicyActiveGestureRespectsDisplayRefreshCapAndLowPower() {
        let clock = TestTerminalRenderClock()
        let scheduler = TerminalFrameScheduler(clock: clock)
        let gesture = TerminalInteractionPresentation(interactionRevision: 1, isFocused: true, isInteractiveGestureActive: true)

        // 1. 120 Hz ProMotion active scroll -> requests 120 Hz + cadence clock.
        let proMotion = TerminalSurfacePolicyState(displayMaxRefreshRateHz: 120)
        scheduler.noteInteraction(gesture, policy: proMotion)
        let d120 = scheduler.evaluate(policy: proMotion, interaction: gesture, cursorPresent: true, cursorModeBlinks: false, hasPendingWork: true)
        XCTAssertEqual(d120.activity, .interactive)
        XCTAssertTrue(d120.requiresCadenceClock)
        XCTAssertTrue(d120.canSubmitImmediately, "First frame exiting idle into continuous mode submits immediately")
        XCTAssertFalse(d120.frameRateTarget.shouldPauseDisplayLink)
        XCTAssertEqual(d120.frameRateTarget.maximumHz, 120)
        XCTAssertEqual(d120.frameRateTarget.preferredHz, 120)

        // Once cadence clock is actively ticking in continuous mode, subsequent frames pace strictly by cadence tick.
        scheduler.noteCadenceTick(periodDuration: .microseconds(8_333), at: clock.now)
        let paced = scheduler.evaluate(policy: proMotion, interaction: gesture, cursorPresent: true, cursorModeBlinks: false, hasPendingWork: true)
        XCTAssertFalse(paced.canSubmitImmediately)
        XCTAssertTrue(paced.requiresCadenceClock)

        // 2. External 60 Hz display -> NEVER requests 120 Hz.
        let d60 = scheduler.evaluate(policy: TerminalSurfacePolicyState(displayMaxRefreshRateHz: 60), interaction: gesture, cursorPresent: true, cursorModeBlinks: false, hasPendingWork: true)
        XCTAssertEqual(d60.frameRateTarget.maximumHz, 60)
        XCTAssertEqual(d60.frameRateTarget.preferredHz, 60)

        // 3. Low Power Mode on 120 Hz display -> capped at 60 Hz.
        let dLow = scheduler.evaluate(policy: TerminalSurfacePolicyState(isLowPowerModeEnabled: true, displayMaxRefreshRateHz: 120), interaction: gesture, cursorPresent: true, cursorModeBlinks: false, hasPendingWork: true)
        XCTAssertEqual(dLow.frameRateTarget.maximumHz, 60)
        XCTAssertEqual(dLow.frameRateTarget.preferredHz, 60)
    }

    func testVisibleUnfocusedCapsPureOutputAt60HzAndDisablesBlink() {
        let clock = TestTerminalRenderClock()
        let scheduler = TerminalFrameScheduler(clock: clock)
        let unfocusedPolicy = TerminalSurfacePolicyState(isFocused: false, displayMaxRefreshRateHz: 120)
        let unfocusedInteraction = TerminalInteractionPresentation(isFocused: false)

        scheduler.noteContentUpdate(hint: TerminalFrameUpdateHint(contentRevision: 1, changedRowCount: 10), hasPreviousCompleteScene: true, isInteractiveGestureActive: false)
        clock.advance(by: .milliseconds(10))
        scheduler.noteContentUpdate(hint: TerminalFrameUpdateHint(contentRevision: 2, changedRowCount: 10), hasPreviousCompleteScene: true, isInteractiveGestureActive: false)

        let decision = scheduler.evaluate(policy: unfocusedPolicy, interaction: unfocusedInteraction, cursorPresent: true, cursorModeBlinks: true, hasPendingWork: true)
        XCTAssertEqual(decision.activity, .continuousOutput)
        XCTAssertTrue(decision.requiresCadenceClock)
        XCTAssertFalse(decision.frameRateTarget.shouldPauseDisplayLink)
        XCTAssertEqual(decision.frameRateTarget.maximumHz, 60)
        XCTAssertEqual(decision.frameRateTarget.preferredHz, 60)
        XCTAssertNil(decision.nextWakeDeadline, "Unfocused pane must not schedule blink timers")
        XCTAssertTrue(decision.cursorBlinkOn)
    }

    func testHiddenMinimizedZeroSizeBackgroundStopsDisplayLinkAndAllTimers() {
        let clock = TestTerminalRenderClock()
        let scheduler = TerminalFrameScheduler(clock: clock)
        let interaction = TerminalInteractionPresentation(isFocused: true, isInteractiveGestureActive: true)
        let nonRenderable: [TerminalSurfacePolicyState] = [
            TerminalSurfacePolicyState(isVisible: false),
            TerminalSurfacePolicyState(isWindowMinimized: true),
            TerminalSurfacePolicyState(isAppActive: false),
            TerminalSurfacePolicyState(drawableSize: .zero)
        ]
        for policy in nonRenderable {
            let decision = scheduler.evaluate(policy: policy, interaction: interaction, cursorPresent: true, cursorModeBlinks: true, hasPendingWork: true)
            XCTAssertFalse(decision.requiresCadenceClock)
            XCTAssertFalse(decision.canSubmitImmediately)
            XCTAssertTrue(decision.frameRateTarget.shouldPauseDisplayLink)
            XCTAssertEqual(decision.frameRateTarget, .paused)
            XCTAssertNil(decision.nextWakeDeadline, "Non-renderable surface must arm zero timers")
        }
    }

    func testDiscreteUpdateSubmitsImmediatelyWithoutCadenceClockAndCoalescesWithinSamePeriod() {
        let clock = TestTerminalRenderClock()
        let scheduler = TerminalFrameScheduler(clock: clock)
        let policy = TerminalSurfacePolicyState(displayMaxRefreshRateHz: 120)
        let interaction = TerminalInteractionPresentation(isFocused: true)

        // 1. Single sporadic 1-line update from idle -> submits IMMEDIATELY, cadence clock stays PAUSED!
        scheduler.noteContentUpdate(hint: TerminalFrameUpdateHint(contentRevision: 1, changedRowCount: 1), hasPreviousCompleteScene: true, isInteractiveGestureActive: false)
        let first = scheduler.evaluate(policy: policy, interaction: interaction, cursorPresent: true, cursorModeBlinks: false, hasPendingWork: true)
        XCTAssertEqual(first.activity, .discreteUpdate)
        XCTAssertTrue(first.canSubmitImmediately)
        XCTAssertFalse(first.requiresCadenceClock)
        XCTAssertTrue(first.frameRateTarget.shouldPauseDisplayLink)

        scheduler.markFrameSubmitted()

        // 2. Second discrete update 2 ms later (same 8.33 ms refresh period) -> coalesces to next cadence tick!
        clock.advance(by: .milliseconds(2))
        scheduler.noteDiscreteWake()
        let coalesced = scheduler.evaluate(policy: policy, interaction: interaction, cursorPresent: true, cursorModeBlinks: false, hasPendingWork: true)
        XCTAssertFalse(coalesced.canSubmitImmediately)
        XCTAssertTrue(coalesced.requiresCadenceClock)
        XCTAssertFalse(coalesced.frameRateTarget.shouldPauseDisplayLink)

        // 3. Cadence tick opens new refresh period; once submitted with no more work, pauses immediately!
        clock.advance(by: .milliseconds(7))
        scheduler.noteCadenceTick(periodDuration: .microseconds(8_333))
        scheduler.markFrameSubmitted()
        let afterSubmit = scheduler.evaluate(policy: policy, interaction: interaction, cursorPresent: true, cursorModeBlinks: false, hasPendingWork: false)
        XCTAssertEqual(afterSubmit.activity, .idle)
        XCTAssertFalse(afterSubmit.requiresCadenceClock)
        XCTAssertTrue(afterSubmit.frameRateTarget.shouldPauseDisplayLink)

        // 4. Rapid interactive typing echoes (including bottom-row Enter scrolling all 24 rows) stay discrete
        //    on first response per inputEventSequence, while a 2nd multi-row slice for the SAME sequence enters continuousOutput (#35/#39).
        var typing = interaction
        for key in 1...4 {
            clock.advance(by: .milliseconds(40))
            typing.lastInputEventSequence = UInt64(key); typing.lastInputActivityTime = clock.now
            scheduler.noteInteraction(typing, policy: policy)
            scheduler.noteContentUpdate(hint: TerminalFrameUpdateHint(contentRevision: UInt64(10 + key), changedRowCount: 24), hasPreviousCompleteScene: true, isInteractiveGestureActive: false)
            let d = scheduler.evaluate(policy: policy, interaction: typing, cursorPresent: true, cursorModeBlinks: false, hasPendingWork: true)
            XCTAssertTrue(d.canSubmitImmediately, "First echo response (even full-screen scroll) for key #\(key) must submit immediately")
            XCTAssertFalse(d.requiresCadenceClock)
            scheduler.markFrameSubmitted()
            scheduler.noteLatestSubmissionPresented()
        }
        clock.advance(by: .milliseconds(5))
        scheduler.noteContentUpdate(hint: TerminalFrameUpdateHint(contentRevision: 99, changedRowCount: 24), hasPreviousCompleteScene: true, isInteractiveGestureActive: false)
        let burstAfterEnter = scheduler.evaluate(policy: policy, interaction: typing, cursorPresent: true, cursorModeBlinks: false, hasPendingWork: true)
        XCTAssertEqual(burstAfterEnter.activity, .continuousOutput, "2nd multi-row slice for same inputEventSequence must enter continuousOutput")
        XCTAssertTrue(burstAfterEnter.requiresCadenceClock)

        // 5. inFlightFull during continuous mode keeps cadence clock running (never pauses mid-scroll, #35 UX #4).
        let scroll = TerminalInteractionPresentation(interactionRevision: 99, isFocused: true, isInteractiveGestureActive: true)
        scheduler.noteInteraction(scroll, policy: policy)
        let fullInScroll = scheduler.evaluate(policy: policy, interaction: scroll, cursorPresent: true, cursorModeBlinks: false, hasPendingWork: true, inFlightFull: true)
        XCTAssertTrue(fullInScroll.requiresCadenceClock, "inFlightFull in continuous mode must NOT pause CADisplayLink")
        XCTAssertFalse(fullInScroll.canSubmitImmediately)
        XCTAssertFalse(fullInScroll.frameRateTarget.shouldPauseDisplayLink)
    }

    // MARK: - 499 / 500 / 501 ms Continuous Mode Exit Boundary

    func testExact499_500_501msContinuousModeExitBoundary() {
        let clock = TestTerminalRenderClock()
        let scheduler = TerminalFrameScheduler(clock: clock, activeWindowDuration: .milliseconds(500))
        let policy = TerminalSurfacePolicyState(displayMaxRefreshRateHz: 120)

        // Trigger continuous mode via interactive gesture at t = 0, then gesture ends.
        var interaction = TerminalInteractionPresentation(interactionRevision: 1, isFocused: true, isInteractiveGestureActive: true)
        scheduler.noteInteraction(interaction, policy: policy)
        interaction.isInteractiveGestureActive = false

        // t = 499 ms: still inside continuous active window -> cadence clock unpaused.
        clock.advance(by: .milliseconds(499))
        let at499 = scheduler.evaluate(policy: policy, interaction: interaction, cursorPresent: true, cursorModeBlinks: false, hasPendingWork: false)
        XCTAssertTrue(at499.requiresCadenceClock, "At 499 ms continuous window must still be armed")
        XCTAssertFalse(at499.frameRateTarget.shouldPauseDisplayLink)
        XCTAssertEqual(at499.activity, .interactive)

        // t = 500 ms: exact ceiling reached -> paused.
        clock.advance(by: .milliseconds(1))
        let at500 = scheduler.evaluate(policy: policy, interaction: interaction, cursorPresent: true, cursorModeBlinks: false, hasPendingWork: false)
        XCTAssertFalse(at500.requiresCadenceClock, "At 500 ms continuous window must pause")
        XCTAssertTrue(at500.frameRateTarget.shouldPauseDisplayLink)
        XCTAssertEqual(at500.activity, .idle)

        // t = 501 ms: remains paused.
        clock.advance(by: .milliseconds(1))
        let at501 = scheduler.evaluate(policy: policy, interaction: interaction, cursorPresent: true, cursorModeBlinks: false, hasPendingWork: false)
        XCTAssertFalse(at501.requiresCadenceClock)
        XCTAssertTrue(at501.frameRateTarget.shouldPauseDisplayLink)
    }

    // MARK: - Monotonic Cursor Blink & 60-Second Idle Simulation

    func testCursorBlinkMonotonicClockNoBackfillAndSolidOnKeystrokeOrIME() throws {
        let clock = TestTerminalRenderClock()
        let scheduler = TerminalFrameScheduler(clock: clock, blinkInterval: .milliseconds(500))
        let policy = TerminalSurfacePolicyState(isFocused: true)
        var interaction = TerminalInteractionPresentation(isFocused: true)

        let d0 = scheduler.evaluate(policy: policy, interaction: interaction, cursorPresent: true, cursorModeBlinks: true, hasPendingWork: false)
        XCTAssertTrue(d0.cursorBlinkOn)
        XCTAssertEqual(d0.nextWakeDeadline, clock.now.advanced(by: .milliseconds(500)))

        // 3.7 s stall jumps directly to step 7 (odd -> OFF), next toggle at 4.0 s (NO backfill).
        let start = clock.now
        clock.advance(by: .milliseconds(3_700))
        let afterStall = scheduler.evaluate(policy: policy, interaction: interaction, cursorPresent: true, cursorModeBlinks: true, hasPendingWork: false)
        XCTAssertFalse(afterStall.cursorBlinkOn)
        XCTAssertTrue(afterStall.blinkPhaseChanged)
        XCTAssertEqual(afterStall.nextWakeDeadline, start.advanced(by: .milliseconds(4_000)))

        // Keystroke turns dark cursor solid ON, requests lit-phase redraw even with echo off (S5), holds 500 ms.
        interaction.lastInputEventSequence = 1
        interaction.lastInputActivityTime = clock.now
        XCTAssertTrue(scheduler.noteInteraction(interaction, policy: policy))
        XCTAssertTrue(scheduler.cursorBlinkOn)
        let immediateEval = scheduler.evaluate(policy: policy, interaction: interaction, cursorPresent: true, cursorModeBlinks: true, hasPendingWork: false)
        XCTAssertTrue(immediateEval.blinkPhaseChanged)
        XCTAssertTrue(immediateEval.canSubmitImmediately, "Lit-phase redraw submits immediately without cadence wait")
        XCTAssertTrue(immediateEval.cursorBlinkOn)
        clock.advance(by: .milliseconds(400))
        XCTAssertTrue(scheduler.evaluate(policy: policy, interaction: interaction, cursorPresent: true, cursorModeBlinks: true, hasPendingWork: false).cursorBlinkOn)

        // IME active -> solid ON & zero blink timer.
        interaction.ime = TerminalIMEComposition(text: "nihao")
        scheduler.noteInteraction(interaction, policy: policy)
        let duringIME = scheduler.evaluate(policy: policy, interaction: interaction, cursorPresent: true, cursorModeBlinks: true, hasPendingWork: false)
        XCTAssertTrue(duringIME.cursorBlinkOn)
        XCTAssertNil(duringIME.nextWakeDeadline)

        // System prefersNonBlinkingCursor -> zero blink timer.
        interaction.ime = nil
        var nonBlinkPolicy = policy; nonBlinkPolicy.accessibility.prefersNonBlinkingCursor = true
        let nonBlink = scheduler.evaluate(policy: nonBlinkPolicy, interaction: interaction, cursorPresent: true, cursorModeBlinks: true, hasPendingWork: false)
        XCTAssertTrue(nonBlink.cursorBlinkOn)
        XCTAssertNil(nonBlink.nextWakeDeadline)
    }

    func testIdle60SecondSimulationBlinkOffBlinkOnAndHiddenPane() {
        let clock = TestTerminalRenderClock()
        let presentation = TerminalRenderFixtureBuilder.makePresentation(cols: 40, rows: 10)
        let target = TerminalGPURenderTarget.headless(drawableID: 1, size: presentation.transform.drawableSize)
        let tick = TerminalDisplayCadenceTick(timestamp: 1, targetTimestamp: 1.016, duration: 1.0 / 60.0)

        func run60SecondIdle(cursorBlink: Bool, isVisible: Bool) -> (submits: Int, shapes: UInt64, blinkWakes: UInt64, copies: UInt64) {
            let localClock = TestTerminalRenderClock(initial: clock.now)
            let rowModel = FakeTerminalRowModel()
            let backend = FakeTerminalGPUBackend(clock: localClock)
            let surface = TerminalRenderSurface(
                rowModel: rowModel, gpuBackend: backend, scheduler: TerminalFrameScheduler(clock: localClock),
                presentation: presentation, policy: TerminalSurfacePolicyState(isVisible: true)
            )
            surface.bind(to: ScriptedFrameProvider(
                sourceID: 1,
                frame: TerminalRenderFixtureBuilder.makeFrame(
                    lines: ["Prompt$ "], cols: 40, rows: 10,
                    modes: TerminalFrameModes(altScreen: false, reverseVideo: false, cursorStyle: .blinkBlock, cursorBlink: cursorBlink)
                )
            ))
            _ = surface.renderTick(tick: tick, target: target)
            if !isVisible {
                surface.updatePolicy(TerminalSurfacePolicyState(isVisible: false))
                _ = surface.prepareWakeup()
            }
            let submitsBase = backend.submissions.count; let shapesBase = rowModel.metrics.shapedRows
            let copiesBase = surface.diagnostics.snapshot().copyAttempts; let blinkBase = surface.diagnostics.snapshot().blinkWakeups

            let endInstant = localClock.now.advanced(by: .seconds(60))
            while localClock.now < endInstant {
                let d = surface.prepareWakeup()
                if let deadline = d.nextWakeDeadline, deadline <= endInstant {
                    localClock.set(deadline)
                    let res = surface.renderTick(tick: tick, target: target)
                    XCTAssertNotEqual(res.decision.activity, .interactive)
                    XCTAssertNotEqual(res.decision.activity, .continuousOutput)
                } else {
                    localClock.set(endInstant)
                    _ = surface.prepareWakeup()
                }
            }
            let snap = surface.diagnostics.snapshot()
            return (backend.submissions.count - submitsBase, rowModel.metrics.shapedRows - shapesBase, snap.blinkWakeups - blinkBase, snap.copyAttempts - copiesBase)
        }

        let off = run60SecondIdle(cursorBlink: false, isVisible: true)
        XCTAssertEqual(off.submits, 0); XCTAssertEqual(off.shapes, 0); XCTAssertEqual(off.blinkWakes, 0); XCTAssertEqual(off.copies, 0)

        let on = run60SecondIdle(cursorBlink: true, isVisible: true)
        XCTAssertEqual(on.submits, 120); XCTAssertEqual(on.blinkWakes, 120)
        XCTAssertEqual(on.shapes, 0, "Cursor blink must NEVER re-shape rows")
        XCTAssertEqual(on.copies, 0, "Cursor blink must NEVER call copyFrame")

        let hidden = run60SecondIdle(cursorBlink: true, isVisible: false)
        XCTAssertEqual(hidden.submits, 0); XCTAssertEqual(hidden.blinkWakes, 0); XCTAssertEqual(hidden.shapes, 0)
    }

    // MARK: - Non-DEC Destructive Erase, Standalone Clear & DEC+Resize Crossover

    func testNonDECEraseCoalescingStandaloneClearAndDECResizeCrossover() {
        let clock = TestTerminalRenderClock()
        let scheduler = TerminalFrameScheduler(clock: clock, erasePolicy: .default)
        let policy = TerminalSurfacePolicyState()
        let interaction = TerminalInteractionPresentation(isFocused: true)

        // 1. Standalone non-DEC clear holds for 7.5 ms settle, releases at deadline.
        scheduler.noteContentUpdate(hint: TerminalFrameUpdateHint(contentRevision: 1, eraseRevision: 1), hasPreviousCompleteScene: true, isInteractiveGestureActive: false)
        XCTAssertTrue(scheduler.evaluate(policy: policy, interaction: interaction, cursorPresent: true, cursorModeBlinks: false, hasPendingWork: true, at: clock.now.advanced(by: .milliseconds(4))).isHoldingForEraseCoalescing)
        clock.advance(by: .microseconds(7_500))
        XCTAssertFalse(scheduler.evaluate(policy: policy, interaction: interaction, cursorPresent: true, cursorModeBlinks: false, hasPendingWork: true).isHoldingForEraseCoalescing)

        // 2. Repeated partial erases cap strictly at normalMaxWindow (16.67 ms).
        let burstStart = clock.now
        scheduler.noteContentUpdate(hint: TerminalFrameUpdateHint(contentRevision: 2, eraseRevision: 2), hasPreviousCompleteScene: true, isInteractiveGestureActive: false)
        for step in 1...4 {
            clock.set(burstStart.advanced(by: .milliseconds(step * 4)))
            scheduler.noteContentUpdate(hint: TerminalFrameUpdateHint(contentRevision: UInt64(2 + step), eraseRevision: 2), hasPreviousCompleteScene: true, isInteractiveGestureActive: false)
            XCTAssertTrue(scheduler.evaluate(policy: policy, interaction: interaction, cursorPresent: true, cursorModeBlinks: false, hasPendingWork: true).isHoldingForEraseCoalescing)
        }
        clock.set(burstStart.advanced(by: .microseconds(16_667)))
        XCTAssertFalse(scheduler.evaluate(policy: policy, interaction: interaction, cursorPresent: true, cursorModeBlinks: false, hasPendingWork: true).isHoldingForEraseCoalescing)

        // 3. Full DEC 2026 commit clears hold immediately.
        scheduler.noteContentUpdate(hint: TerminalFrameUpdateHint(contentRevision: 10, eraseRevision: 3, synchronizedRevision: 0), hasPreviousCompleteScene: true, isInteractiveGestureActive: false)
        XCTAssertTrue(scheduler.isCoalescingErase)
        scheduler.noteContentUpdate(hint: TerminalFrameUpdateHint(contentRevision: 11, eraseRevision: 3, synchronizedRevision: 1), hasPreviousCompleteScene: true, isInteractiveGestureActive: false)
        XCTAssertFalse(scheduler.isCoalescingErase)

        // 4. Interactive DEC+resize crossover bounded to 2 ms / 5 ms.
        var interactive = interaction; interactive.lastInputEventSequence = 10; interactive.lastInputActivityTime = clock.now
        scheduler.noteInteraction(interactive, policy: policy)
        let resizeStart = clock.now
        scheduler.noteContentUpdate(hint: TerminalFrameUpdateHint(contentRevision: 12, synchronizedRevision: 2, resizeInterruptedSyncRevision: 1), hasPreviousCompleteScene: true, isInteractiveGestureActive: true)
        XCTAssertTrue(scheduler.evaluate(policy: policy, interaction: interactive, cursorPresent: true, cursorModeBlinks: false, hasPendingWork: true, at: resizeStart.advanced(by: .milliseconds(1))).isHoldingForEraseCoalescing)
        clock.set(resizeStart.advanced(by: .milliseconds(5)))
        XCTAssertFalse(scheduler.evaluate(policy: policy, interaction: interactive, cursorPresent: true, cursorModeBlinks: false, hasPendingWork: true).isHoldingForEraseCoalescing)

        // 5. S6: Delayed render-thread receipt subtracts elapsed time from lastMutationTime (immediate if past hard deadline).
        clock.advance(by: .seconds(1))
        let delayedStart = clock.now
        clock.advance(by: .milliseconds(5))
        scheduler.noteContentUpdate(hint: TerminalFrameUpdateHint(contentRevision: 20, eraseRevision: 4, lastMutationTime: delayedStart), hasPreviousCompleteScene: true, isInteractiveGestureActive: false)
        XCTAssertTrue(scheduler.evaluate(policy: policy, interaction: interaction, cursorPresent: true, cursorModeBlinks: false, hasPendingWork: true, at: delayedStart.advanced(by: .milliseconds(6))).isHoldingForEraseCoalescing)
        XCTAssertFalse(scheduler.evaluate(policy: policy, interaction: interaction, cursorPresent: true, cursorModeBlinks: false, hasPendingWork: true, at: delayedStart.advanced(by: .microseconds(7_500))).isHoldingForEraseCoalescing)

        let lateStart = clock.now
        clock.advance(by: .milliseconds(20))
        scheduler.noteContentUpdate(hint: TerminalFrameUpdateHint(contentRevision: 21, eraseRevision: 5, lastMutationTime: lateStart), hasPreviousCompleteScene: true, isInteractiveGestureActive: false)
        XCTAssertFalse(scheduler.isCoalescingErase, "Erase already past hard deadline on arrival must present immediately")
    }

    // MARK: - Bounded Retry Backoff & Unbind Timer Reset

    func testTransientFailureExponentialBackoffResetsOnlyOnCompletionSuccessAndUnbindClearsTimers() {
        let clock = TestTerminalRenderClock()
        let scheduler = TerminalFrameScheduler(clock: clock, retryBaseDelay: .milliseconds(8), retryMaxDelay: .milliseconds(250))
        let policy = TerminalSurfacePolicyState()
        let interaction = TerminalInteractionPresentation(isFocused: true)

        let expectedDelaysMs: [Int] = [8, 16, 32, 64, 128, 250, 250]
        for expectedMs in expectedDelaysMs {
            let now = clock.now
            let deadline = scheduler.recordTransientFailure(at: now)
            XCTAssertEqual(deadline, now.advanced(by: .milliseconds(expectedMs)))
            let backedOff = scheduler.evaluate(policy: policy, interaction: interaction, cursorPresent: true, cursorModeBlinks: false, hasPendingWork: true, at: now.advanced(by: .milliseconds(1)))
            XCTAssertTrue(backedOff.isBackoffActive)
            XCTAssertTrue(backedOff.frameRateTarget.shouldPauseDisplayLink)
            XCTAssertEqual(backedOff.nextWakeDeadline, deadline)
            clock.set(deadline)
        }
        scheduler.markFrameSubmitted()
        XCTAssertEqual(scheduler.consecutiveFailureCount, expectedDelaysMs.count)
        scheduler.markCompletionSucceeded()
        XCTAssertEqual(scheduler.consecutiveFailureCount, 0)

        _ = scheduler.recordTransientFailure(at: clock.now)
        scheduler.resetForUnbind()
        XCTAssertEqual(scheduler.consecutiveFailureCount, 0)
        XCTAssertFalse(scheduler.isCoalescingErase)
    }
}

/// Deterministic frame provider shared by Scheduler / Surface / WindowRenderThread tests.
final class ScriptedFrameProvider: TerminalFrameProviding, @unchecked Sendable {
    let sourceID: UInt64
    private let lock = NSLock()
    private var frame: TerminalRenderFrame
    private var shouldReturnChanged: Bool
    private var bindingGen: UInt64 = 0
    private(set) var copyCallCount = 0

    init(sourceID: UInt64, frame: TerminalRenderFrame, shouldReturnChanged: Bool = true) {
        self.sourceID = sourceID; self.frame = frame; self.shouldReturnChanged = shouldReturnChanged
    }

    func setNextFrame(_ newFrame: TerminalRenderFrame, changed: Bool = true) {
        lock.lock(); frame = newFrame; shouldReturnChanged = changed; lock.unlock()
    }

    func setDECActive(_ active: Bool) {
        lock.lock(); shouldReturnChanged = !active; lock.unlock()
    }

    func bind(to invalidation: TerminalRenderInvalidation) -> TerminalRenderBinding {
        lock.lock(); bindingGen &+= 1; let gen = bindingGen; lock.unlock()
        invalidation.invalidate(.content)
        return TerminalRenderBinding(sourceID: sourceID, generation: gen) { _ = invalidation.advanceGeneration() }
    }

    func copyFrame(into frame: inout TerminalRenderFrame, onLock: () -> Void, onUnlock: () -> Void) -> Bool {
        lock.lock(); onLock()
        defer { onUnlock(); lock.unlock() }
        copyCallCount += 1
        guard shouldReturnChanged else { return false }
        frame = self.frame; shouldReturnChanged = false
        return true
    }
}
