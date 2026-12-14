import Foundation
import os
#if canImport(Metal)
import Metal
#endif
#if canImport(QuartzCore)
import QuartzCore
#endif
@testable import SwiftTerm

// MARK: - Thread & Latency Recording Decorators (Wrapping Real RowModel & Real MetalRenderer)

/// Wraps a real `TerminalRowModel` to record exact calling thread IDs and support deterministic
/// shaping-stall injection without modifying `TerminalRowModel`.
final class ThreadRecordingRowModel: TerminalRowModeling, @unchecked Sendable {
    let wrapped: TerminalRowModel

    private struct State: Sendable {
        var threadIDs: Set<UInt64> = []
        var sawMainThread = false
        var buildCount: UInt64 = 0
        var transformCount: UInt64 = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let gateLock = OSAllocatedUnfairLock(
        initialState: (entered: Optional<DispatchSemaphore>.none, release: Optional<DispatchSemaphore>.none)
    )

    init(maxCacheEntries: Int = 512) { self.wrapped = TerminalRowModel(maxCacheEntries: maxCacheEntries) }

    var metrics: TerminalRowModelMetrics { wrapped.metrics }
    var threadIDs: Set<UInt64> { state.withLock { $0.threadIDs } }
    var sawMainThread: Bool { state.withLock { $0.sawMainThread } }
    var buildCount: UInt64 { state.withLock { $0.buildCount } }
    var transformCount: UInt64 { state.withLock { $0.transformCount } }

    func installBlockingGate(entered: DispatchSemaphore, release: DispatchSemaphore) {
        gateLock.withLock { $0 = (entered, release) }
    }
    func clearBlockingGate() { gateLock.withLock { $0 = (nil, nil) } }

    func buildScene(
        frame: TerminalRenderFrame, presentation: TerminalPresentationState,
        sessionID: UInt64, bindingGeneration: UInt64, sceneRevision: UInt64
    ) -> TerminalRenderScene {
        let tid = RealTerminalParserDriver.currentThreadID()
        let isMain = Thread.isMainThread
        state.withLock { $0.threadIDs.insert(tid); if isMain { $0.sawMainThread = true }; $0.buildCount &+= 1 }
        let gate = gateLock.withLock { cur -> (DispatchSemaphore, DispatchSemaphore)? in
            guard let e = cur.entered, let r = cur.release else { return nil }
            cur = (nil, nil); return (e, r)
        }
        if let (entered, release) = gate { entered.signal(); release.wait() }
        return wrapped.buildScene(
            frame: frame, presentation: presentation, sessionID: sessionID,
            bindingGeneration: bindingGeneration, sceneRevision: sceneRevision
        )
    }

    func updateTransform(
        for scene: TerminalRenderScene, transform: TerminalTransformPresentation, sceneRevision: UInt64
    ) -> TerminalRenderScene {
        let tid = RealTerminalParserDriver.currentThreadID()
        let isMain = Thread.isMainThread
        state.withLock { $0.threadIDs.insert(tid); if isMain { $0.sawMainThread = true }; $0.transformCount &+= 1 }
        return wrapped.updateTransform(for: scene, transform: transform, sceneRevision: sceneRevision)
    }

    func invalidateAll() { wrapped.invalidateAll() }
}

#if canImport(Metal)
/// Wraps a real `TerminalMetalRenderer` to record encode/present threads, strictly correlate every
/// submission by `submissionID` to its immutable `TerminalPresentedSnapshot`, separate non-screen
/// completions from real screen presentations (B7), and signal async/sync waiters without polling.
final class ObservingMetalGPUBackend: TerminalSurfaceScopedGPUBackend, @unchecked Sendable {
    let renderer: TerminalMetalRenderer
    let asyncSignal = RenderTestAsyncSignal()
    let presentationLatch = RenderTestConditionLatch()

    struct SubmittedRecord: Sendable {
        let submissionID: UInt64
        let surfaceID: UInt64
        let sessionID: UInt64
        let sceneRevision: UInt64
        let bindingGeneration: UInt64
        let layoutRevision: UInt64
        let appearanceRevision: UInt64
        let interactionRevision: UInt64
        let inputEventSequence: UInt64
        let clearColor: TerminalLinearColor
        let rowCount: Int
        let snapshot: TerminalPresentedSnapshot
        let visibleText: String
        let submittedMediaTime: CFTimeInterval
    }

    struct PresentedRecord: Sendable {
        let submissionID: UInt64
        let event: TerminalGPUPresentedEvent
        let callbackTime: CFTimeInterval
        let submitted: SubmittedRecord?
    }

    private struct State: Sendable {
        var prepareThreadIDs: Set<UInt64> = []
        var submitThreadIDs: Set<UInt64> = []
        var sawMainThread = false
        var submissions: [SubmittedRecord] = []
        var submissionsByID: [UInt64: SubmittedRecord] = [:]
        var presentedRecords: [PresentedRecord] = []
        var completedEvents: [TerminalGPUCompletionEvent] = []
        var nonScreenEvents: [TerminalGPUNonScreenCompletionEvent] = []
        var injectedPrepareFailure: TerminalResourcePrepareResult?
        var injectedSubmitOverride: TerminalGPUSubmissionOutcome?
        var injectedSubmitOverrideBySurface: [UInt64: TerminalGPUSubmissionOutcome] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    init(renderer: TerminalMetalRenderer) { self.renderer = renderer }

    var deviceGeneration: UInt64 { renderer.deviceGeneration }
    var inFlightCount: Int { renderer.inFlightCount }
    var maxInFlightFrames: Int { renderer.maxInFlightFrames }
    var glyphAtlasBytes: Int { renderer.glyphAtlasBytes }
    var imageTextureBytes: Int { renderer.imageTextureBytes }

    var prepareThreadIDs: Set<UInt64> { state.withLock { $0.prepareThreadIDs } }
    var submitThreadIDs: Set<UInt64> { state.withLock { $0.submitThreadIDs } }
    var sawMainThread: Bool { state.withLock { $0.sawMainThread } }
    var submissions: [SubmittedRecord] { state.withLock { $0.submissions } }
    var presentedRecords: [PresentedRecord] { state.withLock { $0.presentedRecords } }
    var presentedRecordCount: Int { state.withLock { $0.presentedRecords.count } }
    var presentedEvents: [TerminalGPUPresentedEvent] { state.withLock { $0.presentedRecords.map(\.event) } }
    var presentedCallbackTimes: [CFTimeInterval] { state.withLock { $0.presentedRecords.map(\.callbackTime) } }
    var completedEvents: [TerminalGPUCompletionEvent] { state.withLock { $0.completedEvents } }
    var nonScreenEvents: [TerminalGPUNonScreenCompletionEvent] { state.withLock { $0.nonScreenEvents } }

    func submittedRecord(forSubmissionID id: UInt64) -> SubmittedRecord? {
        state.withLock { $0.submissionsByID[id] }
    }

    /// Returns the FIRST strictly `submissionID`-correlated real hardware presentation matching `predicate`.
    func firstRealPresentation(
        after baselineCount: Int,
        matching predicate: (PresentedRecord) -> Bool
    ) -> PresentedRecord? {
        let records = state.withLock { $0.presentedRecords }
        guard baselineCount < records.count else { return nil }
        for idx in baselineCount..<records.count {
            let rec = records[idx]
            guard rec.event.presentedTime > 0,
                  rec.event.correlation.nonScreenCompletionKind == nil,
                  predicate(rec) else { continue }
            return rec
        }
        return nil
    }

    /// Counts dropped (`presentedTime == 0`) real-target presentation callbacks recorded after `baselineCount`.
    func droppedPresentationCount(after baselineCount: Int, sessionID: UInt64? = nil) -> Int {
        state.withLock { s in
            guard baselineCount < s.presentedRecords.count else { return 0 }
            var count = 0
            for idx in baselineCount..<s.presentedRecords.count {
                let rec = s.presentedRecords[idx]
                guard rec.event.correlation.nonScreenCompletionKind == nil, rec.event.presentedTime == 0 else { continue }
                if let sid = sessionID, rec.event.token.sessionID != sid { continue }
                count += 1
            }
            return count
        }
    }

    func setInjectedPrepareFailure(_ failure: TerminalResourcePrepareResult?) {
        state.withLock { $0.injectedPrepareFailure = failure }
    }

    func setInjectedSubmitOverride(_ override: TerminalGPUSubmissionOutcome?, forSurfaceID surfaceID: UInt64? = nil) {
        state.withLock { s in
            if let sid = surfaceID { s.injectedSubmitOverrideBySurface[sid] = override }
            else { s.injectedSubmitOverride = override }
        }
    }

    func clearRecordedHistory() {
        state.withLock {
            $0.submissions.removeAll()
            $0.submissionsByID.removeAll()
            $0.presentedRecords.removeAll()
            $0.completedEvents.removeAll()
            $0.nonScreenEvents.removeAll()
        }
    }

    func inFlightCount(forSurfaceID surfaceID: UInt64) -> Int { renderer.inFlightCount(forSurfaceID: surfaceID) }

    func registerSurfaceWakeHandler(
        surfaceID: UInt64,
        activeSessionID: @escaping @Sendable () -> UInt64,
        onAsyncImageReady: @escaping @Sendable () -> Void
    ) {
        renderer.registerSurfaceWakeHandler(surfaceID: surfaceID, activeSessionID: activeSessionID, onAsyncImageReady: onAsyncImageReady)
    }

    func registerDeviceInvalidationHandler(
        surfaceID: UInt64,
        onDeviceInvalidated: @escaping @Sendable (UInt64) -> Void
    ) {
        renderer.registerDeviceInvalidationHandler(surfaceID: surfaceID, onDeviceInvalidated: onDeviceInvalidated)
    }

    func registerSurfacePreCommitGate(
        surfaceID: UInt64,
        gate: @escaping @Sendable (TerminalSubmissionToken, TerminalGPURenderTarget) -> Bool
    ) {
        renderer.registerSurfacePreCommitGate(surfaceID: surfaceID, gate: gate)
    }

    func unregisterSurfaceWakeHandler(surfaceID: UInt64) { renderer.unregisterSurfaceWakeHandler(surfaceID: surfaceID) }

    func prepareResources(for scene: TerminalRenderScene) -> TerminalResourcePrepareResult {
        let tid = RealTerminalParserDriver.currentThreadID()
        let isMain = Thread.isMainThread
        let injected = state.withLock { s -> TerminalResourcePrepareResult? in
            s.prepareThreadIDs.insert(tid)
            if isMain { s.sawMainThread = true }
            return s.injectedPrepareFailure
        }
        if let injected { return injected }
        return renderer.prepareResources(for: scene)
    }

    func submit(
        scene: TerminalRenderScene, cursorBlinkOn: Bool, token: TerminalSubmissionToken,
        correlation: TerminalPresentationCorrelation, target: TerminalGPURenderTarget,
        onComplete: @escaping @Sendable (TerminalGPUCompletionEvent) -> Void,
        onPresented: @escaping @Sendable (TerminalGPUPresentedEvent) -> Void
    ) -> TerminalGPUSubmissionOutcome {
        submit(
            surfaceID: token.sessionID, scene: scene, cursorBlinkOn: cursorBlinkOn,
            token: token, correlation: correlation, target: target,
            onComplete: onComplete, onPresented: onPresented, onNonScreenComplete: { _ in }
        )
    }

    func submit(
        scene: TerminalRenderScene, cursorBlinkOn: Bool, token: TerminalSubmissionToken,
        correlation: TerminalPresentationCorrelation, target: TerminalGPURenderTarget,
        onComplete: @escaping @Sendable (TerminalGPUCompletionEvent) -> Void,
        onPresented: @escaping @Sendable (TerminalGPUPresentedEvent) -> Void,
        onNonScreenComplete: @escaping @Sendable (TerminalGPUNonScreenCompletionEvent) -> Void
    ) -> TerminalGPUSubmissionOutcome {
        submit(
            surfaceID: token.sessionID, scene: scene, cursorBlinkOn: cursorBlinkOn,
            token: token, correlation: correlation, target: target,
            onComplete: onComplete, onPresented: onPresented, onNonScreenComplete: onNonScreenComplete
        )
    }

    func submit(
        surfaceID: UInt64, scene: TerminalRenderScene, cursorBlinkOn: Bool, token: TerminalSubmissionToken,
        correlation: TerminalPresentationCorrelation, target: TerminalGPURenderTarget,
        onComplete: @escaping @Sendable (TerminalGPUCompletionEvent) -> Void,
        onPresented: @escaping @Sendable (TerminalGPUPresentedEvent) -> Void
    ) -> TerminalGPUSubmissionOutcome {
        submit(
            surfaceID: surfaceID, scene: scene, cursorBlinkOn: cursorBlinkOn,
            token: token, correlation: correlation, target: target,
            onComplete: onComplete, onPresented: onPresented, onNonScreenComplete: { _ in }
        )
    }

    func submit(
        surfaceID: UInt64, scene: TerminalRenderScene, cursorBlinkOn: Bool, token: TerminalSubmissionToken,
        correlation: TerminalPresentationCorrelation, target: TerminalGPURenderTarget,
        onComplete: @escaping @Sendable (TerminalGPUCompletionEvent) -> Void,
        onPresented: @escaping @Sendable (TerminalGPUPresentedEvent) -> Void,
        onNonScreenComplete: @escaping @Sendable (TerminalGPUNonScreenCompletionEvent) -> Void
    ) -> TerminalGPUSubmissionOutcome {
        let tid = RealTerminalParserDriver.currentThreadID()
        let isMain = Thread.isMainThread
        let override = state.withLock { s -> TerminalGPUSubmissionOutcome? in
            s.submitThreadIDs.insert(tid)
            if isMain { s.sawMainThread = true }
            return s.injectedSubmitOverrideBySurface[surfaceID] ?? s.injectedSubmitOverride
        }
        if let override { return override }

        let submitMedia = CACurrentMediaTime()
        let record = SubmittedRecord(
            submissionID: token.submissionID, surfaceID: surfaceID, sessionID: scene.sessionID,
            sceneRevision: scene.revision, bindingGeneration: token.bindingGeneration,
            layoutRevision: correlation.layoutRevision, appearanceRevision: correlation.appearanceRevision,
            interactionRevision: correlation.interactionRevision, inputEventSequence: correlation.inputEventSequence,
            clearColor: scene.clearColor, rowCount: scene.rows.count,
            snapshot: scene.presentedSnapshot, visibleText: scene.presentedSnapshot.visibleText(),
            submittedMediaTime: submitMedia
        )
        state.withLock { $0.submissionsByID[token.submissionID] = record }

        let outcome = renderer.submit(
            surfaceID: surfaceID, scene: scene, cursorBlinkOn: cursorBlinkOn,
            token: token, correlation: correlation, target: target,
            onComplete: { [weak self] event in
                self?.state.withLock { $0.completedEvents.append(event) }
                onComplete(event)
                self?.presentationLatch.signal()
                self?.asyncSignal.signal()
            },
            onPresented: { [weak self] event in
                let callbackTime = CACurrentMediaTime()
                self?.state.withLock { s in
                    let joined = s.submissionsByID[event.token.submissionID]
                    s.presentedRecords.append(PresentedRecord(
                        submissionID: event.token.submissionID, event: event, callbackTime: callbackTime, submitted: joined
                    ))
                }
                onPresented(event)
                self?.presentationLatch.signal()
                self?.asyncSignal.signal()
            },
            onNonScreenComplete: { [weak self] event in
                self?.state.withLock { $0.nonScreenEvents.append(event) }
                onNonScreenComplete(event)
                self?.presentationLatch.signal()
                self?.asyncSignal.signal()
            }
        )
        if case .submitted = outcome {
            state.withLock { $0.submissions.append(record) }
        } else {
            state.withLock { _ = $0.submissionsByID.removeValue(forKey: token.submissionID) }
        }
        return outcome
    }

    @discardableResult
    func invalidateDeviceResources() -> UInt64 { renderer.invalidateDeviceResources() }
    func invalidateSessionResources(sessionID: UInt64) { renderer.invalidateSessionResources(sessionID: sessionID) }

    func captureOffscreen(scene: TerminalRenderScene, cursorBlinkOn: Bool) throws -> TerminalOffscreenCaptureResult {
        try renderer.captureOffscreen(scene: scene, cursorBlinkOn: cursorBlinkOn)
    }

    func captureOffscreenAsync(
        scene: TerminalRenderScene, cursorBlinkOn: Bool,
        completion: @escaping @Sendable (Result<TerminalOffscreenCaptureResult, Error>) -> Void
    ) {
        renderer.captureOffscreenAsync(scene: scene, cursorBlinkOn: cursorBlinkOn, completion: completion)
    }
}
#endif
