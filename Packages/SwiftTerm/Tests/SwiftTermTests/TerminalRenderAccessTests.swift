import XCTest
import os
#if canImport(Metal)
import Metal
import QuartzCore
#endif
@testable import SwiftTerm

final class TerminalRenderAccessTests: XCTestCase {
    private let state = TerminalStateGuard(options: .init(cols: 40, rows: 10))
    private var source: TerminalRenderSource { .init(state: state) }

    override func setUp() {
        state.withLock { $0.feed(text: "private") }
    }

    func testTicketReadsCompleteDuringHandoff() {
        let access = TerminalRenderAccess()
        let ticket = TerminalRenderAccessTicket(owner: access, generation: access.snapshot.generation)
        let read = DispatchSemaphore(value: 0)
        XCTAssertTrue(ticket.commit {
            Thread.detachNewThread {
                XCTAssertTrue(ticket.isCurrent)
                XCTAssertTrue(ticket.isVisible)
                read.signal()
            }
            XCTAssertEqual(read.wait(timeout: .now() + 3), .success, "ticket read blocked by handoff")
        })
    }

    func testSceneSubmissionAllowsConcurrentAccessReads() {
        let access = TerminalRenderAccess()
        let ticket = TerminalRenderAccessTicket(owner: access, generation: access.snapshot.generation)
        var scene = TerminalRenderFixtureBuilder.makeScene()
        scene.renderTicket = ticket
        let read = DispatchSemaphore(value: 0)
        XCTAssertTrue(scene.commitIfAuthorized {
            Thread.detachNewThread { [scene] in
                XCTAssertTrue(scene.hasRenderAccess)
                read.signal()
            }
            XCTAssertEqual(read.wait(timeout: .now() + 3), .success, "scene read blocked by submission")
        })
    }

    func testConcurrentCommitsCannotHandoffAfterRevokeReturns() {
        for _ in 0..<100 {
            let access = TerminalRenderAccess()
            let ticket = TerminalRenderAccessTicket(owner: access, generation: access.snapshot.generation)
            let revoked = OSAllocatedUnfairLock(initialState: false)
            let firstHandoff = DispatchSemaphore(value: 0)
            let workers = DispatchGroup()
            var scene = TerminalRenderFixtureBuilder.makeScene()
            scene.renderTicket = ticket
            for worker in 0..<4 {
                DispatchQueue.global().async(group: workers) { [scene] in
                    for attempt in 0..<100 {
                        let handoff = {
                            if attempt == 0 { firstHandoff.signal() }
                            XCTAssertFalse(revoked.withLock { $0 }, "late handoff")
                        }
                        let accepted = worker < 2 ? ticket.commit(handoff) : scene.commitIfAuthorized(handoff)
                        if !accepted { break }
                    }
                }
            }
            XCTAssertEqual(firstHandoff.wait(timeout: .now() + 3), .success)
            XCTAssertTrue(access.transition(to: .revoked))
            revoked.withLock { $0 = true }
            XCTAssertFalse(ticket.commit { XCTFail("handoff after revoke") })
            XCTAssertFalse(scene.commitIfAuthorized { XCTFail("submission after revoke") })
            XCTAssertEqual(workers.wait(timeout: .now() + 3), .success)
        }
    }

    private func assertEmpty(_ frame: TerminalRenderFrame, line: UInt = #line) {
        XCTAssertTrue(frame.lines.isEmpty, line: line)
        XCTAssertTrue(frame.dirtyLines.isEmpty, line: line)
        XCTAssertNil(frame.currentSearchHighlight, line: line)
        XCTAssertEqual(frame.images, .empty, line: line)
        XCTAssertEqual(frame.firstLineAbsoluteIndex, 0, line: line)
        XCTAssertEqual(frame.updateHint, .initial, line: line)
        XCTAssertNil(frame.cursor, line: line)
        XCTAssertEqual(frame.inputAnchor, .zero, line: line)
        XCTAssertNil(frame.selection, line: line)
        XCTAssertTrue(frame.searchHighlights.isEmpty, line: line)
        XCTAssertEqual(frame.cols, 0, line: line)
        XCTAssertEqual(frame.rows, 0, line: line)
    }

    func testC01C08ParserStoppedBeforePublish() throws {
        let checkpoint = try state.serializeState()
        try state.restoreState(checkpoint)
        let old = source
        let done = DispatchSemaphore(value: 0)
        state.readContent { [state] _ in
            DispatchQueue.global().async {
                state.revokeRenderAccess()
                done.signal()
            }
            XCTAssertEqual(done.wait(timeout: .now() + 3), .success)
            var blocked = TerminalRenderFrame()
            XCTAssertTrue(old.copyFrame(into: &blocked, onLock: { XCTFail("entered parser") }, onUnlock: {}))
            XCTAssertTrue(blocked.isAccessRevoked)
            assertEmpty(blocked)
        }
        var frame = TerminalRenderFrame()
        XCTAssertTrue(old.copyFrame(into: &frame))
        assertEmpty(frame)
    }

    func testC02C03C04C07EveryFrameClearsEvenDuringDEC() {
        let a = source, b = source
        var first = TerminalRenderFrame(), second = TerminalRenderFrame()
        XCTAssertTrue(a.copyFrame(into: &first))
        state.withLock { $0.feed(text: "more") }
        XCTAssertTrue(b.copyFrame(into: &second))
        XCTAssertFalse(b.copyFrame(into: &second))
        state.withLock { $0.feed(text: "\u{1b}[?2026h") }
        XCTAssertFalse(a.copyFrame(into: &first))
        state.revokeRenderAccess()
        let previous = first.renderGeneration
        XCTAssertTrue(a.copyFrame(into: &first))
        XCTAssertTrue(first.isAccessRevoked)
        XCTAssertGreaterThan(first.renderGeneration, previous)
        XCTAssertTrue(b.copyFrame(into: &second))
        assertEmpty(first)
        assertEmpty(second)
        var future = TerminalRenderFrame()
        XCTAssertTrue(source.copyFrame(into: &future))
        assertEmpty(future)
        XCTAssertEqual(first.renderGeneration, second.renderGeneration)
        XCTAssertEqual(second.renderGeneration, future.renderGeneration)
    }

    func testC05RevokeInsideViewportRead() {
        var frame = TerminalRenderFrame()
        XCTAssertTrue(source.copyFrame(into: &frame, onLock: { state.revokeRenderAccess() }))
        assertEmpty(frame)
    }

    func testC14C16SuspendPublishAndPermanentRevocation() throws {
        let old = source
        var frame = TerminalRenderFrame()
        let checkpoint = try state.serializeState()
        state.suspendRenderAccess()
        try state.restoreState(checkpoint)
        XCTAssertTrue(old.copyFrame(into: &frame))
        assertEmpty(frame)
        state.authorizeRenderAccess()
        XCTAssertTrue(old.copyFrame(into: &frame))
        XCTAssertFalse(frame.lines.isEmpty)
        state.revokeRenderAccess()
        var revoked = TerminalRenderFrame()
        XCTAssertTrue(old.copyFrame(into: &revoked))
        state.revokeRenderAccess()
        state.authorizeRenderAccess()
        XCTAssertTrue(old.copyFrame(into: &frame))
        assertEmpty(frame)
        XCTAssertEqual(revoked.renderGeneration, frame.renderGeneration)
        XCTAssertTrue(frame.isAccessRevoked)
        let next = TerminalStateGuard()
        XCTAssertTrue(TerminalRenderSource(state: next).copyFrame(into: &frame))
        XCTAssertFalse(frame.lines.isEmpty)
    }

    private struct Fixture {
        let clock = TestTerminalRenderClock()
        let backend: FakeTerminalGPUBackend
        let surface: TerminalRenderSurface
        let drawable: FakeTerminalDrawableSource
        var policy = TerminalSurfacePolicyState.default

        init(_ source: TerminalRenderSource) {
            let p = TerminalRenderFixtureBuilder.makePresentation(cols: 40, rows: 10)
            policy.drawableSize = p.transform.drawableSize
            drawable = FakeTerminalDrawableSource(size: policy.drawableSize, maximumDrawableCount: 2)
            backend = FakeTerminalGPUBackend(clock: clock, maxInFlightFrames: 1)
            surface = TerminalRenderSurface(rowModel: FakeTerminalRowModel(), gpuBackend: backend,
                scheduler: TerminalFrameScheduler(clock: clock), presentation: p, policy: policy)
            surface.bind(to: source)
        }

        func draw() {
            clock.advance(by: .milliseconds(20))
            _ = surface.renderImmediateIfNeeded(drawableSource: drawable)
        }
    }

    func testC09C10SceneAndCaptureInvalidImmediately() {
        let f = Fixture(source)
        f.draw()
        XCTAssertNotNil(f.surface.latestPresentedSnapshot)
        state.withLock { $0.feed(text: "more") }
        f.clock.advance(by: .milliseconds(1))
        XCTAssertTrue(f.surface.prePrepareFrameIfNeeded())
        XCTAssertNotNil(f.surface.recentSubmissionRecords.first?.presentedSnapshot)
        state.revokeRenderAccess()
        XCTAssertTrue(f.surface.recentSubmissionRecords.isEmpty)
        XCTAssertNil(f.surface.latestPresentedSnapshot)
        let done = expectation(description: "capture")
        f.surface.captureOffscreenOnRenderThread { result in
            guard case .success(nil) = result else { done.fulfill(); return XCTFail("old capture") }
            done.fulfill()
        }
        wait(for: [done], timeout: 2)
        XCTAssertTrue(f.backend.offscreenCaptureRevisions.isEmpty)
        let count = f.backend.submissions.count
        f.draw()
        XCTAssertEqual(f.backend.submissions.count, count)
    }

    func testC12C13InFlightLayerAndHiddenRecovery() throws {
        let f = Fixture(source)
        f.backend.autoCompleteSubmissions = false
        f.draw()
        let token = try XCTUnwrap(f.backend.submissions.first?.token)
        let layer = f.surface.layerIsolator.activeLayerID
        var hidden = f.policy
        hidden.isVisible = false
        hidden.isAppActive = false
        hidden.drawableSize = .zero
        f.surface.updatePolicy(hidden)
        state.revokeRenderAccess()
        XCTAssertTrue(f.surface.layerIsolator.isLayerRevoked(layer))
        XCTAssertFalse(f.surface.sessionGate.isEligible(token))
        XCTAssertTrue(f.backend.finishSubmission(submissionID: token.submissionID))
        XCTAssertNil(f.surface.latestPresentedSnapshot)
        f.surface.noteDeviceInvalidated(newDeviceGeneration: f.backend.invalidateDeviceResources())
        f.surface.updatePolicy(f.policy)
        f.draw()
        XCTAssertEqual(f.backend.submissions.count, 1)
    }

    func testC06RevocationAfterViewportUnlock() {
        var frame = TerminalRenderFrame()
        XCTAssertTrue(source.copyFrame(into: &frame, onLock: {}, onUnlock: {}, beforeMaterialization: {
            state.withViewportLock { _ in }
            state.revokeRenderAccess()
        }))
        assertEmpty(frame)
        XCTAssertTrue(frame.isAccessRevoked)
    }

    func testC08StagedCommitDoesNotBlockRevoke() throws {
        let done = DispatchSemaphore(value: 0)
        state.withStagedResizeCommitLock(onLock: {}, onUnlock: {}) { _ in
            DispatchQueue.global().async { [state] in
                state.revokeRenderAccess()
                done.signal()
            }
            XCTAssertEqual(done.wait(timeout: .now() + 3), .success)
        }
        XCTAssertFalse(try state.serializeState().isEmpty)
        var frame = TerminalRenderFrame()
        XCTAssertTrue(source.copyFrame(into: &frame))
        assertEmpty(frame)
    }

    func testC09EraseCoalescingCannotRetainScene() {
        let f = Fixture(source)
        // Keep the fake render clock at the first draw through the erase.
        _ = f.surface.renderImmediateIfNeeded(drawableSource: f.drawable)
        state.withLock { $0.feed(text: "\u{1b}[2J") }
        let tick = TerminalDisplayCadenceTick(timestamp: 1, targetTimestamp: 1.01, duration: 0.01, tickIndex: 1)
        let held = f.surface.renderTick(tick: tick, target: .headless(drawableID: 2, size: f.policy.drawableSize))
        XCTAssertTrue(held.decision.isHoldingForEraseCoalescing)
        let count = f.backend.submissions.count
        state.revokeRenderAccess()
        f.surface.noteSurfaceChanged()
        f.draw()
        XCTAssertEqual(f.backend.submissions.count, count)
        XCTAssertNil(f.surface.latestPresentedSnapshot)
    }

    func testC09BothSurfacesLoseSnapshotsBeforeLayerCallbacks() {
        let a = Fixture(source), b = Fixture(source)
        a.draw()
        b.draw()
        XCTAssertNotNil(a.surface.latestPresentedSnapshot)
        XCTAssertNotNil(b.surface.latestPresentedSnapshot)
        let other = b.surface
        a.surface.layerIsolator.setObserver { _ in
            XCTAssertNil(other.latestPresentedSnapshot)
        }
        state.revokeRenderAccess()
        XCTAssertNil(a.surface.latestPresentedSnapshot)
        XCTAssertNil(b.surface.latestPresentedSnapshot)
    }

    func testC09HeldDECSceneCannotReturn() {
        let f = Fixture(source)
        f.draw()
        state.withLock { $0.feed(text: "\u{1b}[?2026h") }
        f.surface.noteSurfaceChanged()
        f.draw()
        XCTAssertNotNil(f.surface.latestPresentedSnapshot)
        let count = f.backend.submissions.count
        state.revokeRenderAccess()
        f.surface.noteSurfaceChanged()
        f.draw()
        XCTAssertNil(f.surface.latestPresentedSnapshot)
        XCTAssertEqual(f.backend.submissions.count, count)
    }

    private final class DelayedBackend: TerminalGPUBackend {
        let base = FakeTerminalGPUBackend()
        var deviceGeneration: UInt64 { base.deviceGeneration }
        var inFlightCount: Int { base.inFlightCount }
        var maxInFlightFrames: Int { base.maxInFlightFrames }
        var glyphAtlasBytes: Int { base.glyphAtlasBytes }
        var imageTextureBytes: Int { base.imageTextureBytes }
        var finishCapture: (() -> Void)?
        var encoded: TerminalRenderScene?
        func prepareResources(for scene: TerminalRenderScene) -> TerminalResourcePrepareResult {
            base.prepareResources(for: scene)
        }
        func submit(
            scene: TerminalRenderScene, cursorBlinkOn: Bool, token: TerminalSubmissionToken,
            correlation: TerminalPresentationCorrelation, target: TerminalGPURenderTarget,
            onComplete: @escaping @Sendable (TerminalGPUCompletionEvent) -> Void,
            onPresented: @escaping @Sendable (TerminalGPUPresentedEvent) -> Void
        ) -> TerminalGPUSubmissionOutcome {
            encoded = scene
            return base.submit(scene: scene, cursorBlinkOn: cursorBlinkOn, token: token, correlation: correlation,
                               target: target, onComplete: onComplete, onPresented: onPresented)
        }
        func invalidateDeviceResources() -> UInt64 { base.invalidateDeviceResources() }
        func invalidateSessionResources(sessionID: UInt64) { base.invalidateSessionResources(sessionID: sessionID) }
        func captureOffscreen(scene: TerminalRenderScene, cursorBlinkOn: Bool) throws -> TerminalOffscreenCaptureResult {
            try base.captureOffscreen(scene: scene, cursorBlinkOn: cursorBlinkOn)
        }
        func captureOffscreenAsync(
            scene: TerminalRenderScene, cursorBlinkOn: Bool,
            completion: @escaping @Sendable (Result<TerminalOffscreenCaptureResult, Error>) -> Void
        ) {
            let result = Result { try captureOffscreen(scene: scene, cursorBlinkOn: cursorBlinkOn) }
            finishCapture = { completion(result) }
        }
    }

    func testC10C11LateCaptureAndCommitAfterEncoding() throws {
        let backend = DelayedBackend()
        let p = TerminalRenderFixtureBuilder.makePresentation(cols: 40, rows: 10)
        var policy = TerminalSurfacePolicyState.default
        policy.drawableSize = p.transform.drawableSize
        let surface = TerminalRenderSurface(rowModel: FakeTerminalRowModel(), gpuBackend: backend,
                                            presentation: p, policy: policy)
        surface.bind(to: source)
        _ = surface.renderImmediateIfNeeded(drawableSource: FakeTerminalDrawableSource(
            size: policy.drawableSize, maximumDrawableCount: 2))
        let encoded = try XCTUnwrap(backend.encoded)
        XCTAssertTrue(encoded.commitIfAuthorized({}))
        let done = expectation(description: "stale readback discarded")
        surface.captureOffscreenOnRenderThread { result in
            if case .success(nil) = result {} else { XCTFail("late readback") }
            done.fulfill()
        }
        let finish = try XCTUnwrap(backend.finishCapture)
        state.revokeRenderAccess()
        XCTAssertFalse(encoded.commitIfAuthorized { XCTFail("committed revoked scene") })
        finish()
        wait(for: [done], timeout: 2)
    }

    func testC14C16BoundBeforeAuthorizationAndReboundAfterRevocation() {
        let inv = TerminalRenderInvalidation()
        let binding = source.bind(to: inv)
        defer { binding.unbind() }
        _ = inv.takePending()
        state.suspendRenderAccess()
        XCTAssertTrue(inv.takePending().contains(.content))
        let f = Fixture(source)
        f.draw()
        XCTAssertTrue(f.backend.submissions.isEmpty)
        state.authorizeRenderAccess()
        XCTAssertTrue(inv.takePending().contains(.content))
        f.draw()
        XCTAssertNotNil(f.surface.latestPresentedSnapshot)
        state.suspendRenderAccess()
        XCTAssertNil(f.surface.latestPresentedSnapshot)
        state.authorizeRenderAccess()
        f.draw()
        XCTAssertNotNil(f.surface.latestPresentedSnapshot)
        _ = inv.takePending()
        state.revokeRenderAccess()
        XCTAssertTrue(inv.takePending().contains(.content))
        f.surface.bind(to: source)
        state.authorizeRenderAccess()
        f.draw()
        XCTAssertNil(f.surface.latestPresentedSnapshot)
        let next = TerminalStateGuard(options: .init(cols: 40, rows: 10))
        f.surface.bind(to: TerminalRenderSource(state: next))
        state.revokeRenderAccess()
        f.draw()
        XCTAssertNotNil(f.surface.latestPresentedSnapshot)
    }

    func testC15PausePreservesSurfaceAndFrameUntilRevocation() throws {
        let f = Fixture(source)
        f.draw()
        let session = f.surface.activeGenerations.sessionID
        XCTAssertNotNil(f.surface.latestPresentedSnapshot)
        var frame = TerminalRenderFrame()
        _ = source.copyFrame(into: &frame)
        let ticket = try XCTUnwrap(frame.renderTicket)
        state.withLock { $0.feed(text: "later") }
        XCTAssertFalse(source.copyFrame(into: &frame, onLock: {}, onUnlock: {},
            beforeMaterialization: { state.pauseRenderAccess() }))
        XCTAssertFalse(frame.lines.isEmpty)
        let submissions = f.backend.submissions.count
        f.draw()
        XCTAssertEqual(f.backend.submissions.count, submissions)
        XCTAssertFalse(ticket.commit { XCTFail("committed during disconnect") })
        XCTAssertFalse(source.copyFrame(into: &frame, onLock: { XCTFail("read during disconnect") }))
        XCTAssertEqual(f.surface.activeGenerations.sessionID, session)
        XCTAssertNotNil(f.surface.latestPresentedSnapshot)
        state.authorizeRenderAccess()
        XCTAssertEqual(f.surface.activeGenerations.sessionID, session)
        state.pauseRenderAccess()
        state.revokeRenderAccess()
        XCTAssertTrue(source.copyFrame(into: &frame))
        assertEmpty(frame)
        XCTAssertNil(f.surface.latestPresentedSnapshot)
    }

    func testC15ParserSilenceReplayAndResetKeepAccess() throws {
        var frame = TerminalRenderFrame()
        XCTAssertTrue(source.copyFrame(into: &frame))
        let generation = frame.renderGeneration
        XCTAssertFalse(source.copyFrame(into: &frame))
        let checkpoint = try state.serializeState()
        state.withLock { $0.resetToInitialState() }
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertFalse(frame.lines.isEmpty)
        try state.restoreState(checkpoint)
        state.withLock { $0.feed(text: " replay") }
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.renderGeneration, generation)
        XCTAssertFalse(frame.isAccessRevoked)
        XCTAssertFalse(frame.lines.isEmpty)
    }

    #if canImport(Metal)
    func testC11MetalRevokedBetweenEncodeAndCommit() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let renderer = try TerminalMetalRenderer(device: device)
        var scene = TerminalRenderFixtureBuilder.makeScene(revision: 3, sessionID: source.sourceID, bindingGeneration: 1)
        var frame = TerminalRenderFrame()
        XCTAssertTrue(source.copyFrame(into: &frame))
        scene.renderTicket = try XCTUnwrap(frame.renderTicket)
        guard case .ready = renderer.prepareResources(for: scene) else { return XCTFail("prepare") }
        let checks = OSAllocatedUnfairLock(initialState: 0)
        renderer.submissionGate = { [state] _ in
            if checks.withLock({ $0 += 1; return $0 }) == 2 { state.revokeRenderAccess() }
            return true
        }
        let token = TerminalSubmissionToken(sessionID: source.sourceID, surfaceGeneration: 1,
            deviceGeneration: renderer.deviceGeneration, bindingGeneration: 1, sceneRevision: 3, submissionID: 1)
        let outcome = renderer.submit(scene: scene, cursorBlinkOn: true, token: token,
            correlation: .init(sceneRevision: 3, bindingGeneration: 1, isEffectiveContentChange: true),
            target: .headless(drawableID: 1, size: scene.layout.drawableSize),
            onComplete: { _ in XCTFail("completed") }, onPresented: { _ in XCTFail("presented") })
        XCTAssertEqual(checks.withLock { $0 }, 2)
        XCTAssertEqual(outcome, .skipped(reason: .staleSession))
        XCTAssertEqual(renderer.inFlightCount, 0)
        XCTAssertThrowsError(try renderer.captureOffscreen(scene: scene, cursorBlinkOn: true)) {
            XCTAssertTrue($0 is CancellationError)
        }
    }

    func testC12MetalLayerDetachedBeforeLatePresentation() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let container = CALayer()
        let initial = CAMetalLayer()
        initial.device = device
        container.addSublayer(initial)
        let driver = TerminalMetalLayerSwapDriver(initialLayer: initial, containerLayer: container)
        let f = Fixture(source)
        f.surface.installLayerSwapDriver(driver)
        f.backend.autoCompleteSubmissions = false
        f.draw()
        let old = try XCTUnwrap(driver.currentMetalLayer)
        let id = try XCTUnwrap(f.backend.submissions.last?.token.submissionID)
        XCTAssertNotNil(f.surface.submissionRecord(forSubmissionID: id)?.presentedSnapshot)
        state.revokeRenderAccess()
        XCTAssertNil(f.surface.submissionRecord(forSubmissionID: id))
        XCTAssertNil(old.superlayer)
        XCTAssertTrue(old.isHidden)
        XCTAssertNil(driver.currentMetalLayer)
        XCTAssertTrue(f.backend.finishSubmission(submissionID: id))
        XCTAssertNil(f.surface.latestPresentedSnapshot)
    }
    #endif
}
