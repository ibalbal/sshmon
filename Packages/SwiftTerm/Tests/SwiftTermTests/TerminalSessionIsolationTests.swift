import XCTest
import os
#if canImport(Metal)
import Metal
#endif
#if canImport(QuartzCore)
import QuartzCore
#endif
@testable import SwiftTerm

final class TerminalSessionIsolationTests: XCTestCase {
    // MARK: - B4 Counterexample 1: A -> B -> B & A -> B -> A Before Mailbox Drain

    func testBindingTrackerDetectsABBAAndABABeforeDrainAsCrossSession() {
        var tracker = TerminalRenderBindingTracker()

        // Initial bind 0 -> A (sourceID 100)
        let d0 = tracker.applyRebind(targetSourceID: 100, targetBindingGeneration: 1, targetSurfaceGeneration: 1)
        XCTAssertTrue(d0.isCrossSession)
        XCTAssertFalse(d0.requiresOldSessionResourcePurge)
        XCTAssertTrue(d0.requiresClearToTargetBackground)

        let ctxA = tracker.captureContext(deviceGeneration: 1)
        tracker.recordCopiedFrameProvenance(ctxA)
        XCTAssertEqual(tracker.frameProvenance, ctxA)

        // Counterexample 1: A -> B -> B happens on main thread BEFORE render thread drains mailbox.
        // Even if mailbox overwrote pendingRebind and reported mailboxObservedCrossSession = false,
        // render-thread appliedSourceID is STILL 100 (A) != 200 (B), so crossSession MUST be true!
        let dABB = tracker.applyRebind(
            targetSourceID: 200,
            targetBindingGeneration: 3,
            targetSurfaceGeneration: 2,
            mailboxObservedCrossSession: false
        )
        XCTAssertTrue(dABB.isCrossSession, "A -> B -> B before drain MUST be detected as cross-session")
        XCTAssertEqual(dABB.previousAppliedSourceID, 100)
        XCTAssertTrue(dABB.requiresOldSessionResourcePurge)
        XCTAssertTrue(dABB.requiresClearToTargetBackground)
        XCTAssertNil(tracker.frameProvenance, "Cross-session switch must wipe old frame provenance")

        // Record B's frame provenance, then test A -> B -> A (B -> A -> B) via sticky mailbox flag.
        let ctxB = tracker.captureContext(deviceGeneration: 1)
        tracker.recordCopiedFrameProvenance(ctxB)
        let dABA = tracker.applyRebind(
            targetSourceID: 200,
            targetBindingGeneration: 5,
            targetSurfaceGeneration: 4,
            mailboxObservedCrossSession: true
        )
        XCTAssertTrue(dABA.isCrossSession, "Intervening cross-session transition before drain must purge state")
        XCTAssertNil(tracker.frameProvenance)

        // Same-session rebind B -> B without intervening cross-session preserves provenance for B ONLY.
        let ctxB2 = tracker.captureContext(deviceGeneration: 1)
        tracker.recordCopiedFrameProvenance(ctxB2)
        let dSame = tracker.applyRebind(
            targetSourceID: 200,
            targetBindingGeneration: 6,
            targetSurfaceGeneration: 4,
            mailboxObservedCrossSession: false
        )
        XCTAssertFalse(dSame.isCrossSession)
        tracker.refreshSameSessionProvenance(deviceGeneration: 1)
        XCTAssertEqual(tracker.frameProvenance?.sourceID, 200)
        XCTAssertEqual(tracker.frameProvenance?.bindingGeneration, 6)

        // Unbind B -> 0 purges B and does NOT clear-to-target-background.
        let dUnbind = tracker.applyRebind(targetSourceID: 0, targetBindingGeneration: 7, targetSurfaceGeneration: 5)
        XCTAssertTrue(dUnbind.isCrossSession)
        XCTAssertTrue(dUnbind.requiresOldSessionResourcePurge)
        XCTAssertFalse(dUnbind.requiresClearToTargetBackground)
        XCTAssertNil(tracker.frameProvenance)
    }

    func testDEC2026RebindAfterDrainBeforeFirstSubmit() throws {
        try verifyFrozenRebind { surface, backend, _ in
            _ = surface.prepareWakeup()
            XCTAssertEqual(backend.submissions.count, 1, "Only A has reached the GPU")
        }
    }

    func testDEC2026RebindBeforeFirstGPUCompletion() throws {
        try verifyFrozenRebind { surface, backend, drawable in
            guard case .submitted = surface.renderImmediateIfNeeded(drawableSource: drawable).submissionOutcome
            else { return XCTFail("Expected B's first clear in flight") }
            XCTAssertEqual(backend.inFlightCount, 1)
        }
    }

    private func verifyFrozenRebind(
        betweenBinds: (TerminalRenderSurface, FakeTerminalGPUBackend, FakeTerminalDrawableSource) -> Void
    ) throws {
        let clock = TestTerminalRenderClock()
        let backend = FakeTerminalGPUBackend(clock: clock)
        let presentation = TerminalRenderFixtureBuilder.makePresentation(cols: 16, rows: 2)
        let drawable = FakeTerminalDrawableSource(size: presentation.transform.drawableSize)
        let surface = TerminalRenderSurface(
            rowModel: TerminalRowModel(), gpuBackend: backend, scheduler: TerminalFrameScheduler(clock: clock),
            presentation: presentation, policy: TerminalSurfacePolicyState(drawableSize: drawable.drawablePixelSize)
        )
        defer { surface.invalidate() }
        let a = TerminalStateGuard(options: .init(cols: 16, rows: 2))
        let b = TerminalStateGuard(options: .init(cols: 16, rows: 2))
        let sourceB = TerminalRenderSource(state: b)
        func feed(_ text: String, into state: TerminalStateGuard) {
            let bytes = Array(text.utf8)
            XCTAssertEqual(state.feed(bytes[...]), bytes.count)
        }
        feed("SESSION-A", into: a)
        surface.bind(to: TerminalRenderSource(state: a))
        _ = surface.renderImmediateIfNeeded(drawableSource: drawable)
        XCTAssertTrue(surface.latestPresentedSnapshot?.visibleText().contains("SESSION-A") == true)

        feed("\u{1B}[?2026hSESSION-B", into: b)
        backend.autoCompleteSubmissions = false
        surface.bind(to: sourceB)
        betweenBinds(surface, backend, drawable)
        surface.bind(to: sourceB)
        backend.autoCompleteSubmissions = true
        let tick = TerminalDisplayCadenceTick(timestamp: 1, targetTimestamp: 1.016, duration: 1.0 / 60, tickIndex: 1)
        let result = surface.renderCadenceTick(tick: tick, drawableSource: drawable)
        guard case .submitted(let token) = result.submissionOutcome else {
            return XCTFail("Latest binding must present B's background without another output event")
        }
        XCTAssertTrue(surface.activeGenerations.matches(token))
        XCTAssertEqual(token.sessionID, sourceB.sourceID)
        XCTAssertTrue(try XCTUnwrap(surface.submissionRecord(forSubmissionID: token.submissionID)).isCrossSessionClear)
        for old in backend.submissions.dropLast() where old.sessionID == sourceB.sourceID {
            XCTAssertTrue(backend.finishSubmission(submissionID: old.token.submissionID, succeeded: true, presentedTime: 2))
        }
        XCTAssertNil(surface.latestPresentedSnapshot)
        XCTAssertNil(surface.prepareWakeup().nextWakeDeadline)
        clock.advance(by: .seconds(1))
        XCTAssertNil(surface.renderImmediateIfNeeded(drawableSource: drawable).submissionOutcome)

        feed("\u{1B}[?2026l", into: b)
        _ = surface.renderImmediateIfNeeded(drawableSource: drawable)
        let snapshot = try XCTUnwrap(surface.latestPresentedSnapshot)
        XCTAssertEqual(snapshot.bindingGeneration, token.bindingGeneration)
        XCTAssertTrue(snapshot.visibleText().contains("SESSION-B"))

        // Once B has a complete frame, rebinding during the next freeze must redraw
        // that frame under the new generation without exposing partial output.
        feed("\u{1B}[?2026h\rPARTIAL", into: b)
        surface.bind(to: sourceB)
        _ = surface.renderCadenceTick(tick: tick, drawableSource: drawable)
        let rebound = try XCTUnwrap(surface.latestPresentedSnapshot)
        XCTAssertEqual(rebound.bindingGeneration, surface.activeGenerations.bindingGeneration)
        XCTAssertEqual(rebound.visibleText(), snapshot.visibleText())
    }

    // MARK: - B4 Counterexample 2: Concurrent Rebind Before / Mid-copyFrame

    func testDEC2026RebindDuringCopyRetainsLastCompleteFrameOfSameSession() throws {
        struct RebindingSource: TerminalFrameProviding {
            let source: TerminalRenderSource
            let surface: TerminalRenderSurface
            var sourceID: UInt64 { source.sourceID }
            func bind(to invalidation: TerminalRenderInvalidation) -> TerminalRenderBinding {
                source.bind(to: invalidation)
            }
            func copyFrame(into frame: inout TerminalRenderFrame, onLock: () -> Void, onUnlock: () -> Void) -> Bool {
                let changed = source.copyFrame(into: &frame, onLock: onLock, onUnlock: onUnlock)
                surface.bind(to: source)
                return changed
            }
        }
        let state = TerminalStateGuard(options: .init(cols: 16, rows: 2))
        let source = TerminalRenderSource(state: state)
        let clock = TestTerminalRenderClock()
        let presentation = TerminalRenderFixtureBuilder.makePresentation(cols: 16, rows: 2)
        let drawable = FakeTerminalDrawableSource(size: presentation.transform.drawableSize)
        let surface = TerminalRenderSurface(
            rowModel: TerminalRowModel(), gpuBackend: FakeTerminalGPUBackend(clock: clock),
            scheduler: TerminalFrameScheduler(clock: clock), presentation: presentation,
            policy: TerminalSurfacePolicyState(drawableSize: drawable.drawablePixelSize)
        )
        defer { surface.invalidate() }
        let complete = Array("COMPLETE".utf8)
        XCTAssertEqual(state.feed(complete[...]), complete.count)
        surface.bind(to: source)
        _ = surface.renderImmediateIfNeeded(drawableSource: drawable)
        let snapshot = try XCTUnwrap(surface.latestPresentedSnapshot)
        let pending = Array("\u{1B}[?2026h\rPARTIAL".utf8)
        XCTAssertEqual(state.feed(pending[...]), pending.count)
        surface.bind(to: RebindingSource(source: source, surface: surface))
        XCTAssertNil(surface.renderImmediateIfNeeded(drawableSource: drawable).submissionOutcome)
        _ = surface.renderImmediateIfNeeded(drawableSource: drawable)
        let rebound = try XCTUnwrap(surface.latestPresentedSnapshot)
        XCTAssertEqual(rebound.bindingGeneration, surface.activeGenerations.bindingGeneration)
        XCTAssertEqual(rebound.visibleText(), snapshot.visibleText())
    }

    func testBoundFrameCaptureDiscardsFrameImmediatelyOnMidCopyRebind() {
        let gate = TerminalSurfaceSessionGate(
            initial: TerminalSurfaceGenerationTuple(sessionID: 100, surfaceGeneration: 1, deviceGeneration: 1, bindingGeneration: 1)
        )
        let sourceA = ScriptedFrameProvider(
            sourceID: 100,
            frame: TerminalRenderFixtureBuilder.makeFrame(lines: ["SECRET-FROM-A"], cols: 32, rows: 4)
        )
        let contextA = TerminalCapturedFrameContext(
            sourceID: 100, bindingGeneration: 1, surfaceGeneration: 1, deviceGeneration: 1
        )
        let capture = TerminalBoundFrameCapture(source: sourceA, context: contextA)

        // 1. Mid-copyFrame rebind: gate switches from A(100, gen 1) to B(200, gen 2) while copyFrame is running!
        var frame = TerminalRenderFrame()
        let outcome = capture.executeValidatedCopy(into: &frame, gate: gate) { src, dst in
            let changed = src.copyFrame(into: &dst, onLock: {}, onUnlock: {})
            // Simulate concurrent main-thread surface.bind(to: B) right before copyFrame returns!
            _ = gate.update { t in
                t.sessionID = 200
                t.bindingGeneration = 2
                t.surfaceGeneration = 2
            }
            return changed
        }

        XCTAssertEqual(outcome, .invalidatedDuringCopy)
        XCTAssertTrue(frame.lines.isEmpty, "Mid-copy rebind MUST immediately wipe A's copied bytes from frame")
        XCTAssertFalse(contextA.isStillEligible(against: gate))
        XCTAssertFalse(gate.isEligible(contextA.makeSubmissionToken(sceneRevision: 1, submissionID: 1)))

        // 2. Rebind already occurred BEFORE copyFrame -> must not even invoke copy!
        var copyInvoked = false
        let outcomeBefore = capture.executeValidatedCopy(into: &frame, gate: gate) { _, _ in
            copyInvoked = true
            return true
        }
        XCTAssertEqual(outcomeBefore, .invalidatedBeforeCopy)
        XCTAssertFalse(copyInvoked)
    }

    // MARK: - B4 Mandatory Layer Isolation (Logical Default & Physical CAMetalLayer)

    func testMandatoryCrossSessionLayerIsolatorRevokesOldLayerAndAppliesTargetClearColor() {
        let driver = TerminalLogicalLayerSwapDriver()
        let isolator = TerminalCrossSessionLayerIsolator(driver: driver)
        let events = OSAllocatedUnfairLock(initialState: [TerminalLayerIsolationEvent]())
        isolator.setObserver { event in events.withLock { $0.append(event) } }

        let initialLayerID = isolator.activeLayerID
        XCTAssertNotEqual(initialLayerID, 0)
        isolator.syncSessionWithoutSwap(101)
        XCTAssertTrue(isolator.isLayerEligible(layerID: initialLayerID, forSessionID: 101))

        // Switch 101 -> 202 with distinct blue background.
        let blue = TerminalLinearColor(r: 0.05, g: 0.1, b: 0.9, a: 1.0)
        let ev1 = isolator.isolateForSessionSwitch(from: 101, to: 202, clearColor: blue)
        XCTAssertEqual(ev1.revokedLayerID, initialLayerID)
        XCTAssertNotEqual(ev1.activeLayerID, initialLayerID)
        XCTAssertNotEqual(ev1.activeLayerID, 0)
        XCTAssertEqual(ev1.clearColor, blue)
        XCTAssertFalse(isolator.isLayerEligible(layerID: initialLayerID, forSessionID: 101))
        XCTAssertFalse(isolator.isLayerEligible(layerID: initialLayerID, forSessionID: 202))
        XCTAssertTrue(isolator.isLayerRevoked(initialLayerID))
        XCTAssertTrue(isolator.isLayerEligible(layerID: ev1.activeLayerID, forSessionID: 202))
        XCTAssertEqual(driver.activeLayer?.displayedClearColor, blue)
        XCTAssertEqual(driver.revokedLayers.last?.isDisplayEligible, false)

        // Gate + isolator combined eligibility check rejects old layer even if session matches.
        let gate = TerminalSurfaceSessionGate(
            initial: TerminalSurfaceGenerationTuple(sessionID: 202, surfaceGeneration: 2, deviceGeneration: 1, bindingGeneration: 2)
        )
        let ctx = TerminalCapturedFrameContext(sourceID: 202, bindingGeneration: 2, surfaceGeneration: 2, deviceGeneration: 1)
        XCTAssertFalse(ctx.isStillEligible(against: gate, isolator: isolator, layerID: initialLayerID))
        XCTAssertTrue(ctx.isStillEligible(against: gate, isolator: isolator, layerID: ev1.activeLayerID))

        // Unbind 202 -> 0 detaches layer cleanly.
        let ev2 = isolator.isolateForSessionSwitch(from: 202, to: 0, clearColor: .black)
        XCTAssertEqual(ev2.revokedLayerID, ev1.activeLayerID)
        XCTAssertEqual(ev2.activeLayerID, 0)
        XCTAssertTrue(isolator.isLayerRevoked(ev1.activeLayerID))
        XCTAssertEqual(events.withLock { $0.count }, 2)
    }

    #if canImport(QuartzCore) && canImport(Metal)
    private final class ProbedLayer: CAMetalLayer {
        var onParentRead: (() -> Void)?
        override var superlayer: CALayer? {
            onParentRead?()
            return super.superlayer
        }
    }

    func testLayerSwapAllowsDriverReadsDuringParentLookup() throws {
        let container = CALayer()
        let old = ProbedLayer()
        // The container becomes known only after driver initialization.
        let driver = TerminalMetalLayerSwapDriver(initialLayer: old)
        container.addSublayer(old)
        let oldID = driver.activeLayerID
        let read = DispatchSemaphore(value: 0)
        old.onParentRead = { [weak old] in
            old?.onParentRead = nil
            Thread.detachNewThread {
                XCTAssertEqual(driver.activeLayerID, oldID)
                read.signal()
            }
            XCTAssertEqual(read.wait(timeout: .now() + 3), .success, "parent lookup blocks driver reads")
        }
        let swap = driver.swapToFreshLayer(forSessionID: 2, clearColor: .black)
        XCTAssertNil(old.onParentRead)
        XCTAssertNil(old.superlayer)
        XCTAssertEqual(swap.revokedLayerID, oldID)
        XCTAssertTrue(try XCTUnwrap(driver.currentMetalLayer).superlayer === container)
        _ = driver.detachActiveLayerForUnbind()
        _ = driver.swapToFreshLayer(forSessionID: 3, clearColor: .black)
        XCTAssertTrue(try XCTUnwrap(driver.currentMetalLayer).superlayer === container)
    }

    func testPhysicalCAMetalLayerSwapDriverDetachesHidesOldLayerAndInstallsFreshClearLayer() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let container = CALayer()
        container.frame = CGRect(x: 0, y: 0, width: 320, height: 180)

        let layerA = CAMetalLayer()
        layerA.device = device
        layerA.pixelFormat = MetalPipelineSet.preferredColorPixelFormat
        layerA.contentsScale = 2.0
        layerA.frame = container.bounds
        layerA.drawableSize = CGSize(width: 640, height: 360)
        layerA.framebufferOnly = true
        layerA.presentsWithTransaction = false
        layerA.allowsNextDrawableTimeout = true
        container.addSublayer(layerA)

        let swaps = OSAllocatedUnfairLock(initialState: [(old: ObjectIdentifier?, new: ObjectIdentifier?, session: UInt64)]())
        let driver = TerminalMetalLayerSwapDriver(
            initialLayer: layerA,
            containerLayer: container,
            onLayerReplaced: { oldBox, newBox, newSession in
                swaps.withLock {
                    $0.append((oldBox.map { ObjectIdentifier($0.layer) }, newBox.map { ObjectIdentifier($0.layer) }, newSession))
                }
            }
        )
        let isolator = TerminalCrossSessionLayerIsolator(driver: driver)
        isolator.syncSessionWithoutSwap(1)
        XCTAssertTrue(driver.isMetalLayerEligible(layerA))

        // Cross-session switch 1 -> 2: layerA MUST be immediately hidden, opacity 0, detached, ineligible!
        let targetBlue = TerminalLinearColor(r: 0.0, g: 0.0, b: 1.0, a: 1.0)
        _ = isolator.isolateForSessionSwitch(from: 1, to: 2, clearColor: targetBlue)

        XCTAssertTrue(layerA.isHidden, "Old CAMetalLayer must immediately become hidden")
        XCTAssertEqual(layerA.opacity, 0, accuracy: 0.0001)
        XCTAssertNil(layerA.superlayer, "Old CAMetalLayer must be detached from superlayer immediately")
        XCTAssertFalse(driver.isMetalLayerEligible(layerA))

        let layerB = try XCTUnwrap(driver.currentMetalLayer)
        XCTAssertFalse(layerB === layerA, "Fresh isolated CAMetalLayer must be created on cross-session switch")
        XCTAssertTrue(layerB.superlayer === container)
        XCTAssertFalse(layerB.isHidden)
        XCTAssertEqual(layerB.opacity, 1.0, accuracy: 0.0001)
        XCTAssertEqual(layerB.drawableSize, CGSize(width: 640, height: 360))
        XCTAssertEqual(layerB.contentsScale, 2.0, accuracy: 0.001)
        XCTAssertTrue(layerB.allowsNextDrawableTimeout, "Fresh isolated CAMetalLayer must preserve allowsNextDrawableTimeout")
        XCTAssertTrue(driver.isMetalLayerEligible(layerB))
        XCTAssertNil(driver.currentEligibleLayer(forSessionID: 1, isolator: isolator))
        let eligibleB = try XCTUnwrap(driver.currentEligibleLayer(forSessionID: 2, isolator: isolator))
        XCTAssertTrue(eligibleB.layer === layerB)

        // Verify fresh layer's CoreAnimation background color matches target session B's blue clear color!
        let bgComponents = try XCTUnwrap(layerB.backgroundColor?.components)
        XCTAssertGreaterThanOrEqual(bgComponents.count, 3)
        XCTAssertLessThan(bgComponents[0], 0.05)
        XCTAssertLessThan(bgComponents[1], 0.05)
        XCTAssertGreaterThan(bgComponents[2], 0.95)

        // Unbind 2 -> 0 detaches layerB; subsequent bind 0 -> 3 preserves template geometry & scale!
        _ = isolator.isolateForSessionSwitch(from: 2, to: 0, clearColor: .black)
        XCTAssertNil(layerB.superlayer)
        XCTAssertTrue(layerB.isHidden)
        XCTAssertNil(driver.currentMetalLayer)

        let targetRed = TerminalLinearColor(r: 1.0, g: 0.0, b: 0.0, a: 1.0)
        _ = isolator.isolateForSessionSwitch(from: 0, to: 3, clearColor: targetRed)
        let layerC = try XCTUnwrap(driver.currentMetalLayer)
        XCTAssertTrue(layerC.superlayer === container)
        XCTAssertEqual(layerC.drawableSize, CGSize(width: 640, height: 360))
        XCTAssertEqual(layerC.contentsScale, 2.0, accuracy: 0.001)
        let redComps = try XCTUnwrap(layerC.backgroundColor?.components)
        XCTAssertGreaterThan(redComps[0], 0.95)
        XCTAssertLessThan(redComps[2], 0.05)
        XCTAssertEqual(swaps.withLock { $0.count }, 3)

        // Verify TerminalIsolatedMetalLayerDrawableSource acquires drawables strictly from the fresh active layer
        // with independent per-layer in-flight slots (old detached layer slots cannot starve fresh session).
        let drawableSource = TerminalIsolatedMetalLayerDrawableSource(
            swapDriver: driver, isolator: isolator,
            configuration: TerminalMetalLayerConfiguration(maximumDrawableCount: 2)
        )
        let firstAcq = drawableSource.acquireDrawableIfAvailable()
        guard case .acquired(.metalDrawable(let boxC)) = firstAcq else {
            return XCTFail("Expected acquired drawable from active layerC, got \(firstAcq)")
        }
        XCTAssertTrue(boxC.drawable.layer === layerC)
        XCTAssertEqual(drawableSource.inFlightDrawableCount, 1)

        // Cross-session switch 3 -> 4 swaps to fresh layerD whose inFlightDrawableCount starts at 0!
        _ = isolator.isolateForSessionSwitch(from: 3, to: 4, clearColor: targetBlue)
        let layerD = try XCTUnwrap(driver.currentMetalLayer)
        XCTAssertEqual(drawableSource.inFlightDrawableCount, 0, "Fresh layerD must not be starved by detached layerC")
        let nextAcq = drawableSource.acquireDrawableIfAvailable()
        guard case .acquired(.metalDrawable(let boxD)) = nextAcq else {
            return XCTFail("Expected acquired drawable from fresh layerD, got \(nextAcq)")
        }
        XCTAssertTrue(boxD.drawable.layer === layerD)
        drawableSource.releaseDrawableSlot(forLayerID: driver.layerID(for: layerC))
        drawableSource.releaseDrawableSlot(forLayerID: driver.layerID(for: layerD))
        XCTAssertEqual(drawableSource.inFlightDrawableCount, 0)
    }
    #endif
}
