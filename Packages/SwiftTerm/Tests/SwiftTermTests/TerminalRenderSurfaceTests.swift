import XCTest
import os
@testable import SwiftTerm

final class TerminalRenderSurfaceTests: XCTestCase {
    private let dummyTick = TerminalDisplayCadenceTick(
        timestamp: 1.0, targetTimestamp: 1.008333, duration: 1.0 / 120.0, tickIndex: 1
    )

    private func makeSurface(
        maxInFlight: Int = 3,
        autoComplete: Bool = true,
        policy: TerminalSurfacePolicyState? = nil
    ) -> (TestTerminalRenderClock, FakeTerminalRowModel, FakeTerminalGPUBackend, TerminalPresentationState, TerminalGPURenderTarget, TerminalRenderSurface) {
        let clock = TestTerminalRenderClock()
        let rowModel = FakeTerminalRowModel()
        let backend = FakeTerminalGPUBackend(clock: clock, maxInFlightFrames: maxInFlight)
        backend.autoCompleteSubmissions = autoComplete
        let presentation = TerminalRenderFixtureBuilder.makePresentation(cols: 40, rows: 10)
        let target = TerminalGPURenderTarget.headless(drawableID: 1, size: presentation.transform.drawableSize)
        var resolvedPolicy = policy ?? .default
        if policy == nil { resolvedPolicy.drawableSize = presentation.transform.drawableSize }
        let surface = TerminalRenderSurface(
            rowModel: rowModel, gpuBackend: backend,
            scheduler: TerminalFrameScheduler(clock: clock), presentation: presentation, policy: resolvedPolicy
        )
        return (clock, rowModel, backend, presentation, target, surface)
    }

    // MARK: - On-Demand nextDrawable() Immediate Discrete, Same-Period Coalesce & Recovery (§5.2.1「取缓冲方式改定」)

    func testOnDemandNextDrawableImmediateDiscreteCoalesceSlotCapAndUnavailableRecovery() throws {
        let (clock, _, backend, presentation, _, surface) = makeSurface(maxInFlight: 3, autoComplete: false)
        let drawableSource = FakeTerminalDrawableSource(size: presentation.transform.drawableSize, maximumDrawableCount: 2)
        let source = ScriptedFrameProvider(
            sourceID: 55,
            frame: TerminalRenderFixtureBuilder.makeFrame(lines: ["Echo1"], cols: 40, rows: 10, updateHint: TerminalFrameUpdateHint(contentRevision: 1))
        )
        surface.bind(to: source)

        // 1. Discrete update from idle -> submits IMMEDIATELY via nextDrawable() with cadence clock PAUSED!
        let r1 = surface.renderImmediateIfNeeded(drawableSource: drawableSource)
        guard case .submitted(let tok1) = r1.submissionOutcome else { return XCTFail("Expected immediate discrete submit") }
        XCTAssertEqual(drawableSource.acquireCallCount, 1)
        XCTAssertEqual(drawableSource.inFlightDrawableCount, 1)
        XCTAssertFalse(r1.decision.requiresCadenceClock)
        XCTAssertTrue(r1.shouldPauseDisplayLink)

        // 2. Second discrete update 2 ms later (same 8.33 ms refresh period) -> does NOT call nextDrawable(),
        //    pre-prepares scene and requests cadence clock for next refresh beat!
        clock.advance(by: .milliseconds(2))
        source.setNextFrame(TerminalRenderFixtureBuilder.makeFrame(lines: ["Echo2"], cols: 40, rows: 10, updateHint: TerminalFrameUpdateHint(contentRevision: 2)))
        surface.invalidation.invalidate(.content)
        let r2 = surface.renderImmediateIfNeeded(drawableSource: drawableSource)
        XCTAssertNil(r2.submissionOutcome, "Second discrete update in same period must coalesce to next cadence tick")
        XCTAssertEqual(drawableSource.acquireCallCount, 1)
        XCTAssertTrue(r2.decision.requiresCadenceClock)
        XCTAssertEqual(surface.diagnostics.snapshot().prePreparedFrames, 1)

        // 3. Cadence tick at +7 ms submits pre-prepared Echo2 (now 2/2 drawable slots in flight!).
        clock.advance(by: .milliseconds(7))
        let t2 = surface.renderCadenceTick(tick: dummyTick, drawableSource: drawableSource)
        guard case .submitted(let tok2) = t2.submissionOutcome else { return XCTFail("Expected cadence tick submit") }
        XCTAssertTrue(t2.usedPrePreparedScene)
        XCTAssertEqual(drawableSource.acquireCallCount, 2)
        XCTAssertEqual(drawableSource.inFlightDrawableCount, 2)

        // 4. Third update while 2/2 drawable slots are in-flight -> gated BEFORE nextDrawable()!
        clock.advance(by: .milliseconds(10))
        source.setNextFrame(TerminalRenderFixtureBuilder.makeFrame(lines: ["Echo3"], cols: 40, rows: 10, updateHint: TerminalFrameUpdateHint(contentRevision: 3)))
        surface.invalidation.invalidate(.content)
        let gated = surface.renderImmediateIfNeeded(drawableSource: drawableSource)
        XCTAssertNil(gated.submissionOutcome)
        XCTAssertEqual(drawableSource.acquireCallCount, 2, "Must NOT call nextDrawable() when inFlight == maximumDrawableCount")

        // Completing tok1 recycles drawable slot and wakes .retry automatically!
        _ = backend.finishSubmission(submissionID: tok1.submissionID, succeeded: true, presentedTime: clock.mediaTime + 0.01)
        _ = backend.finishSubmission(submissionID: tok2.submissionID, succeeded: true, presentedTime: clock.mediaTime + 0.02)
        XCTAssertEqual(drawableSource.inFlightDrawableCount, 0)
        XCTAssertTrue(surface.invalidation.peekPending().contains(.retry))

        // 5. nextDrawable() == nil (.unavailable) recovers via bounded retry without blocking and with 0 new output!
        drawableSource.injectUnavailable(count: 1)
        let unavail = surface.renderCadenceTick(tick: dummyTick, drawableSource: drawableSource)
        XCTAssertEqual(unavail.submissionOutcome, .retryableFailure(reason: .drawableUnavailable))
        let retryDeadline = try XCTUnwrap(unavail.decision.nextWakeDeadline)
        clock.set(retryDeadline)
        let recovered = surface.renderCadenceTick(tick: dummyTick, drawableSource: drawableSource)
        guard case .submitted(let tok3) = recovered.submissionOutcome else { return XCTFail("Expected recovery after nil drawable") }
        XCTAssertTrue(recovered.usedPrePreparedScene, "Cached scene reused on retry after nil drawable")
        _ = backend.finishSubmission(submissionID: tok3.submissionID, succeeded: true, presentedTime: clock.mediaTime + 0.01)
        XCTAssertEqual(surface.latestPresentedSnapshot?.visibleText(), "Echo3")
        XCTAssertEqual(drawableSource.inFlightDrawableCount, 0)
    }

    // MARK: - Complete §5.2.1 Behavior Matrix & B2 Pre-Prepare

    func testBehaviorMatrixNoChangeContentCursorFontTransformBlinkIMEAndPrePrepare() {
        let (clock, rowModel, backend, basePres, target, surface) = makeSurface()
        var presentation = basePres
        let frame1 = TerminalRenderFixtureBuilder.makeFrame(
            lines: ["Hello", "World"], cols: 40, rows: 10,
            cursor: TerminalFrameCursor(col: 0, row: 0),
            modes: TerminalFrameModes(altScreen: false, reverseVideo: false, cursorStyle: .blinkBlock, cursorBlink: true),
            updateHint: TerminalFrameUpdateHint(contentRevision: 1, bufferGeneration: 1)
        )
        let source = ScriptedFrameProvider(sourceID: 10, frame: frame1)
        surface.bind(to: source)

        // B2: Pre-prepare runs copyFrame -> buildScene -> prepareResources BEFORE cadence tick arrives!
        XCTAssertTrue(surface.prePrepareFrameIfNeeded())
        XCTAssertEqual(surface.diagnostics.snapshot().prePreparedFrames, 1)
        XCTAssertEqual(backend.submissions.count, 0)
        clock.advance(by: .milliseconds(4))
        let t1 = surface.renderTick(tick: dummyTick, target: target)
        XCTAssertTrue(t1.usedPrePreparedScene)
        XCTAssertFalse(t1.didCopyFrame)
        XCTAssertEqual(backend.submissions.count, 1)
        XCTAssertEqual(surface.diagnostics.snapshot().effectivePresentedFrames, 1)
        XCTAssertGreaterThanOrEqual(surface.diagnostics.snapshot().displayLinkWaitStats.sampleCount, 1)
        XCTAssertNotNil(surface.latestPresentedSnapshot)

        // No change -> 0 copyFrame, 0 shape, 0 submit.
        presentation.interaction.lastInputEventSequence = 1
        presentation.interaction.lastInputActivityTime = clock.now
        surface.updatePresentation(presentation)
        _ = surface.prepareWakeup()
        let copiesBeforeIdle = source.copyCallCount; let buildsBeforeIdle = rowModel.buildSceneCallCount
        let submitsBeforeIdle = backend.submissions.count
        clock.advance(by: .milliseconds(50))
        let tIdle = surface.renderTick(tick: dummyTick, target: target)
        XCTAssertFalse(tIdle.didCopyFrame || tIdle.didBuildScene)
        XCTAssertEqual(source.copyCallCount, copiesBeforeIdle)
        XCTAssertEqual(rowModel.buildSceneCallCount, buildsBeforeIdle)
        XCTAssertEqual(backend.submissions.count, submitsBeforeIdle)

        // Cursor move -> copyFrame, buildScene, submit.
        source.setNextFrame(TerminalRenderFixtureBuilder.makeFrame(
            lines: ["Hello", "World"], cols: 40, rows: 10, cursor: TerminalFrameCursor(col: 3, row: 0),
            modes: TerminalFrameModes(altScreen: false, reverseVideo: false, cursorStyle: .blinkBlock, cursorBlink: true),
            updateHint: TerminalFrameUpdateHint(contentRevision: 2, bufferGeneration: 1), dirtyAll: false
        ), changed: true)
        surface.invalidation.invalidate(.content)
        let tCursor = surface.renderTick(tick: dummyTick, target: target)
        XCTAssertTrue(tCursor.didCopyFrame && tCursor.didBuildScene)
        XCTAssertEqual(backend.submissions.count, 2)

        // Font change -> NO copyFrame, buildScene, submit.
        let copiesBeforeFont = source.copyCallCount
        presentation.layout.layoutRevision += 1; presentation.layout.font.pointSize = 16.0
        surface.updatePresentation(presentation)
        let tFont = surface.renderTick(tick: dummyTick, target: target)
        XCTAssertFalse(tFont.didCopyFrame); XCTAssertEqual(source.copyCallCount, copiesBeforeFont); XCTAssertTrue(tFont.didBuildScene)

        // Subrow transform-only -> NO copyFrame, updateTransform (ZERO reshaping!), submit.
        let shapedBefore = rowModel.metrics.shapedRows; let buildsBefore = rowModel.buildSceneCallCount
        presentation.transform.transformRevision += 1; presentation.transform.subrowOffset = 4.5
        surface.updatePresentation(presentation)
        let tTransform = surface.renderTick(tick: dummyTick, target: target)
        XCTAssertFalse(tTransform.didCopyFrame || tTransform.didBuildScene); XCTAssertTrue(tTransform.didTransformOnly)
        XCTAssertEqual(rowModel.buildSceneCallCount, buildsBefore); XCTAssertEqual(rowModel.metrics.shapedRows, shapedBefore)

        // Blink phase -> NO copyFrame, ZERO RowModel calls, NOT effective content change!
        let buildsBeforeBlink = rowModel.buildSceneCallCount; let effectiveBeforeBlink = surface.diagnostics.snapshot().effectivePresentedFrames
        clock.advance(by: .milliseconds(550))
        let tBlink = surface.renderTick(tick: dummyTick, target: target)
        XCTAssertFalse(tBlink.didCopyFrame || tBlink.didBuildScene || tBlink.didTransformOnly)
        XCTAssertEqual(rowModel.buildSceneCallCount, buildsBeforeBlink)
        XCTAssertEqual(backend.submissions.last?.cursorBlinkOn, false)
        XCTAssertEqual(surface.diagnostics.snapshot().effectivePresentedFrames, effectiveBeforeBlink)

        // S5: Keystroke while cursor is DARK with echo OFF -> triggers immediate lit-phase redraw!
        presentation.interaction.interactionRevision += 1
        presentation.interaction.lastInputEventSequence = 2
        presentation.interaction.lastInputActivityTime = clock.now
        surface.updatePresentation(presentation)
        let tLit = surface.renderTick(tick: dummyTick, target: target)
        XCTAssertNotNil(tLit.submissionOutcome, "Keystroke during dark phase with echo off must redraw lit cursor (S5)")
        XCTAssertEqual(backend.submissions.last?.cursorBlinkOn, true)

        // IME text -> NO copyFrame, buildScene updates preedit, submit.
        let copiesBeforeIME = source.copyCallCount
        presentation.interaction.interactionRevision += 1
        presentation.interaction.ime = TerminalIMEComposition(text: "中文")
        surface.updatePresentation(presentation)
        let tIME = surface.renderTick(tick: dummyTick, target: target)
        XCTAssertFalse(tIME.didCopyFrame); XCTAssertEqual(source.copyCallCount, copiesBeforeIME); XCTAssertTrue(tIME.didBuildScene)
    }

    func testDECActiveWithoutCompleteFrameWaitsAndWithCompleteFrameRetainsOldScene() {
        let (_, rowModel, _, _, target, surface) = makeSurface()
        let source = ScriptedFrameProvider(
            sourceID: 20, frame: TerminalRenderFixtureBuilder.makeFrame(lines: ["Complete"], cols: 40, rows: 10), shouldReturnChanged: false
        )
        surface.bind(to: source)
        let firstTick = surface.renderTick(tick: dummyTick, target: target)
        XCTAssertTrue(firstTick.didCopyFrame && !firstTick.didBuildScene)
        XCTAssertEqual(rowModel.buildSceneCallCount, 0); XCTAssertNil(surface.latestPresentedSnapshot)

        source.setDECActive(false); surface.invalidation.invalidate(.content)
        XCTAssertTrue(surface.renderTick(tick: dummyTick, target: target).didBuildScene)
        XCTAssertEqual(surface.latestPresentedSnapshot?.visibleText(), "Complete")

        source.setDECActive(true)
        let resizedTarget = TerminalGPURenderTarget.headless(drawableID: 2, size: TerminalPixelSize(width: 900, height: 480))
        surface.invalidation.invalidate([.content, .surface])
        let resizeTick = surface.renderTick(tick: dummyTick, target: resizedTarget)
        XCTAssertTrue(resizeTick.didCopyFrame && !resizeTick.didBuildScene && resizeTick.didTransformOnly)
        XCTAssertEqual(surface.latestPresentedSnapshot?.layout.drawableSize, resizedTarget.pixelSize)
        XCTAssertEqual(surface.latestPresentedSnapshot?.visibleText(), "Complete")
    }

    // MARK: - B6 Recovery Suite

    func testB6DroppedPresentationExceedsThreeDropsRecoversWithZeroNewOutputAndPausesWhenHidden() throws {
        let (clock, _, backend, _, target, surface) = makeSurface(autoComplete: false)
        let source = ScriptedFrameProvider(
            sourceID: 901,
            frame: TerminalRenderFixtureBuilder.makeFrame(lines: ["MustPresentEventually"], cols: 40, rows: 10, updateHint: TerminalFrameUpdateHint(contentRevision: 1))
        )
        surface.bind(to: source)

        for drop in 1...3 {
            guard case .submitted(let tok) = surface.renderTick(tick: dummyTick, target: target).submissionOutcome else {
                return XCTFail("Expected submit on drop \(drop)")
            }
            _ = backend.finishSubmission(submissionID: tok.submissionID, succeeded: true, presentedTime: 0)
            XCTAssertNil(surface.latestPresentedSnapshot)
            XCTAssertTrue(surface.invalidation.peekPending().contains(.retry))
            XCTAssertFalse(surface.prepareWakeup().isBackoffActive, "First 3 retries must be fast")
            clock.advance(by: .milliseconds(16))
        }

        for extraDrop in 4...5 {
            guard case .submitted(let tok) = surface.renderTick(tick: dummyTick, target: target).submissionOutcome else {
                return XCTFail("Expected submit on drop \(extraDrop)")
            }
            _ = backend.finishSubmission(submissionID: tok.submissionID, succeeded: true, presentedTime: 0)
            let backedOff = surface.prepareWakeup()
            XCTAssertTrue(backedOff.isBackoffActive, "Drop #\(extraDrop) must enter bounded backoff, not drop permanently")
            clock.set(try XCTUnwrap(backedOff.nextWakeDeadline))
        }

        guard case .submitted(let tokRecover) = surface.renderTick(tick: dummyTick, target: target).submissionOutcome else {
            return XCTFail("Expected recovery submission after >3 drops")
        }
        _ = backend.finishSubmission(submissionID: tokRecover.submissionID, succeeded: true, presentedTime: 5.0)
        XCTAssertEqual(surface.latestPresentedSnapshot?.visibleText(), "MustPresentEventually")
        XCTAssertEqual(surface.diagnostics.snapshot().presentedFrames, 1)
        XCTAssertEqual(surface.diagnostics.snapshot().effectivePresentedFrames, 1)

        // Hide during dropped backoff pauses timer -> visible resume proactively retries with 0 new output!
        source.setNextFrame(TerminalRenderFixtureBuilder.makeFrame(lines: ["HiddenThenVisible"], cols: 40, rows: 10, updateHint: TerminalFrameUpdateHint(contentRevision: 2)))
        surface.invalidation.invalidate(.content)
        for _ in 0..<4 {
            guard case .submitted(let tok) = surface.renderTick(tick: dummyTick, target: target).submissionOutcome else {
                return XCTFail("Expected submit before hide")
            }
            _ = backend.finishSubmission(submissionID: tok.submissionID, succeeded: true, presentedTime: 0)
            let d = surface.prepareWakeup()
            if let dl = d.nextWakeDeadline { clock.set(dl) } else { clock.advance(by: .milliseconds(16)) }
        }
        surface.updatePolicy(TerminalSurfacePolicyState(isVisible: false))
        let hiddenDecision = surface.prepareWakeup()
        XCTAssertNil(hiddenDecision.nextWakeDeadline)
        XCTAssertTrue(hiddenDecision.frameRateTarget.shouldPauseDisplayLink)

        surface.updatePolicy(TerminalSurfacePolicyState(isVisible: true))
        guard case .submitted(let tokResume) = surface.renderTick(tick: dummyTick, target: target).submissionOutcome else {
            return XCTFail("Visibility resume must proactively retry unpresented target with 0 new output")
        }
        _ = backend.finishSubmission(submissionID: tokResume.submissionID, succeeded: true, presentedTime: 9.0)
        XCTAssertEqual(surface.latestPresentedSnapshot?.visibleText(), "HiddenThenVisible")
    }

    func testB6OldGenInFlightSlotReleaseWakesNewSessionAndBackoffPreservesPresentationUpdates() throws {
        let (clock, _, backend, basePres, target, surface) = makeSurface(maxInFlight: 1, autoComplete: false)
        let sessionA = ScriptedFrameProvider(sourceID: 101, frame: TerminalRenderFixtureBuilder.makeFrame(lines: ["SessionA"], cols: 40, rows: 10))
        let sessionB = ScriptedFrameProvider(sourceID: 202, frame: TerminalRenderFixtureBuilder.makeFrame(lines: ["SessionB"], cols: 40, rows: 10))

        surface.bind(to: sessionA)
        guard case .submitted(let tokA) = surface.renderTick(tick: dummyTick, target: target).submissionOutcome else { return XCTFail() }
        surface.bind(to: sessionB)
        let blockedTick = surface.renderTick(tick: dummyTick, target: target)
        XCTAssertNil(blockedTick.submissionOutcome)
        _ = surface.invalidation.takePending()

        _ = backend.finishSubmission(submissionID: tokA.submissionID, succeeded: true, presentedTime: 2.0)
        XCTAssertNil(surface.latestPresentedSnapshot, "Stale Session A callback must NEVER publish snapshot")
        XCTAssertTrue(surface.invalidation.peekPending().contains(.retry), "Stale slot release MUST wake waiting Session B (B6.2)")
        guard case .submitted(let tokB) = surface.renderTick(tick: dummyTick, target: target).submissionOutcome else { return XCTFail() }
        _ = backend.finishSubmission(submissionID: tokB.submissionID, succeeded: true, presentedTime: 3.0)
        XCTAssertEqual(surface.latestPresentedSnapshot?.visibleText(), "SessionB")

        // B6.4 Continuous async failures escalate backoff + B6.3 presentation persisted across backoff!
        _ = surface.renderTick(tick: dummyTick, target: target)
        sessionB.setNextFrame(TerminalRenderFixtureBuilder.makeFrame(lines: ["AsyncFailRecover"], cols: 40, rows: 10, updateHint: TerminalFrameUpdateHint(contentRevision: 2)))
        surface.invalidation.invalidate(.content)
        var lastDelayNs: UInt64 = 0
        for attempt in 1...3 {
            guard case .submitted(let tok) = surface.renderTick(tick: dummyTick, target: target).submissionOutcome else { return XCTFail() }
            _ = backend.finishSubmission(submissionID: tok.submissionID, succeeded: false, presentedTime: 0)
            let d = surface.prepareWakeup()
            XCTAssertTrue(d.isBackoffActive)
            let dl = try XCTUnwrap(d.nextWakeDeadline)
            let delayNs = TerminalTimingRingBuffer.nanoseconds(from: clock.now.duration(to: dl))
            XCTAssertGreaterThan(delayNs, lastDelayNs, "Continuous async failures must escalate backoff (B6.4)")
            lastDelayNs = delayNs
            if attempt == 2 {
                var updated = basePres
                updated.appearance.appearanceRevision = 42; updated.transform.transformRevision = 7; updated.transform.subrowOffset = 6.0
                surface.updatePresentation(updated)
                let earlyReturn = surface.renderTick(tick: dummyTick, target: target)
                XCTAssertTrue(earlyReturn.decision.isBackoffActive); XCTAssertNil(earlyReturn.submissionOutcome)
            }
            clock.set(dl)
        }
        guard case .submitted(let tokFinal) = surface.renderTick(tick: dummyTick, target: target).submissionOutcome else { return XCTFail() }
        _ = backend.finishSubmission(submissionID: tokFinal.submissionID, succeeded: true, presentedTime: 8.0)
        XCTAssertEqual(surface.latestPresentedSnapshot?.visibleText(), "AsyncFailRecover")
        XCTAssertEqual(surface.latestPresentedSnapshot?.layout.subrowOffset, 6.0)
        XCTAssertEqual(surface.submissionRecord(forSubmissionID: tokFinal.submissionID)?.correlation.appearanceRevision, 42)
    }

    // MARK: - B7 Non-Screen Separation, O3 Correlation, S5 Hidden Zero-Wakeup & Unbind, S6 Held Pre-Erase

    func testB7NonScreenCompletionO3CorrelationS5HiddenZeroWakeupsUnbindAndS6HeldPreErase() {
        let (clock, _, backend, basePres, target, surface) = makeSurface(autoComplete: false)
        let wakeCounter = OSAllocatedUnfairLock(initialState: 0)
        surface.invalidation.setWakeHandler { wakeCounter.withLock { $0 += 1 } }
        let source = ScriptedFrameProvider(
            sourceID: 777,
            frame: TerminalRenderFixtureBuilder.makeFrame(lines: ["BeforeClear"], cols: 40, rows: 10, updateHint: TerminalFrameUpdateHint(contentRevision: 1))
        )
        surface.bind(to: source)

        guard case .submitted(let nonScreenTok) = surface.renderTick(tick: dummyTick, target: target).submissionOutcome else { return XCTFail() }
        XCTAssertTrue(backend.finishNonScreenSubmission(submissionID: nonScreenTok.submissionID, kind: .headless, succeeded: true))
        XCTAssertNil(surface.latestPresentedSnapshot, "Non-screen completion MUST NEVER update latestPresentedSnapshot (B7)")
        XCTAssertEqual(surface.diagnostics.snapshot().presentedFrames, 0)
        XCTAssertEqual(surface.diagnostics.snapshot().effectivePresentedFrames, 0)
        XCTAssertEqual(surface.diagnostics.snapshot().nonScreenCompletedFrames, 1)
        let rec = surface.submissionRecord(forSubmissionID: nonScreenTok.submissionID)
        XCTAssertEqual(rec?.nonScreenCompletionKind, .headless)
        XCTAssertEqual(rec?.correlation.presentedTime, 0)
        XCTAssertEqual(rec?.isActuallyPresented, false)

        source.setNextFrame(TerminalRenderFixtureBuilder.makeFrame(lines: ["BeforeClear"], cols: 40, rows: 10, updateHint: TerminalFrameUpdateHint(contentRevision: 2)))
        surface.invalidation.invalidate(.content)
        guard case .submitted(let realTok) = surface.renderTick(tick: dummyTick, target: target).submissionOutcome else { return XCTFail() }
        clock.advance(by: .milliseconds(5))
        XCTAssertTrue(backend.finishSubmission(submissionID: realTok.submissionID, succeeded: true, presentedTime: clock.mediaTime))
        XCTAssertEqual(surface.latestPresentedSnapshot?.visibleText(), "BeforeClear")
        XCTAssertEqual(surface.submissionRecord(forSubmissionID: realTok.submissionID)?.isActuallyPresented, true)

        // S6: Redrawing held pre-erase scene during erase coalescing MUST NOT be flagged isEffectiveContentChange!
        source.setNextFrame(TerminalRenderFixtureBuilder.makeFrame(lines: [""], cols: 40, rows: 10, updateHint: TerminalFrameUpdateHint(contentRevision: 3, eraseRevision: 1, lastMutationTime: clock.now)))
        surface.invalidation.invalidate(.content)
        XCTAssertTrue(surface.renderTick(tick: dummyTick, target: target).decision.isHoldingForEraseCoalescing)
        surface.invalidation.invalidate(.surface)
        let heldResizeTarget = TerminalGPURenderTarget.headless(drawableID: 2, size: TerminalPixelSize(width: 720, height: 320))
        guard case .submitted(let heldTok) = surface.renderTick(tick: dummyTick, target: heldResizeTarget).submissionOutcome else { return XCTFail() }
        XCTAssertEqual(surface.submissionRecord(forSubmissionID: heldTok.submissionID)?.correlation.isEffectiveContentChange, false)
        _ = backend.finishSubmission(submissionID: heldTok.submissionID, succeeded: true, presentedTime: clock.mediaTime + 0.01)

        // S5: Hidden surface produces ZERO RunLoop wakeups even under heavy content & presentation updates!
        surface.updatePolicy(TerminalSurfacePolicyState(isVisible: false))
        _ = surface.prepareWakeup()
        let wakesWhileHiddenBaseline = wakeCounter.withLock { $0 }
        for i in 1...25 {
            source.setNextFrame(TerminalRenderFixtureBuilder.makeFrame(lines: ["Hidden-\(i)"], cols: 40, rows: 10, updateHint: TerminalFrameUpdateHint(contentRevision: UInt64(10 + i))))
            surface.invalidation.invalidate(.content)
            var p = basePres; p.appearance.appearanceRevision = UInt64(i)
            surface.updatePresentation(p)
        }
        XCTAssertEqual(wakeCounter.withLock { $0 }, wakesWhileHiddenBaseline, "Hidden surface MUST produce ZERO RunLoop wakeups (S5)")
        XCTAssertGreaterThan(surface.invalidation.suppressedWakeCount, 0)

        surface.updatePolicy(TerminalSurfacePolicyState(isVisible: true))
        XCTAssertEqual(wakeCounter.withLock { $0 }, wakesWhileHiddenBaseline + 1)

        surface.unbind()
        let unboundDecision = surface.prepareWakeup()
        XCTAssertNil(unboundDecision.nextWakeDeadline, "unbind() must clear all pending timers (S5)")
        XCTAssertTrue(unboundDecision.frameRateTarget.shouldPauseDisplayLink)
    }

    func testCrossSessionRapidRebindAndSameSessionContinuity() {
        let (_, _, backend, _, target, surface) = makeSurface(maxInFlight: 32, autoComplete: false)
        let sessionA = ScriptedFrameProvider(sourceID: 101, frame: TerminalRenderFixtureBuilder.makeFrame(lines: ["SESSION_A"], cols: 40, rows: 10))
        let sessionB = ScriptedFrameProvider(sourceID: 202, frame: TerminalRenderFixtureBuilder.makeFrame(lines: ["SESSION_B"], cols: 40, rows: 10))
        surface.bind(to: sessionA)
        guard case .submitted(let tokA) = surface.renderTick(tick: dummyTick, target: target).submissionOutcome else { return XCTFail() }
        surface.bind(to: sessionB)
        XCTAssertNil(surface.latestPresentedSnapshot)
        guard case .submitted(let tokB) = surface.renderTick(tick: dummyTick, target: target).submissionOutcome else { return XCTFail() }
        _ = backend.finishSubmission(submissionID: tokA.submissionID, succeeded: true, presentedTime: 1.0)
        XCTAssertNil(surface.latestPresentedSnapshot)
        _ = backend.finishSubmission(submissionID: tokB.submissionID, succeeded: true, presentedTime: 2.0)
        XCTAssertEqual(surface.latestPresentedSnapshot?.visibleText(), "SESSION_B")

        sessionB.setDECActive(true)
        surface.bind(to: sessionB)
        XCTAssertEqual(surface.latestPresentedSnapshot?.visibleText(), "SESSION_B")
    }

    func testB6MissingPresentedHandlerWatchdogRecoversAndReclaimsDrawableSlotWithoutPolling() throws {
        let (clock, _, backend, presentation, _, surface) = makeSurface(maxInFlight: 3, autoComplete: false)
        let drawableSource = FakeTerminalDrawableSource(size: presentation.transform.drawableSize, maximumDrawableCount: 2)
        let source = ScriptedFrameProvider(
            sourceID: 808,
            frame: TerminalRenderFixtureBuilder.makeFrame(
                lines: ["ColdStartRecover"], cols: 40, rows: 10,
                modes: TerminalFrameModes(altScreen: false, reverseVideo: false, cursorStyle: .steadyBlock, cursorBlink: false),
                updateHint: TerminalFrameUpdateHint(contentRevision: 1)
            )
        )
        surface.bind(to: source)

        // Submit #1: GPU addCompletedHandler fires (succeeded: true), but QuartzCore NEVER fires addPresentedHandler!
        let r1 = surface.renderImmediateIfNeeded(drawableSource: drawableSource)
        guard case .submitted(let tok1) = r1.submissionOutcome else { return XCTFail("Expected initial submit") }
        XCTAssertEqual(drawableSource.inFlightDrawableCount, 1)
        let watchdogDeadline = try XCTUnwrap(r1.decision.nextWakeDeadline, "Watchdog one-shot deadline must be armed while unpresented")
        XCTAssertTrue(r1.decision.nextWakeReason.isEmpty, "Watchdog timer must not emit spurious invalidation reason")
        XCTAssertTrue(backend.finishCompletionOnly(submissionID: tok1.submissionID, succeeded: true))
        XCTAssertNil(surface.latestPresentedSnapshot)
        XCTAssertEqual(drawableSource.inFlightDrawableCount, 1, "Slot still held until watchdog reclaims")

        // Advance clock past watchdog -> watchdog reclaims leaked drawable slot and submits retry immediately with 0 new output!
        clock.set(watchdogDeadline)
        let r2 = surface.renderImmediateIfNeeded(drawableSource: drawableSource)
        guard case .submitted(let tok2) = r2.submissionOutcome else { return XCTFail("Watchdog must trigger retry submission") }
        XCTAssertEqual(drawableSource.inFlightDrawableCount, 1, "Leaked slot from tok1 must be reclaimed before tok2 acquires its slot")
        XCTAssertEqual(drawableSource.releaseCallCount, 1)

        // Retry presents cleanly -> snapshot updates, slot returns to 0, watchdog disarms cleanly!
        XCTAssertTrue(backend.finishSubmission(submissionID: tok2.submissionID, succeeded: true, presentedTime: clock.mediaTime + 0.016))
        XCTAssertEqual(surface.latestPresentedSnapshot?.visibleText(), "ColdStartRecover")
        XCTAssertEqual(drawableSource.inFlightDrawableCount, 0)
        XCTAssertEqual(drawableSource.releaseCallCount, 2)
        let idleDecision = surface.prepareWakeup()
        XCTAssertNil(idleDecision.nextWakeDeadline, "Watchdog must disarm after real presentation")

        // Hidden surface must disarm watchdog completely (zero timers while hidden, S5).
        source.setNextFrame(TerminalRenderFixtureBuilder.makeFrame(lines: ["HiddenWatchdog"], cols: 40, rows: 10, updateHint: TerminalFrameUpdateHint(contentRevision: 2)))
        surface.invalidation.invalidate(.content)
        guard case .submitted(let tok3) = surface.renderImmediateIfNeeded(drawableSource: drawableSource).submissionOutcome else { return XCTFail() }
        XCTAssertTrue(backend.finishCompletionOnly(submissionID: tok3.submissionID, succeeded: true))
        surface.updatePolicy(TerminalSurfacePolicyState(isVisible: false))
        XCTAssertNil(surface.prepareWakeup().nextWakeDeadline, "Hidden surface must pause watchdog timer completely")
    }

    func testSimulatorNonScreenPublishesSnapshotPreservingB7WhileHeadlessUnbindAndRevokeStayNil() throws {
        let (clock, _, backend, _, target, surface) = makeSurface(maxInFlight: 4, autoComplete: false)
        func submit(_ g: TerminalStateGuard, _ text: String) throws -> TerminalSubmissionToken {
            g.withLock { $0.feed(text: text) }
            guard case .submitted(let t) = surface.renderTick(tick: dummyTick, target: target).submissionOutcome else { throw CancellationError() }
            return t
        }
        // 1. `.headless` never publishes; `.simulator` publishes by sceneRevision with presentedTime == 0 & B7 = 0.
        let guardA = TerminalStateGuard(options: TerminalOptions(cols: 40, rows: 10)); surface.bind(to: TerminalRenderSource(state: guardA))
        let headTok = try submit(guardA, "HeadlessFirst")
        XCTAssertTrue(backend.finishNonScreenSubmission(submissionID: headTok.submissionID, kind: .headless, succeeded: true))
        XCTAssertNil(surface.latestPresentedSnapshot); XCTAssertEqual(surface.submissionRecord(forSubmissionID: headTok.submissionID)?.correlation.presentedTime, 0)
        let simTok1 = try submit(guardA, "\r\nSimRev1"); let simTok2 = try submit(guardA, "\r\nSimRev2")
        XCTAssertTrue(backend.finishNonScreenSubmission(submissionID: simTok2.submissionID, kind: .simulator, succeeded: true))
        XCTAssertTrue(surface.latestPresentedSnapshot?.visibleText().contains("SimRev2") == true)
        let rec2 = try XCTUnwrap(surface.submissionRecord(forSubmissionID: simTok2.submissionID))
        XCTAssertEqual(rec2.nonScreenCompletionKind, .simulator); XCTAssertEqual(rec2.correlation.presentedTime, 0); XCTAssertFalse(rec2.isActuallyPresented)
        let r = surface.diagnostics.report(); let d = r.snapshot
        XCTAssertEqual(d.presentedFrames, 0); XCTAssertEqual(d.effectivePresentedFrames, 0); XCTAssertEqual(d.nonScreenCompletedFrames, 2)
        XCTAssertEqual(r.measuredDisplayCadenceHz, 0); XCTAssertEqual(r.displayCadenceStats.sampleCount, 0); XCTAssertEqual(d.presentLatencyStats.sampleCount, 0); XCTAssertEqual(d.lastPresentedSceneRevision, 0)
        // 2. Older sceneRevision & failed `.simulator` do not overwrite; `unbind` & `revokeRenderAccess` clear and reject late completions.
        XCTAssertTrue(backend.finishNonScreenSubmission(submissionID: simTok1.submissionID, kind: .simulator, succeeded: true))
        let failTok = try submit(guardA, "\r\nSimFail")
        XCTAssertTrue(backend.finishNonScreenSubmission(submissionID: failTok.submissionID, kind: .simulator, succeeded: false))
        XCTAssertTrue(surface.latestPresentedSnapshot?.visibleText().contains("SimRev2") == true)
        if let dl = surface.prepareWakeup().nextWakeDeadline { clock.set(dl) }
        let unbindTok = try submit(guardA, "\r\nLateUnbind"); surface.unbind(); XCTAssertNil(surface.latestPresentedSnapshot)
        XCTAssertTrue(backend.finishNonScreenSubmission(submissionID: unbindTok.submissionID, kind: .simulator, succeeded: true)); XCTAssertNil(surface.latestPresentedSnapshot)
        let guardB = TerminalStateGuard(options: TerminalOptions(cols: 40, rows: 10)); surface.bind(to: TerminalRenderSource(state: guardB))
        let revTok1 = try submit(guardB, "BeforeRevoke")
        XCTAssertTrue(backend.finishNonScreenSubmission(submissionID: revTok1.submissionID, kind: .simulator, succeeded: true))
        XCTAssertTrue(surface.latestPresentedSnapshot?.visibleText().contains("BeforeRevoke") == true)
        let revTok2 = try submit(guardB, "\r\nAfterRevoke"); guardB.revokeRenderAccess(); XCTAssertNil(surface.latestPresentedSnapshot)
        XCTAssertTrue(backend.finishNonScreenSubmission(submissionID: revTok2.submissionID, kind: .simulator, succeeded: true)); XCTAssertNil(surface.latestPresentedSnapshot)
        // 3. Direct mailbox check: `.simulator` publishes snapshot without advancing `lastPresentedSubmissionID`.
        let gate = TerminalSurfaceSessionGate(initial: .init(sessionID: 9, surfaceGeneration: 1, deviceGeneration: 1, bindingGeneration: 1))
        let diagBox = TerminalRenderDiagnostics(); let mbox = TerminalSurfaceMailbox(presentation: .default, policy: .default, sessionGate: gate, clock: clock)
        let tok = TerminalSubmissionToken(sessionID: 9, surfaceGeneration: 1, deviceGeneration: 1, bindingGeneration: 1, sceneRevision: 3, submissionID: 77)
        let snap = TerminalRowModel().buildScene(frame: TerminalRenderFixtureBuilder.makeFrame(lines: ["MboxSim"], cols: 10, rows: 2), presentation: .default, sessionID: 9, bindingGeneration: 1, sceneRevision: 3).presentedSnapshot
        mbox.recordInFlightSubmission(token: tok, correlation: .init(submissionID: 77, sourceID: 9), snapshot: snap, isCrossSessionClear: false, submitTime: clock.now, gpuSignpost: diagBox.signposter.beginInterval(.gpuComplete), presentSignpost: diagBox.signposter.beginInterval(.presented), drawableSlotRelease: nil)
        _ = mbox.handleNonScreenCompletion(.init(kind: .simulator, token: tok, succeeded: true, gpuCompletedTime: clock.now, correlation: .init(submissionID: 77, sourceID: 9)), diagnostics: diagBox)
        XCTAssertEqual(mbox.latestPresentedSnapshot?.visibleText(), "MboxSim"); XCTAssertEqual(mbox.lastPresentedSubmissionID, 0)
    }
}
