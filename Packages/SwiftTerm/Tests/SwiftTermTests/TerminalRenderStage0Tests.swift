import XCTest
import os
#if canImport(Metal)
import Metal
#endif
@testable import SwiftTerm

final class TerminalRenderStage0Tests: XCTestCase {
    func testGPUShaderABIStridesMatchShadersMetal() {
        XCTAssertEqual(MemoryLayout<TerminalGPURowTransform>.stride, TerminalGPURowTransform.expectedStride)
        XCTAssertEqual(MemoryLayout<TerminalGPUGlyphVertex>.stride, TerminalGPUGlyphVertex.expectedStride)
        XCTAssertEqual(MemoryLayout<TerminalGPUColorVertex>.stride, TerminalGPUColorVertex.expectedStride)
        XCTAssertEqual(MemoryLayout<TerminalGPUTextCell>.stride, TerminalGPUTextCell.expectedStride)
        XCTAssertEqual(MemoryLayout<TerminalGPUColorCell>.stride, TerminalGPUColorCell.expectedStride)
    }

    func testInvalidationCoalescesAndWakesOnlyOnEmptyToNonEmptyTransition() {
        let wakeCounter = OSAllocatedUnfairLock(initialState: 0)
        let invalidation = TerminalRenderInvalidation {
            wakeCounter.withLock { $0 += 1 }
        }

        // Multiple rapid invalidations coalesce into one wakeup until drained.
        invalidation.invalidate(.content)
        invalidation.invalidate(.presentation)
        invalidation.invalidate(.blink)
        XCTAssertEqual(wakeCounter.withLock { $0 }, 1)
        XCTAssertTrue(invalidation.hasPending)

        // Draining before processing clears pending; new invalidations during processing trigger fresh wake.
        let drained = invalidation.takePending()
        XCTAssertEqual(drained, [.content, .presentation, .blink])
        XCTAssertFalse(invalidation.hasPending)

        invalidation.invalidate(.retry)
        XCTAssertEqual(wakeCounter.withLock { $0 }, 2)
        XCTAssertEqual(invalidation.takePending(), [.retry])
    }

    func testRenderBindingUnbindIsIdempotentAndSourceBindRequestsInitialFrame() {
        let guardState = TerminalStateGuard()
        let source = TerminalRenderSource(state: guardState)
        let invalidation = TerminalRenderInvalidation()

        let binding = source.bind(to: invalidation)
        XCTAssertTrue(binding.isBound)
        XCTAssertEqual(binding.sourceID, source.sourceID)
        XCTAssertEqual(invalidation.takePending(), [.content])

        let genBefore = invalidation.currentGeneration
        binding.unbind()
        XCTAssertFalse(binding.isBound)
        XCTAssertEqual(invalidation.currentGeneration, genBefore + 1)

        // Second unbind must be a no-op (idempotent).
        binding.unbind()
        XCTAssertEqual(invalidation.currentGeneration, genBefore + 1)

        // Distinct guards always receive strictly monotonic ABA-free sourceIDs.
        let otherGuard = TerminalStateGuard()
        XCTAssertNotEqual(source.sourceID, TerminalRenderSource(state: otherGuard).sourceID)
    }

    func testTransformFastPathUpdatesRowsCursorAndPresentedSnapshotWithoutReshaping() throws {
        let model = FakeTerminalRowModel()
        let presentation = TerminalRenderFixtureBuilder.makePresentation(cols: 20, rows: 4, scale: 2.0)
        let frame = TerminalRenderFixtureBuilder.makeFrame(lines: ["row0", "row1"], cols: 20, rows: 4)
        let scene1 = model.buildScene(
            frame: frame,
            presentation: presentation,
            sessionID: 1,
            bindingGeneration: 1,
            sceneRevision: 1
        )
        let shapedBefore = model.metrics.shapedRows
        let nextTransform = TerminalTransformPresentation(
            transformRevision: 2,
            drawableSize: presentation.transform.drawableSize,
            subrowOffset: 6.0,
            contentInsets: .zero
        )
        let scene2 = model.updateTransform(for: scene1, transform: nextTransform, sceneRevision: 2)
        XCTAssertEqual(model.metrics.shapedRows, shapedBefore, "Transform-only update must not re-shape rows")
        XCTAssertEqual(scene2.rows[0].rowOriginYPixels - scene1.rows[0].rowOriginYPixels, 12.0, accuracy: 0.01)
        let c1 = try XCTUnwrap(scene1.cursor)
        let c2 = try XCTUnwrap(scene2.cursor)
        XCTAssertEqual(c2.cursorRectPoints.y, c1.cursorRectPoints.y - 6.0, accuracy: 0.01)
        XCTAssertEqual(c2.quads[0].y0 - c1.quads[0].y0, 12.0, accuracy: 0.01)
        XCTAssertEqual(
            scene2.presentedSnapshot.visibleLines[0].lineRect.y,
            scene1.presentedSnapshot.visibleLines[0].lineRect.y - 6.0,
            accuracy: 0.01
        )
        // Hit-testing at y = 12pt with subrowOffset = 6pt hits row 1 (row0 spans [-6, 10), row1 spans [10, 26)).
        let hit = try XCTUnwrap(scene2.presentedSnapshot.hitTest(point: TerminalPoint(x: 4.0, y: 12.0)))
        XCTAssertEqual(hit.viewportRow, 1)
    }

    func testLayoutGridComputationIsDeterministicAndMonotonic() {
        let metrics = TerminalCellMetrics(widthPoints: 8.5, heightPoints: 17.0, scale: 2.0, baselinePoints: 4.0)
        var previousCols = 0
        var previousRows = 0
        for width in stride(from: 64, through: 2048, by: 7) {
            let size = TerminalPixelSize(width: width, height: width)
            let first = TerminalLayoutSnapshot.computeGridDimensions(drawableSize: size, scale: 2.0, cellMetrics: metrics)
            let second = TerminalLayoutSnapshot.computeGridDimensions(drawableSize: size, scale: 2.0, cellMetrics: metrics)
            XCTAssertEqual(first.columns, second.columns)
            XCTAssertEqual(first.rows, second.rows)
            XCTAssertGreaterThanOrEqual(first.columns, previousCols, "Monotonic width increase must never shrink columns")
            XCTAssertGreaterThanOrEqual(first.rows, previousRows, "Monotonic height increase must never shrink rows")
            previousCols = first.columns
            previousRows = first.rows
        }
    }

    func testPresentedSnapshotHitTestWideCharsSoftWrapAndAnchoredSelection() throws {
        let presentation = TerminalRenderFixtureBuilder.makePresentation(cols: 20, rows: 4, scale: 2.0)
        let frame = TerminalRenderFixtureBuilder.makeFrame(
            lines: ["你好AB", "wrapped-tail"],
            cols: 20,
            rows: 4,
            firstLineAbsoluteIndex: 5,
            scrollTopLine: 5,
            scrollBottomLine: 5,
            selection: TerminalSelectionRange(startRow: 5, startCol: 0, endRow: 5, endCol: 5),
            updateHint: TerminalFrameUpdateHint(
                contentRevision: 3,
                bufferGeneration: 7,
                historyTrimmedLines: 100
            )
        )
        var wrappedFrame = frame
        wrappedFrame.lines[1].isWrapped = true
        let scene = TerminalRenderFixtureBuilder.makeScene(frame: wrappedFrame, presentation: presentation)
        let snapshot = scene.presentedSnapshot

        // Soft-wrapped lines concatenate without inserting a hard newline.
        XCTAssertEqual(snapshot.visibleText(), "你好ABwrapped-tail")
        XCTAssertEqual(snapshot.selectedTextInVisibleLines(), "你好A")

        // Hit-testing the trailing column (col 1) of wide char '你' snaps to starting col 0 with span 2.
        let hitWide = try XCTUnwrap(snapshot.hitTest(point: TerminalPoint(x: 12.0, y: 8.0)))
        XCTAssertEqual(hitWide.column, 0)
        XCTAssertEqual(hitWide.historyRow, 105)
        XCTAssertEqual(hitWide.bufferGeneration, 7)

        // Hit-testing 'B' at col 5 (cols 0-1 '你', 2-3 '好', 4 'A', 5 'B').
        let hitB = try XCTUnwrap(snapshot.hitTest(point: TerminalPoint(x: 44.0, y: 8.0)))
        XCTAssertEqual(hitB.column, 5)

        // Reverse drag normalizes endpoints and preserves bufferGeneration + history rows.
        let anchored = snapshot.makeAnchoredSelectionRequest(from: hitB, to: hitWide)
        XCTAssertEqual(anchored.bufferGeneration, 7)
        XCTAssertEqual(anchored.historyTrimBaseline, 100)
        XCTAssertEqual(anchored.startHistoryRow, 105)
        XCTAssertEqual(anchored.startCol, 0)
        XCTAssertEqual(anchored.endHistoryRow, 105)
        XCTAssertEqual(anchored.endCol, 6)
    }

    func testAllTenContractSignpostsAreDefined() {
        let names = Set(TerminalRenderSignpost.allCases.map(\.rawValue))
        XCTAssertEqual(names, [
            "ParseSlice",
            "ViewportLockWait",
            "FrameCopy",
            "RowShape",
            "PrepareTextures",
            "MetalEncode",
            "GPUComplete",
            "Presented",
            "SurfaceResume",
            "ResizeReflow"
        ])
    }

    func testFakeGPUBackendFaultInjectionAndDeferredCallbacks() throws {
        let clock = TestTerminalRenderClock()
        let backend = FakeTerminalGPUBackend(clock: clock, maxInFlightFrames: 1)
        backend.autoCompleteSubmissions = false
        let scene = TerminalRenderFixtureBuilder.makeScene(revision: 11, sessionID: 42, bindingGeneration: 3)
        let target = TerminalGPURenderTarget.headless(drawableID: 1, size: scene.layout.drawableSize)
        let token = TerminalSubmissionToken(
            sessionID: 42,
            surfaceGeneration: 1,
            deviceGeneration: backend.deviceGeneration,
            bindingGeneration: 3,
            sceneRevision: 11,
            submissionID: 1
        )
        let correlation = TerminalPresentationCorrelation(sceneRevision: 11, bindingGeneration: 3)

        let completed = OSAllocatedUnfairLock(initialState: false)
        let presentedTime = OSAllocatedUnfairLock(initialState: CFTimeInterval(0))
        let first = backend.submit(
            scene: scene,
            cursorBlinkOn: true,
            token: token,
            correlation: correlation,
            target: target,
            onComplete: { event in completed.withLock { $0 = event.succeeded } },
            onPresented: { event in presentedTime.withLock { $0 = event.presentedTime } }
        )
        XCTAssertEqual(first, .submitted(token: token))
        XCTAssertEqual(backend.inFlightCount, 1)

        // Second submission while maxInFlightFrames == 1 must skip without blocking.
        let second = backend.submit(
            scene: scene,
            cursorBlinkOn: true,
            token: token,
            correlation: correlation,
            target: target,
            onComplete: { _ in },
            onPresented: { _ in }
        )
        XCTAssertEqual(second, .skipped(reason: .inFlightLimitReached))

        XCTAssertTrue(backend.finishSubmission(submissionID: 1, succeeded: true, presentedTime: 12.345))
        XCTAssertEqual(backend.inFlightCount, 0)
        XCTAssertTrue(completed.withLock { $0 })
        XCTAssertEqual(presentedTime.withLock { $0 }, 12.345, accuracy: 1e-6)

        // Device invalidation advances deviceGeneration.
        let newGen = backend.invalidateDeviceResources()
        XCTAssertEqual(newGen, 2)
    }

    #if canImport(Metal)
    func testGlyphAtlasPreservesInFlightTextureOnResetAndGrowAllocationFailure() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable in test environment")
        }
        let failAllocations = OSAllocatedUnfairLock(initialState: false)
        let atlas = try XCTUnwrap(
            GlyphAtlas(
                device: device,
                size: 256,
                maxSize: 512,
                format: .grayscale,
                textureAllocator: { dev, size, fmt in
                    if failAllocations.withLock({ $0 }) {
                        return nil
                    }
                    return GlyphAtlas.makeTexture(device: dev, size: size, format: fmt)
                }
            )
        )

        // Fill initial 256x256 atlas and write distinctive texels into the first region.
        let region1 = try XCTUnwrap(atlas.ensureRegion(width: 120, height: 120))
        let markerPixels = Array(repeating: UInt8(0xAB), count: 120 * 120 * 4)
        atlas.write(region: region1, pixels: markerPixels, width: 120, height: 120)
        _ = try XCTUnwrap(atlas.ensureRegion(width: 120, height: 120))
        _ = try XCTUnwrap(atlas.ensureRegion(width: 120, height: 120))
        _ = try XCTUnwrap(atlas.ensureRegion(width: 120, height: 120))

        let textureBeforeGrowFailure = atlas.texture
        let genBeforeGrowFailure = atlas.generation
        let sizeBeforeGrowFailure = atlas.size

        // 1. Growth allocation failure must NOT reset or mutate texture/generation/size.
        failAllocations.withLock { $0 = true }
        let growOutcome = atlas.ensureRegionResult(width: 120, height: 120)
        XCTAssertEqual(growOutcome, .allocationFailed)
        XCTAssertTrue(atlas.texture === textureBeforeGrowFailure)
        XCTAssertEqual(atlas.generation, genBeforeGrowFailure)
        XCTAssertEqual(atlas.size, sizeBeforeGrowFailure)
        XCTAssertFalse(atlas.didReset)

        // Verify original texels remain completely intact (never overwritten while GPU may read).
        var readback: UInt8 = 0
        textureBeforeGrowFailure.getBytes(
            &readback,
            bytesPerRow: 256,
            from: MTLRegionMake2D(region1.x, region1.y, 1, 1),
            mipmapLevel: 0
        )
        XCTAssertEqual(readback, 0xAB)

        // 2. Allow growth to maxSize (512), fill it up, then inject reset allocation failure.
        failAllocations.withLock { $0 = false }
        let grown = atlas.ensureRegionResult(width: 240, height: 240)
        guard case .allocated(_, let grewGenChanged, let grewReset) = grown else {
            return XCTFail("Expected growth allocation to succeed, got \(grown)")
        }
        XCTAssertTrue(grewGenChanged)
        XCTAssertFalse(grewReset)
        XCTAssertEqual(atlas.size, 512)

        // Fill remaining 512x512 capacity.
        while case .allocated = atlas.ensureRegionResult(width: 120, height: 120, allowReset: false) {}

        let textureBeforeResetFailure = atlas.texture
        let genBeforeResetFailure = atlas.generation
        failAllocations.withLock { $0 = true }
        let resetFailOutcome = atlas.ensureRegionResult(width: 120, height: 120, allowReset: true)
        XCTAssertEqual(resetFailOutcome, .allocationFailed)
        XCTAssertTrue(atlas.texture === textureBeforeResetFailure, "Failed reset must preserve prior texture identity")
        XCTAssertEqual(atlas.generation, genBeforeResetFailure, "Failed reset must preserve generation")
        XCTAssertFalse(atlas.didReset)
    }

    func testGlyphAtlasSingleFrameOverflowTerminatesDeterministicallyWithoutResetLivelock() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable in test environment")
        }
        let atlas = try XCTUnwrap(
            GlyphAtlas(device: device, size: 256, maxSize: 256, format: .grayscale, maxResetsPerPass: 1)
        )
        atlas.beginPass()

        // Fill 256x256 with 4 x (120x120) glyphs.
        for _ in 0..<4 {
            guard case .allocated(_, _, false) = atlas.ensureRegionResult(width: 120, height: 120) else {
                return XCTFail("Initial 4 glyphs should fit in 256x256")
            }
        }
        let genBeforeFirstReset = atlas.generation
        let textureBeforeFirstReset = atlas.texture

        // 5th glyph triggers the single allowed reset for this pass, allocating a brand-new texture.
        guard case .allocated(_, true, true) = atlas.ensureRegionResult(width: 120, height: 120) else {
            return XCTFail("First overflow in a pass should reset into a fresh texture")
        }
        XCTAssertEqual(atlas.generation, genBeforeFirstReset + 1)
        XCTAssertFalse(atlas.texture === textureBeforeFirstReset, "Successful reset must swap to a brand-new MTLTexture")
        XCTAssertEqual(atlas.resetsInCurrentPass, 1)

        // Fill the remaining 3 slots in the fresh texture.
        for _ in 0..<3 {
            guard case .allocated(_, false, false) = atlas.ensureRegionResult(width: 120, height: 120) else {
                return XCTFail("Remaining 3 glyphs should fit in fresh texture")
            }
        }

        // Next glyph in the SAME pass MUST NOT reset again (prevents reset-rebuild-reset livelock).
        let genAfterReset = atlas.generation
        let overflowOutcome = atlas.ensureRegionResult(width: 120, height: 120)
        XCTAssertEqual(overflowOutcome, .frameCapacityExhausted)
        XCTAssertEqual(atlas.generation, genAfterReset)
        XCTAssertEqual(atlas.resetsInCurrentPass, 1)

        // Starting a new pass re-enables reset budget.
        atlas.beginPass()
        XCTAssertEqual(atlas.resetsInCurrentPass, 0)
        guard case .allocated(_, true, true) = atlas.ensureRegionResult(width: 120, height: 120) else {
            return XCTFail("New pass should permit reset again")
        }
    }
    #endif
}
