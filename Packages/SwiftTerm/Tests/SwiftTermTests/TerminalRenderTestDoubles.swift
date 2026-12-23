import Foundation
import os
@testable import SwiftTerm

/// Thread-safe injectable monotonic clock for deterministic idle-pause (499/500/501 ms),
/// cursor blink (500 ms), and destructive-erase coalescing tests.
final class TestTerminalRenderClock: TerminalRenderClock {
    private let current: OSAllocatedUnfairLock<(instant: ContinuousClock.Instant, media: CFTimeInterval)>

    init(initial: ContinuousClock.Instant = .now, initialMediaTime: CFTimeInterval = 0.0) {
        self.current = OSAllocatedUnfairLock(initialState: (initial, initialMediaTime))
    }

    var now: ContinuousClock.Instant {
        current.withLock { $0.instant }
    }

    var mediaTime: CFTimeInterval {
        current.withLock { $0.media }
    }

    @discardableResult
    func advance(by duration: Duration) -> ContinuousClock.Instant {
        let deltaSec = Double(TerminalTimingRingBuffer.nanoseconds(from: duration)) / 1_000_000_000.0
        return current.withLock { state in
            state.instant = state.instant.advanced(by: duration)
            state.media += deltaSec
            return state.instant
        }
    }

    func set(_ instant: ContinuousClock.Instant) {
        current.withLock { state in
            let deltaSec = Double(TerminalTimingRingBuffer.nanoseconds(from: state.instant.duration(to: instant))) / 1_000_000_000.0
            state.instant = instant
            if deltaSec > 0 { state.media += deltaSec }
        }
    }

    func setMediaTime(_ time: CFTimeInterval) {
        current.withLock { $0.media = time }
    }
}

/// Injectable `TerminalDisplayCadenceClocking` test double recording every pause/resume,
/// frame-rate range update, and invalidation call (NO drawables).
final class FakeTerminalDisplayCadenceClock: TerminalDisplayCadenceClocking, @unchecked Sendable {
    private(set) var pauseHistory: [Bool] = []
    private(set) var frameRateHistory: [TerminalFrameRateTarget] = []
    private(set) var invalidateCount = 0
    private(set) var tickCount = 0
    private(set) var attachCount = 0

    var isPaused: Bool = true {
        didSet { if isPaused != oldValue { pauseHistory.append(isPaused) } }
    }

    var preferredFrameRateRange: TerminalFrameRateTarget = .paused {
        didSet { if preferredFrameRateRange != oldValue { frameRateHistory.append(preferredFrameRateRange) } }
    }

    var onTick: ((TerminalDisplayCadenceTick) -> Void)?

    func attach(to runLoop: RunLoop) { _ = runLoop; attachCount += 1 }
    func detach(from runLoop: RunLoop) { _ = runLoop; isPaused = true }
    func invalidate() { invalidateCount += 1; isPaused = true; onTick = nil }

    @discardableResult
    func deliverTick(timestamp: CFTimeInterval, frameDuration: CFTimeInterval = 1.0 / 120.0) -> Bool {
        guard !isPaused else { return false }
        tickCount += 1
        onTick?(TerminalDisplayCadenceTick(timestamp: timestamp, targetTimestamp: timestamp + frameDuration, duration: frameDuration, tickIndex: UInt64(tickCount)))
        return true
    }
}

/// Injectable `TerminalDrawableProviding` test double simulating `CAMetalLayer.nextDrawable()` with
/// configurable `maximumDrawableCount`, `drawableSize`, and `nil` (`unavailable`) fault injection.
final class FakeTerminalDrawableSource: TerminalDrawableProviding, @unchecked Sendable {
    private struct State: Sendable {
        var size: TerminalPixelSize
        var maxDrawables: Int
        var inFlight: Int = 0
        var nextDrawableID: UInt64 = 0
        var acquireCalls: Int = 0
        var releaseCalls: Int = 0
        var nextUnavailableCount: Int = 0
    }

    private let state: OSAllocatedUnfairLock<State>

    init(size: TerminalPixelSize = TerminalLayoutSnapshot.default.drawableSize, maximumDrawableCount: Int = 3) {
        self.state = OSAllocatedUnfairLock(initialState: State(size: size, maxDrawables: max(1, maximumDrawableCount)))
    }

    var maximumDrawableCount: Int { state.withLock { $0.maxDrawables } }
    var inFlightDrawableCount: Int { state.withLock { $0.inFlight } }
    var drawablePixelSize: TerminalPixelSize { state.withLock { $0.size } }
    var acquireCallCount: Int { state.withLock { $0.acquireCalls } }
    var releaseCallCount: Int { state.withLock { $0.releaseCalls } }

    func setSize(_ size: TerminalPixelSize) { state.withLock { $0.size = size } }
    func injectUnavailable(count: Int) { state.withLock { $0.nextUnavailableCount = max(0, count) } }

    func acquireDrawableIfAvailable() -> TerminalDrawableAcquireResult {
        state.withLock { s in
            s.acquireCalls += 1
            guard !s.size.isEmpty else { return .drawableSizeZero }
            guard s.inFlight < s.maxDrawables else { return .inFlightDrawablesFull }
            if s.nextUnavailableCount > 0 {
                s.nextUnavailableCount -= 1
                return .unavailable
            }
            s.inFlight += 1
            s.nextDrawableID &+= 1
            return .acquired(.headless(drawableID: s.nextDrawableID, size: s.size))
        }
    }

    func releaseDrawableSlot() {
        state.withLock { s in
            s.releaseCalls += 1
            s.inFlight = max(0, s.inFlight - 1)
        }
    }
}

/// Injectable `TerminalGPUBackend` test double with deterministic fault-injection knobs:
/// - in-flight limit saturation
/// - resource allocation failure / frame capacity exhaustion / fatal shader error
/// - command buffer creation failure & asynchronous GPU command buffer error
/// - controlled `presentedTime` (including `0` for dropped frames)
/// - deferred / out-of-order completion & presentation callbacks for cross-session isolation tests
/// - device invalidation
final class FakeTerminalGPUBackend: TerminalGPUBackend {
    struct RecordedSubmission: Sendable {
        let token: TerminalSubmissionToken
        let correlation: TerminalPresentationCorrelation
        let sceneRevision: UInt64
        let sessionID: UInt64
        let cursorBlinkOn: Bool
        let target: TerminalGPURenderTarget
    }

    private struct PendingCallbacks {
        let submission: RecordedSubmission
        let onComplete: @Sendable (TerminalGPUCompletionEvent) -> Void
        let onPresented: @Sendable (TerminalGPUPresentedEvent) -> Void
        let onNonScreenComplete: @Sendable (TerminalGPUNonScreenCompletionEvent) -> Void
    }

    private let clock: any TerminalRenderClock
    private(set) var deviceGeneration: UInt64 = 1
    private(set) var inFlightCount: Int = 0
    var maxInFlightFrames: Int
    var glyphAtlasBytes: Int = 1024 * 1024
    var imageTextureBytes: Int = 0
    var atlasGeneration: UInt64 = 1

    // Fault-injection knobs
    var nextPrepareFailure: TerminalResourcePrepareResult?
    var nextSubmitOutcomeOverride: TerminalGPUSubmissionOutcome?
    var autoCompleteSubmissions = true
    var failAsyncCommandBuffer = false
    var asyncCommandBufferErrorDescription = "Injected GPU command buffer failure"
    /// Value stamped on `TerminalGPUPresentedEvent.presentedTime` (`0` simulates a dropped drawable).
    var nextPresentedTime: CFTimeInterval = 1.0
    var presentedTimeStep: CFTimeInterval = 1.0 / 120.0

    // Call history
    private(set) var prepareCalls: [UInt64] = []
    private(set) var submissions: [RecordedSubmission] = []
    private(set) var invalidatedSessionIDs: [UInt64] = []
    private(set) var offscreenCaptureRevisions: [UInt64] = []
    private var pendingBySubmissionID: [UInt64: PendingCallbacks] = [:]
    private var awaitingReceiptBySubmissionID: [UInt64: PendingCallbacks] = [:]

    init(
        clock: any TerminalRenderClock = TestTerminalRenderClock(),
        maxInFlightFrames: Int = 3
    ) {
        self.clock = clock
        self.maxInFlightFrames = max(1, maxInFlightFrames)
    }

    func prepareResources(for scene: TerminalRenderScene) -> TerminalResourcePrepareResult {
        prepareCalls.append(scene.revision)
        if let injected = nextPrepareFailure {
            return injected
        }
        return .ready(
            atlasGeneration: atlasGeneration,
            glyphAtlasBytes: glyphAtlasBytes,
            imageTextureBytes: imageTextureBytes
        )
    }

    func submit(
        scene: TerminalRenderScene,
        cursorBlinkOn: Bool,
        token: TerminalSubmissionToken,
        correlation: TerminalPresentationCorrelation,
        target: TerminalGPURenderTarget,
        onComplete: @escaping @Sendable (TerminalGPUCompletionEvent) -> Void,
        onPresented: @escaping @Sendable (TerminalGPUPresentedEvent) -> Void
    ) -> TerminalGPUSubmissionOutcome {
        submit(
            scene: scene, cursorBlinkOn: cursorBlinkOn, token: token, correlation: correlation,
            target: target, onComplete: onComplete, onPresented: onPresented, onNonScreenComplete: { _ in }
        )
    }

    func submit(
        scene: TerminalRenderScene,
        cursorBlinkOn: Bool,
        token: TerminalSubmissionToken,
        correlation: TerminalPresentationCorrelation,
        target: TerminalGPURenderTarget,
        onComplete: @escaping @Sendable (TerminalGPUCompletionEvent) -> Void,
        onPresented: @escaping @Sendable (TerminalGPUPresentedEvent) -> Void,
        onNonScreenComplete: @escaping @Sendable (TerminalGPUNonScreenCompletionEvent) -> Void
    ) -> TerminalGPUSubmissionOutcome {
        if let override = nextSubmitOutcomeOverride {
            return override
        }
        guard !target.pixelSize.isEmpty else {
            return .skipped(reason: .drawableSizeZero)
        }
        guard inFlightCount < maxInFlightFrames else {
            return .skipped(reason: .inFlightLimitReached)
        }

        inFlightCount += 1
        var stampedCorrelation = correlation
        stampedCorrelation.submissionID = token.submissionID
        stampedCorrelation.sourceID = token.sessionID
        stampedCorrelation.submittedTime = clock.now
        stampedCorrelation.submittedMediaTime = clock.mediaTime
        let recorded = RecordedSubmission(
            token: token,
            correlation: stampedCorrelation,
            sceneRevision: scene.revision,
            sessionID: scene.sessionID,
            cursorBlinkOn: cursorBlinkOn,
            target: target
        )
        submissions.append(recorded)
        pendingBySubmissionID[token.submissionID] = PendingCallbacks(
            submission: recorded,
            onComplete: onComplete,
            onPresented: onPresented,
            onNonScreenComplete: onNonScreenComplete
        )

        if autoCompleteSubmissions {
            let succeeded = !failAsyncCommandBuffer
            let presentedTime = succeeded ? nextPresentedTime : 0
            if succeeded && nextPresentedTime > 0 {
                nextPresentedTime += presentedTimeStep
            }
            finishSubmission(
                submissionID: token.submissionID,
                succeeded: succeeded,
                presentedTime: presentedTime
            )
        }
        return .submitted(token: token)
    }

    /// Manually completes a deferred submission (in any order) to test stale-generation callbacks,
    /// in-flight release wakeup, and cross-session visual isolation.
    @discardableResult
    func finishSubmission(
        submissionID: UInt64,
        succeeded: Bool = true,
        presentedTime: CFTimeInterval? = nil
    ) -> Bool {
        guard let pending = pendingBySubmissionID.removeValue(forKey: submissionID) else {
            return false
        }
        inFlightCount = max(0, inFlightCount - 1)
        let completedTime = clock.now
        pending.onComplete(
            TerminalGPUCompletionEvent(
                token: pending.submission.token,
                succeeded: succeeded,
                errorDescription: succeeded ? nil : asyncCommandBufferErrorDescription,
                submittedTime: pending.submission.correlation.submittedTime,
                completedTime: completedTime
            )
        )
        var corr = pending.submission.correlation
        corr.gpuCompletedTime = completedTime
        let resolvedPresentedTime = presentedTime ?? (succeeded ? nextPresentedTime : 0)
        corr.presentedTime = resolvedPresentedTime
        pending.onPresented(
            TerminalGPUPresentedEvent(
                token: pending.submission.token,
                presentedTime: resolvedPresentedTime,
                callbackInvokedTime: completedTime,
                correlation: corr
            )
        )
        return true
    }

    /// Completes a deferred submission as a non-screen target (simulator/headless/offscreen) WITHOUT
    /// emitting `TerminalGPUPresentedEvent` (B7).
    @discardableResult
    func finishNonScreenSubmission(
        submissionID: UInt64,
        kind: TerminalGPUNonScreenCompletionKind = .headless,
        succeeded: Bool = true
    ) -> Bool {
        guard let pending = pendingBySubmissionID.removeValue(forKey: submissionID) else {
            return false
        }
        inFlightCount = max(0, inFlightCount - 1)
        let completedTime = clock.now
        pending.onComplete(
            TerminalGPUCompletionEvent(
                token: pending.submission.token,
                succeeded: succeeded,
                errorDescription: succeeded ? nil : asyncCommandBufferErrorDescription,
                submittedTime: pending.submission.correlation.submittedTime,
                completedTime: completedTime,
                nonScreenKind: kind
            )
        )
        var corr = pending.submission.correlation
        corr.gpuCompletedTime = completedTime
        corr.presentedTime = 0
        corr.nonScreenCompletionKind = kind
        pending.onNonScreenComplete(
            TerminalGPUNonScreenCompletionEvent(
                kind: kind,
                token: pending.submission.token,
                succeeded: succeeded,
                errorDescription: succeeded ? nil : asyncCommandBufferErrorDescription,
                submittedTime: pending.submission.correlation.submittedTime,
                gpuCompletedTime: completedTime,
                correlation: corr
            )
        )
        return true
    }

    /// Fires only `onComplete`. The receipt stays missing (B6) unless `finishPresentationOnly` delivers it late.
    @discardableResult
    func finishCompletionOnly(submissionID: UInt64, succeeded: Bool = true) -> Bool {
        guard let pending = pendingBySubmissionID.removeValue(forKey: submissionID) else { return false }
        inFlightCount = max(0, inFlightCount - 1); awaitingReceiptBySubmissionID[submissionID] = pending
        pending.onComplete(TerminalGPUCompletionEvent(
            token: pending.submission.token, succeeded: succeeded,
            errorDescription: succeeded ? nil : asyncCommandBufferErrorDescription,
            submittedTime: pending.submission.correlation.submittedTime, completedTime: clock.now
        ))
        return true
    }

    /// Delivers the compositor receipt of a frame whose GPU work `finishCompletionOnly` already finished.
    @discardableResult
    func finishPresentationOnly(submissionID: UInt64, presentedTime: CFTimeInterval) -> Bool {
        guard let pending = awaitingReceiptBySubmissionID.removeValue(forKey: submissionID) else { return false }
        var corr = pending.submission.correlation; corr.presentedTime = presentedTime
        pending.onPresented(TerminalGPUPresentedEvent(token: pending.submission.token, presentedTime: presentedTime, callbackInvokedTime: clock.now, correlation: corr))
        return true
    }

    @discardableResult
    func invalidateDeviceResources() -> UInt64 {
        deviceGeneration &+= 1
        atlasGeneration &+= 1
        return deviceGeneration
    }

    func invalidateSessionResources(sessionID: UInt64) {
        invalidatedSessionIDs.append(sessionID)
    }

    func captureOffscreen(
        scene: TerminalRenderScene, cursorBlinkOn: Bool
    ) throws -> TerminalOffscreenCaptureResult {
        offscreenCaptureRevisions.append(scene.revision)
        let width = max(1, scene.layout.drawableSize.width)
        let height = max(1, scene.layout.drawableSize.height)
        let bytesPerRow = width * 4
        let r = UInt8(min(255, max(0, Int((scene.clearColor.r * 255).rounded()))))
        let g = UInt8(min(255, max(0, Int((scene.clearColor.g * 255).rounded()))))
        let b = UInt8(min(255, max(0, Int((scene.clearColor.b * 255).rounded()))))
        let a = UInt8(min(255, max(0, Int((scene.clearColor.a * 255).rounded()))))
        var pixels = Data(count: height * bytesPerRow)
        pixels.withUnsafeMutableBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            for i in stride(from: 0, to: height * bytesPerRow, by: 4) {
                ptr[i] = b; ptr[i + 1] = g; ptr[i + 2] = r; ptr[i + 3] = a
            }
        }
        return TerminalOffscreenCaptureResult(
            width: width, height: height, bytesPerRow: bytesPerRow, bgraPixels: pixels,
            sceneRevision: scene.revision, sessionID: scene.sessionID, bindingGeneration: scene.bindingGeneration
        )
    }
}

/// Deterministic `TerminalRowModeling` test double for Agent C's Surface/Scheduler tests.
final class FakeTerminalRowModel: TerminalRowModeling {
    private(set) var metrics = TerminalRowModelMetrics(maxCacheEntries: 256)
    private(set) var buildSceneCallCount = 0
    private(set) var updateTransformCallCount = 0
    private(set) var invalidateAllCallCount = 0
    var clearColorOverride: TerminalLinearColor?

    func buildScene(
        frame: TerminalRenderFrame,
        presentation: TerminalPresentationState,
        sessionID: UInt64,
        bindingGeneration: UInt64,
        sceneRevision: UInt64
    ) -> TerminalRenderScene {
        buildSceneCallCount += 1
        metrics.shapedRows += UInt64(frame.dirtyLines.count)
        metrics.rowCacheMisses += UInt64(frame.dirtyLines.count)
        metrics.rowCacheHits += UInt64(max(0, frame.lines.count - frame.dirtyLines.count))
        return TerminalRenderFixtureBuilder.makeScene(
            revision: sceneRevision,
            sessionID: sessionID,
            bindingGeneration: bindingGeneration,
            frame: frame,
            presentation: presentation,
            clearColor: clearColorOverride ?? .black
        )
    }

    func updateTransform(
        for scene: TerminalRenderScene,
        transform: TerminalTransformPresentation,
        sceneRevision: UInt64
    ) -> TerminalRenderScene {
        updateTransformCallCount += 1
        let oldLayout = scene.layout
        var updatedLayout = oldLayout
        updatedLayout.drawableSize = transform.drawableSize
        updatedLayout.subrowOffset = transform.subrowOffset
        updatedLayout.contentInsets = transform.contentInsets

        let deltaPtX = updatedLayout.contentInsets.leading - oldLayout.contentInsets.leading
        let deltaPtY = (updatedLayout.contentInsets.top - updatedLayout.subrowOffset)
            - (oldLayout.contentInsets.top - oldLayout.subrowOffset)
        let deltaPxX = updatedLayout.rowOriginXPixels - oldLayout.rowOriginXPixels
        let deltaPxY = updatedLayout.rowOriginYPixels(viewportRow: 0) - oldLayout.rowOriginYPixels(viewportRow: 0)

        let shiftRect: (TerminalRect) -> TerminalRect = {
            TerminalRect(x: $0.x + deltaPtX, y: $0.y + deltaPtY, width: $0.width, height: $0.height)
        }
        let shiftQuad: (TerminalPreparedQuad) -> TerminalPreparedQuad = {
            TerminalPreparedQuad(x0: $0.x0 + deltaPxX, y0: $0.y0 + deltaPxY, x1: $0.x1 + deltaPxX, y1: $0.y1 + deltaPxY, color: $0.color, clip: $0.clip)
        }
        let shiftGlyph: (TerminalPreparedGlyph) -> TerminalPreparedGlyph = {
            var copy = $0; copy.originX += deltaPxX; copy.originY += deltaPxY; return copy
        }
        let repositioned = scene.rows.map {
            TerminalPlacedRow(content: $0.content, absoluteRow: $0.absoluteRow, viewportRow: $0.viewportRow, rowOriginYPixels: updatedLayout.rowOriginYPixels(viewportRow: $0.viewportRow))
        }
        let updatedCursor = scene.cursor.map {
            TerminalCursorGeometry(col: $0.col, viewportRow: $0.viewportRow, style: $0.style, isFocused: $0.isFocused, blinks: $0.blinks, quads: $0.quads.map(shiftQuad), blockGlyphs: $0.blockGlyphs.map(shiftGlyph), cursorRectPoints: shiftRect($0.cursorRectPoints))
        }
        let updatedPreedit = scene.preeditOverlay.map { p in
            let geom = TerminalPreeditGeometry(
                text: p.geometry.text, anchorCol: p.geometry.anchorCol, anchorViewportRow: p.geometry.anchorViewportRow,
                pillRect: shiftRect(p.geometry.pillRect), insertionUTF16Offset: p.geometry.insertionUTF16Offset,
                insertionColumnOffset: p.geometry.insertionColumnOffset, insertionCaretRect: shiftRect(p.geometry.insertionCaretRect),
                segments: p.geometry.segments.map {
                    TerminalPreeditSegmentGeometry(graphemeIndex: $0.graphemeIndex, utf16Range: $0.utf16Range, displayColumns: $0.displayColumns, rect: shiftRect($0.rect))
                }
            )
            return TerminalPreeditOverlay(quads: p.quads.map(shiftQuad), glyphs: p.glyphs.map(shiftGlyph), geometry: geom)
        }
        var updatedSnapshot = scene.presentedSnapshot
        updatedSnapshot.sceneRevision = sceneRevision
        updatedSnapshot.layout = updatedLayout
        updatedSnapshot.visibleLines = updatedSnapshot.visibleLines.map { var c = $0; c.lineRect = shiftRect(c.lineRect); return c }
        updatedSnapshot.insertionPointRect = updatedSnapshot.insertionPointRect.map(shiftRect)
        updatedSnapshot.preeditGeometry = updatedPreedit?.geometry

        return TerminalRenderScene(
            revision: sceneRevision, sessionID: scene.sessionID, bindingGeneration: scene.bindingGeneration,
            contentRevision: scene.contentRevision, layoutRevision: scene.layoutRevision,
            appearanceRevision: scene.appearanceRevision, interactionRevision: scene.interactionRevision,
            transformRevision: transform.transformRevision, layout: updatedLayout, clearColor: scene.clearColor,
            clearsDefaultBackground: scene.clearsDefaultBackground, rows: repositioned, imageResources: scene.imageResources,
            cursor: updatedCursor, preeditOverlay: updatedPreedit, presentedSnapshot: updatedSnapshot, updateHint: scene.updateHint
        )
    }

    func invalidateAll() {
        invalidateAllCallCount += 1
        metrics.cachedRowCount = 0
    }
}
