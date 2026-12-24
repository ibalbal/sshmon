import XCTest
@testable import SwiftTerm

final class TerminalRenderOcclusionTests: XCTestCase {
    private let clock = TestTerminalRenderClock()
    private lazy var backend = FakeTerminalGPUBackend(clock: clock, maxInFlightFrames: 3)
    private let presentation = TerminalRenderFixtureBuilder.makePresentation(cols: 40, rows: 10)
    private var size: TerminalPixelSize { presentation.transform.drawableSize }
    private lazy var drawables = FakeTerminalDrawableSource(size: size, maximumDrawableCount: 2)
    private lazy var source = ScriptedFrameProvider(sourceID: 55, frame: frame(1, "199942"))

    private func makeSurface() -> TerminalRenderSurface {
        backend.autoCompleteSubmissions = false
        let surface = TerminalRenderSurface(
            rowModel: FakeTerminalRowModel(), gpuBackend: backend, scheduler: TerminalFrameScheduler(clock: clock),
            presentation: presentation, policy: TerminalSurfacePolicyState(drawableSize: size)
        )
        surface.bind(to: source)
        return surface
    }

    private func frame(_ revision: UInt64, _ text: String) -> TerminalRenderFrame {
        TerminalRenderFixtureBuilder.makeFrame(
            lines: [text], cols: 40, rows: 10, cursor: nil, updateHint: TerminalFrameUpdateHint(contentRevision: revision)
        )
    }

    private func tick(_ surface: TerminalRenderSurface) -> TerminalGPUSubmissionOutcome? {
        clock.advance(by: .milliseconds(10))
        let tick = TerminalDisplayCadenceTick(
            timestamp: clock.mediaTime, targetTimestamp: clock.mediaTime + 0.01, duration: 0.01, tickIndex: 1
        )
        return surface.renderCadenceTick(tick: tick, drawableSource: drawables).submissionOutcome
    }

    private enum Failure: Error { case missingSubmission }

    private final class TimingOutDrawableSource: TerminalDrawableProviding {
        let pool: FakeTerminalDrawableSource
        let clock: TestTerminalRenderClock

        init(pool: FakeTerminalDrawableSource, clock: TestTerminalRenderClock) {
            self.pool = pool
            self.clock = clock
        }

        var maximumDrawableCount: Int { pool.maximumDrawableCount }
        var inFlightDrawableCount: Int { pool.inFlightDrawableCount }
        var drawablePixelSize: TerminalPixelSize { pool.drawablePixelSize }
        func releaseDrawableSlot() { pool.releaseDrawableSlot() }

        func acquireDrawableIfAvailable() -> TerminalDrawableAcquireResult {
            let result = pool.acquireDrawableIfAvailable()
            if case .unavailable = result { clock.advance(by: .seconds(1)) }
            return result
        }
    }

    func testSilentDisplayLinkAfterDropPresentsLatestOutputAndFontThenSleeps() throws {
        let host = TerminalWindowRunLoopHost(threadName: "silent-link", clock: clock)
        let window = TerminalRenderThreadRuntime(clock: clock, host: host)
        defer { window.shutdownAll() }
        let silent = FakeTerminalDisplayCadenceClock()
        window.installCadenceClock { silent }
        let surface = makeSurface()
        let pool = drawables
        window.attach(TerminalPaneRegistrationBox(surface: surface) { pool })
        let first = try XCTUnwrap(backend.submissions.first)
        XCTAssertTrue(backend.finishSubmission(submissionID: first.token.submissionID, succeeded: true, presentedTime: 0))
        XCTAssertNil(surface.latestPresentedSnapshot)
        window.processWakeupsRoundRobin()

        let start = clock.now
        source.setNextFrame(frame(2, "echo latest"))
        surface.invalidation.invalidate(.content)
        var enlarged = presentation
        enlarged.layout.font.pointSize = 20
        enlarged.layout.layoutRevision += 1
        enlarged.layout.layout.cellMetrics.heightPoints = 24
        surface.updatePresentation(enlarged)
        window.processWakeupsRoundRobin()
        backend.autoCompleteSubmissions = true
        // Only the runtime timer can make progress. No display callbacks or sibling wakes.
        let deadline = try XCTUnwrap(window.nextTimerDeadline)
        XCTAssertGreaterThan(deadline, start)
        clock.set(deadline)
        window.handleTimerFired()
        XCTAssertNil(window.nextTimerDeadline)
        clock.set(start.advanced(by: .seconds(1)))
        XCTAssertEqual(silent.tickCount, 0)
        XCTAssertEqual(backend.submissions.count, 2)
        XCTAssertEqual(surface.latestPresentedSnapshot?.visibleText(), "echo latest")
        XCTAssertEqual(surface.latestPresentedSnapshot?.layout.cellMetrics.heightPoints, 24)
        XCTAssertTrue(silent.isPaused)
        let latest = try XCTUnwrap(backend.submissions.dropFirst().first)
        XCTAssertLessThanOrEqual(start.duration(to: try XCTUnwrap(latest.correlation.submittedTime)), .milliseconds(50) + surface.currentRefreshPeriod * 2)
    }

    func testOlderPresentationCannotRetireNewerDroppedOutput() throws {
        let host = TerminalWindowRunLoopHost(threadName: "delayed-scanout", clock: clock)
        let window = TerminalRenderThreadRuntime(clock: clock, host: host)
        defer { window.shutdownAll() }
        window.installCadenceClock { FakeTerminalDisplayCadenceClock() }
        let surface = makeSurface()
        let pool = drawables
        window.attach(TerminalPaneRegistrationBox(surface: surface) { pool })
        let old = try XCTUnwrap(backend.submissions.first)
        clock.advance(by: .milliseconds(20))
        source.setNextFrame(frame(2, "newer output"))
        surface.invalidation.invalidate(.content)
        window.processWakeupsRoundRobin()
        let newer = try XCTUnwrap(backend.submissions.dropFirst().first)
        XCTAssertTrue(backend.finishSubmission(submissionID: newer.token.submissionID, presentedTime: 0))
        XCTAssertTrue(backend.finishSubmission(submissionID: old.token.submissionID, presentedTime: clock.mediaTime))
        XCTAssertEqual(surface.latestPresentedSnapshot?.visibleText(), "199942")
        window.processWakeupsRoundRobin()
        backend.autoCompleteSubmissions = true
        clock.set(try XCTUnwrap(window.nextTimerDeadline))
        window.handleTimerFired()
        XCTAssertEqual(surface.latestPresentedSnapshot?.visibleText(), "newer output")
        XCTAssertNil(window.nextTimerDeadline)
    }

    func testDrawableTimeoutBackoffStartsAtReturnAndLetsSiblingRender() {
        let host = TerminalWindowRunLoopHost(threadName: "drawable-timeout", clock: clock)
        let window = TerminalRenderThreadRuntime(clock: clock, host: host)
        defer { window.shutdownAll() }
        let blocked = makeSurface()
        let exhausted = TimingOutDrawableSource(pool: drawables, clock: clock)
        drawables.injectUnavailable(count: 2)
        let start = clock.now
        window.attach(TerminalPaneRegistrationBox(surface: blocked) { exhausted })
        let firstReturn = clock.now
        XCTAssertEqual(start.duration(to: firstReturn), .seconds(1))

        let sibling = TerminalRenderSurface(
            rowModel: FakeTerminalRowModel(), gpuBackend: FakeTerminalGPUBackend(clock: clock),
            scheduler: TerminalFrameScheduler(clock: clock), presentation: presentation,
            policy: TerminalSurfacePolicyState(drawableSize: size)
        )
        let siblingPool = FakeTerminalDrawableSource(size: size)
        window.attach(TerminalPaneRegistrationBox(surface: sibling) { siblingPool })
        XCTAssertEqual(host.attachedPaneCount, 2)

        // A sibling wake services both panes, just before the first 8 ms retry deadline.
        clock.advance(by: .milliseconds(7))
        sibling.bind(to: ScriptedFrameProvider(sourceID: 56, frame: frame(1, "sibling output")))
        window.processWakeupsRoundRobin()
        XCTAssertEqual(drawables.acquireCallCount, 1, "A sibling wake must not re-enter the exhausted pool")
        XCTAssertEqual(sibling.latestPresentedSnapshot?.visibleText(), "sibling output")
        XCTAssertEqual(firstReturn.duration(to: clock.now), .milliseconds(7))

        clock.advance(by: .milliseconds(1))
        window.handleTimerFired()
        XCTAssertEqual(drawables.acquireCallCount, 2)
        let secondReturn = clock.now
        XCTAssertEqual(firstReturn.duration(to: secondReturn), .milliseconds(1008))

        // The second timeout doubles the delay to 16 ms, again measured from return.
        clock.advance(by: .milliseconds(15))
        window.processWakeupsRoundRobin()
        XCTAssertEqual(drawables.acquireCallCount, 2)
        clock.advance(by: .milliseconds(1))
        window.handleTimerFired()
        XCTAssertEqual(drawables.acquireCallCount, 3)
        guard let retry = backend.submissions.first else { return XCTFail("No retry when the pool recovered") }
        XCTAssertEqual(retry.correlation.submittedTime, secondReturn.advanced(by: .milliseconds(16)))
        XCTAssertTrue(backend.finishSubmission(submissionID: retry.token.submissionID, succeeded: true, presentedTime: clock.mediaTime))
        XCTAssertEqual(blocked.latestPresentedSnapshot?.visibleText(), "199942")
    }

    private func hideDuringBurst(_ surface: TerminalRenderSurface) throws -> (UInt64, UInt64) {
        // Both submissions are already in flight when the visibility notification arrives.
        guard case .submitted(let first) = tick(surface) else { throw Failure.missingSubmission }
        source.setNextFrame(frame(2, "199977"))
        surface.invalidation.invalidate(.content)
        guard case .submitted(let second) = tick(surface) else { throw Failure.missingSubmission }
        surface.updatePolicy(TerminalSurfacePolicyState(isVisible: false, drawableSize: size))
        XCTAssertNil(surface.prepareWakeup().nextWakeDeadline)
        source.setNextFrame(frame(3, "200000 $"))
        surface.invalidation.invalidate(.content)
        clock.advance(by: .seconds(1))
        return (first.submissionID, second.submissionID)
    }

    func testResumeAfterOccludedCompletionsWithoutPresentation() throws {
        let surface = makeSurface()
        let (first, second) = try hideDuringBurst(surface)
        XCTAssertTrue(backend.finishCompletionOnly(submissionID: first))
        XCTAssertTrue(backend.finishCompletionOnly(submissionID: second))
        XCTAssertNil(surface.latestPresentedSnapshot)
        surface.updatePolicy(TerminalSurfacePolicyState(drawableSize: size))
        let resume = surface.renderImmediateIfNeeded(drawableSource: drawables)
        guard case .submitted(let resumed) = resume.submissionOutcome else {
            return XCTFail("No resume frame. Occupied slots: \(drawables.inFlightDrawableCount), next wake: \(String(describing: resume.decision.nextWakeDeadline))")
        }
        XCTAssertTrue(backend.finishSubmission(submissionID: resumed.submissionID, succeeded: true, presentedTime: clock.mediaTime))
        XCTAssertEqual(surface.latestPresentedSnapshot?.visibleText(), "200000 $")

        clock.advance(by: .seconds(1))
        let resized = TerminalPixelSize(width: size.width + 120, height: size.height)
        drawables.setSize(resized)
        surface.updatePolicy(TerminalSurfacePolicyState(drawableSize: resized))
        surface.noteSurfaceChanged()
        guard case .submitted(let resize) = tick(surface) else { return XCTFail("Resize stalled after watchdog interval") }
        XCTAssertTrue(backend.finishSubmission(submissionID: resize.submissionID, succeeded: true, presentedTime: clock.mediaTime))
        XCTAssertEqual(surface.latestPresentedSnapshot?.layout.drawableSize, resized)
        XCTAssertEqual(surface.latestPresentedSnapshot?.visibleText(), "200000 $")

        source.setNextFrame(frame(4, "next command"))
        surface.invalidation.invalidate(.content)
        guard case .submitted(let next) = tick(surface) else { return XCTFail("Subsequent output stalled") }
        XCTAssertTrue(backend.finishSubmission(submissionID: next.submissionID, succeeded: true, presentedTime: clock.mediaTime))
        XCTAssertEqual(surface.latestPresentedSnapshot?.visibleText(), "next command")
        XCTAssertEqual(drawables.releaseCallCount, drawables.acquireCallCount)
    }

    func testCompletionAfterResumeWakesWaitingFrameWithoutMoreOutput() throws {
        let surface = makeSurface()
        let (first, second) = try hideDuringBurst(surface)
        surface.updatePolicy(TerminalSurfacePolicyState(drawableSize: size))
        XCTAssertNil(surface.renderImmediateIfNeeded(drawableSource: drawables).submissionOutcome)
        XCTAssertEqual(drawables.acquireCallCount, 2)
        XCTAssertTrue(backend.finishCompletionOnly(submissionID: first))
        XCTAssertTrue(surface.invalidation.peekPending().contains(.retry))
        guard case .submitted(let resumed) = surface.renderImmediateIfNeeded(drawableSource: drawables).submissionOutcome else {
            return XCTFail("First completion must allow the final frame to submit")
        }
        XCTAssertTrue(backend.finishSubmission(submissionID: resumed.submissionID, succeeded: true, presentedTime: clock.mediaTime))
        XCTAssertTrue(backend.finishCompletionOnly(submissionID: second))
        XCTAssertEqual(surface.latestPresentedSnapshot?.visibleText(), "200000 $")
        XCTAssertEqual(drawables.releaseCallCount, 3)
    }

    func testCompletionOutlivesSurfaceAndReturnsCapacity() {
        var surface: TerminalRenderSurface? = makeSurface()
        guard case .submitted(let token) = surface?.renderImmediateIfNeeded(drawableSource: drawables).submissionOutcome else {
            return XCTFail("Missing initial submission")
        }
        surface = nil
        XCTAssertEqual(drawables.inFlightDrawableCount, 1)
        XCTAssertTrue(backend.finishCompletionOnly(submissionID: token.submissionID))
        XCTAssertEqual(drawables.releaseCallCount, 1)
    }

    func testRejectedSubmissionAndNonScreenCompletionEachReturnOneSlot() {
        let surface = makeSurface()
        backend.nextSubmitOutcomeOverride = .skipped(reason: .staleSession)
        XCTAssertEqual(tick(surface), .skipped(reason: .staleSession))
        XCTAssertEqual(drawables.releaseCallCount, 1)
        backend.nextSubmitOutcomeOverride = nil
        guard case .submitted(let token) = tick(surface) else { return XCTFail("Could not resubmit") }
        XCTAssertTrue(backend.finishNonScreenSubmission(submissionID: token.submissionID, kind: .simulator, succeeded: true))
        XCTAssertEqual(surface.latestPresentedSnapshot?.visibleText(), "199942")
        XCTAssertEqual(drawables.releaseCallCount, 2)
    }

    func testFailedCompletionWithoutPresentationReleasesSlotAndRetries() throws {
        let surface = makeSurface()
        guard case .submitted(let token) = tick(surface) else { return XCTFail("Missing initial submission") }
        XCTAssertTrue(backend.finishCompletionOnly(submissionID: token.submissionID, succeeded: false))
        XCTAssertEqual(drawables.releaseCallCount, 1)
        XCTAssertNil(surface.latestPresentedSnapshot)
        clock.set(try XCTUnwrap(surface.prepareWakeup().nextWakeDeadline))
        guard case .submitted(let retry) = tick(surface) else { return XCTFail("Missing retry") }
        XCTAssertTrue(backend.finishSubmission(submissionID: retry.submissionID, succeeded: true, presentedTime: clock.mediaTime))
        XCTAssertEqual(surface.latestPresentedSnapshot?.visibleText(), "199942")
        XCTAssertEqual(drawables.releaseCallCount, 2)
    }

    func testLatePresentationReceiptAfterGPUCompletionIsNotADrop() throws {
        let surface = makeSurface()
        guard case .submitted(let token) = tick(surface) else { return XCTFail("Missing initial submission") }
        XCTAssertTrue(backend.finishCompletionOnly(submissionID: token.submissionID))
        // Under load the compositor reports a finished frame several refresh periods later.
        clock.advance(by: .milliseconds(120))
        XCTAssertNil(surface.renderImmediateIfNeeded(drawableSource: drawables).submissionOutcome, "A late receipt is not a drop")
        XCTAssertTrue(backend.finishPresentationOnly(submissionID: token.submissionID, presentedTime: clock.mediaTime))
        XCTAssertNil(surface.renderImmediateIfNeeded(drawableSource: drawables).submissionOutcome)
        XCTAssertNil(surface.prepareWakeup().nextWakeDeadline, "Presented idle surface must not keep a timer")
        XCTAssertEqual(backend.submissions.count, 1)
        XCTAssertEqual(surface.latestPresentedSnapshot?.visibleText(), "199942")
    }

    func testLostReceiptRetriesOneTimeoutAfterSlowGPUCompletion() throws {
        let surface = makeSurface()
        let timeout = TerminalFrameScheduler(clock: clock).presentationWatchdogTimeout
        guard case .submitted(let token) = tick(surface) else { return XCTFail("Missing initial submission") }
        // GPU work outlives the timeout. The receipt clock starts only at completion.
        clock.advance(by: timeout + .milliseconds(100))
        XCTAssertNil(surface.renderImmediateIfNeeded(drawableSource: drawables).submissionOutcome, "Busy GPU is not a drop")
        clock.advance(by: .milliseconds(50))
        let completedAt = clock.now
        XCTAssertTrue(backend.finishCompletionOnly(submissionID: token.submissionID))
        XCTAssertNil(surface.renderImmediateIfNeeded(drawableSource: drawables).submissionOutcome, "Completion is not a drop")
        clock.set(completedAt.advanced(by: timeout - .milliseconds(1)))
        XCTAssertNil(surface.renderImmediateIfNeeded(drawableSource: drawables).submissionOutcome, "Receipt clock starts at GPU completion")
        XCTAssertEqual(surface.prepareWakeup().nextWakeDeadline, completedAt.advanced(by: timeout))
        clock.set(completedAt.advanced(by: timeout))
        guard case .submitted(let retry) = surface.renderImmediateIfNeeded(drawableSource: drawables).submissionOutcome else {
            return XCTFail("Lost receipt must retry one timeout after GPU completion")
        }
        XCTAssertTrue(backend.finishSubmission(submissionID: retry.submissionID, succeeded: true, presentedTime: clock.mediaTime))
        XCTAssertEqual(surface.latestPresentedSnapshot?.visibleText(), "199942")
        XCTAssertNil(surface.prepareWakeup().nextWakeDeadline)
    }

    func testContinuousCompletionsWithoutPresentationThenRealScanout() {
        let surface = makeSurface()
        for revision in 1...200 {
            source.setNextFrame(frame(UInt64(revision), "line \(revision)"))
            surface.invalidation.invalidate(.content)
            guard case .submitted(let token) = tick(surface) else { return XCTFail("Stalled at line \(revision)") }
            XCTAssertTrue(backend.finishCompletionOnly(submissionID: token.submissionID))
        }
        XCTAssertNil(surface.latestPresentedSnapshot)
        source.setNextFrame(frame(201, "prompt"))
        surface.invalidation.invalidate(.content)
        guard case .submitted(let last) = tick(surface) else { return XCTFail("Missing final output") }
        XCTAssertTrue(backend.finishSubmission(submissionID: last.submissionID, succeeded: true, presentedTime: clock.mediaTime))
        XCTAssertEqual(surface.latestPresentedSnapshot?.visibleText(), "prompt")
        XCTAssertEqual(drawables.releaseCallCount, 201)
    }
}
