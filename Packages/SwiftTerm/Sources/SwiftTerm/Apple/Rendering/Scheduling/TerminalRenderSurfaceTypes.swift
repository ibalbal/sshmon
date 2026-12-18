import Foundation
import os

/// Frame copy & invalidation subscription boundary consumed by `TerminalRenderSurface`.
/// Implemented by production `TerminalRenderSource` and controllable test doubles.
protocol TerminalFrameProviding: Sendable {
    var sourceID: UInt64 { get }
    func bind(to invalidation: TerminalRenderInvalidation) -> TerminalRenderBinding
    func copyFrame(
        into frame: inout TerminalRenderFrame,
        onLock: () -> Void,
        onUnlock: () -> Void
    ) -> Bool
}

extension TerminalRenderSource: TerminalFrameProviding {}

/// Immutable identity tuple actively authorized to render and present on a `TerminalRenderSurface`.
/// Used across threads by completion/presentation callbacks and pre-commit session gates.
public struct TerminalSurfaceGenerationTuple: Equatable, Hashable, Sendable {
    public var sessionID: UInt64
    public var surfaceGeneration: UInt64
    public var deviceGeneration: UInt64
    public var bindingGeneration: UInt64

    public init(
        sessionID: UInt64 = 0,
        surfaceGeneration: UInt64 = 1,
        deviceGeneration: UInt64 = 0,
        bindingGeneration: UInt64 = 0
    ) {
        self.sessionID = sessionID
        self.surfaceGeneration = surfaceGeneration
        self.deviceGeneration = deviceGeneration
        self.bindingGeneration = bindingGeneration
    }

    public func matches(_ token: TerminalSubmissionToken) -> Bool {
        sessionID == token.sessionID
            && surfaceGeneration == token.surfaceGeneration
            && deviceGeneration == token.deviceGeneration
            && bindingGeneration == token.bindingGeneration
    }
}

/// Thread-safe gate enforcing cross-session isolation and stale-callback rejection.
public final class TerminalSurfaceSessionGate: Sendable {
    private let tuple: OSAllocatedUnfairLock<TerminalSurfaceGenerationTuple>

    public init(initial: TerminalSurfaceGenerationTuple = TerminalSurfaceGenerationTuple()) {
        self.tuple = OSAllocatedUnfairLock(initialState: initial)
    }

    public var current: TerminalSurfaceGenerationTuple { tuple.withLock { $0 } }

    public func update(_ transform: @Sendable (inout TerminalSurfaceGenerationTuple) -> Void) -> TerminalSurfaceGenerationTuple {
        tuple.withLock { current in
            transform(&current)
            return current
        }
    }

    public func isEligible(_ token: TerminalSubmissionToken) -> Bool {
        tuple.withLock { $0.matches(token) }
    }
}

/// Outcome of a single display-link tick or wakeup evaluation on `TerminalRenderSurface`.
public struct TerminalSurfaceTickOutcome: Equatable, Sendable {
    public let decision: TerminalSchedulerDecision
    public let didCopyFrame: Bool
    public let didBuildScene: Bool
    public let didTransformOnly: Bool
    public let usedPrePreparedScene: Bool
    public let submissionOutcome: TerminalGPUSubmissionOutcome?
    public let shouldPauseDisplayLink: Bool

    public init(
        decision: TerminalSchedulerDecision,
        didCopyFrame: Bool = false,
        didBuildScene: Bool = false,
        didTransformOnly: Bool = false,
        usedPrePreparedScene: Bool = false,
        submissionOutcome: TerminalGPUSubmissionOutcome? = nil,
        shouldPauseDisplayLink: Bool
    ) {
        self.decision = decision
        self.didCopyFrame = didCopyFrame
        self.didBuildScene = didBuildScene
        self.didTransformOnly = didTransformOnly
        self.usedPrePreparedScene = usedPrePreparedScene
        self.submissionOutcome = submissionOutcome
        self.shouldPauseDisplayLink = shouldPauseDisplayLink
    }
}

/// Thread-safe cross-thread snapshot of a pending source rebind request.
struct TerminalPendingSourceRebind: Sendable {
    let source: (any TerminalFrameProviding)?
    let clearColorOverride: TerminalLinearColor?
    let isCrossSession: Bool
    let hadCrossSessionTransition: Bool
    let previousSessionID: UInt64
    let newSessionID: UInt64
    let newBindingGeneration: UInt64
    let newSurfaceGeneration: UInt64
}

struct SendableSignpostState: @unchecked Sendable { let state: OSSignpostIntervalState }

/// Thread-safe exactly-once drawable slot release token ensuring per-layer `inFlightDrawableCount`
/// is always recycled once on presentation, non-screen completion, GPU error, or pre-commit abort.
final class OnceDrawableSlotRelease: Sendable {
    private struct Box: Sendable { var release: (@Sendable () -> Void)? }
    private let action: OSAllocatedUnfairLock<Box>
    init(_ release: @escaping @Sendable () -> Void) { self.action = OSAllocatedUnfairLock(initialState: Box(release: release)) }
    func releaseOnce() {
        let cb = action.withLock { box -> (@Sendable () -> Void)? in let fn = box.release; box.release = nil; return fn }
        cb?()
    }
}

/// Cached pre-prepared scene produced on the render thread BEFORE `Update.drawable` arrives (B2/B4).
struct TerminalSurfacePrePrepareCache {
    var scene: TerminalRenderScene?
    var context: TerminalCapturedFrameContext?
    var targetSize: TerminalPixelSize = .zero
    var isEmpty: Bool { scene == nil }

    mutating func store(scene: TerminalRenderScene, context: TerminalCapturedFrameContext, targetSize: TerminalPixelSize) {
        self.scene = scene; self.context = context; self.targetSize = targetSize
    }
    mutating func clear() { scene = nil; context = nil; targetSize = .zero }

    mutating func takeIfFresh(
        gate: TerminalSurfaceGenerationTuple, deviceGeneration: UInt64, targetSize: TerminalPixelSize, blocked: Bool
    ) -> (scene: TerminalRenderScene, context: TerminalCapturedFrameContext)? {
        guard !blocked, let prepared = scene, let ctx = context,
              ctx.matchesScene(prepared), ctx.matchesGate(gate),
              ctx.deviceGeneration == deviceGeneration, self.targetSize == targetSize else { return nil }
        clear()
        return (prepared, ctx)
    }
}

/// Bounded ring store indexing `TerminalSubmissionCorrelationRecord` strictly by `submissionID` (O3 / B3).
struct TerminalSubmissionRecordRing: Sendable {
    let capacity: Int
    private var order: [UInt64] = []
    private var tickets: [UInt64: TerminalRenderAccessTicket] = [:]
    private var byID: [UInt64: TerminalSubmissionCorrelationRecord] = [:]

    init(capacity: Int = 128) {
        self.capacity = max(1, capacity)
    }

    var allRecords: [TerminalSubmissionCorrelationRecord] {
        order.compactMap { self[$0] }
    }

    mutating func record(_ ticket: TerminalRenderAccessTicket?, for id: UInt64) {
        tickets[id] = ticket
    }

    subscript(submissionID: UInt64) -> TerminalSubmissionCorrelationRecord? {
        get { tickets[submissionID]?.isCurrent == false ? nil : byID[submissionID] }
        set {
            if let value = newValue {
                if byID[submissionID] == nil {
                    order.append(submissionID)
                    if order.count > capacity {
                        let evicted = order.removeFirst()
                        tickets.removeValue(forKey: evicted)
                        byID.removeValue(forKey: evicted)
                    }
                }
                byID[submissionID] = value
            } else {
                tickets.removeValue(forKey: submissionID)
                byID.removeValue(forKey: submissionID)
                order.removeAll { $0 == submissionID }
            }
        }
    }
}

/// Builds an empty cross-session clear-background scene stamped strictly from immutable `context` (B4).
func makeTerminalCrossSessionClearScene(
    context: TerminalCapturedFrameContext, sceneRevision: UInt64,
    drawableSize: TerminalPixelSize, presentation: TerminalPresentationState, clearColorOverride: TerminalLinearColor?
) -> TerminalRenderScene {
    let bg = clearColorOverride ?? MetalColorSpace.linearColor(from: presentation.appearance.defaultBackground)
    let layout = TerminalLayoutSnapshot(
        revision: presentation.layout.layoutRevision, drawableSize: drawableSize,
        scale: presentation.layout.layout.scale, cellMetrics: presentation.layout.layout.cellMetrics,
        columns: presentation.layout.layout.columns, rows: presentation.layout.layout.rows,
        contentInsets: presentation.transform.contentInsets, subrowOffset: 0
    )
    let emptySnapshot = TerminalPresentedSnapshot(
        sessionID: context.sourceID, bindingGeneration: context.bindingGeneration, bufferGeneration: 0,
        historyTrimBaseline: 0, viewportStartLine: 0, sceneRevision: sceneRevision, textContentRevision: 0,
        layout: layout, visibleLines: [], selection: nil, inputAnchor: .zero,
        insertionPointRect: nil, preeditGeometry: nil
    )
    return TerminalRenderScene(
        revision: sceneRevision, sessionID: context.sourceID, bindingGeneration: context.bindingGeneration,
        contentRevision: 0, layoutRevision: presentation.layout.layoutRevision,
        appearanceRevision: presentation.appearance.appearanceRevision,
        interactionRevision: presentation.interaction.interactionRevision,
        transformRevision: presentation.transform.transformRevision, layout: layout,
        clearColor: bg, clearsDefaultBackground: presentation.appearance.clearsDefaultBackground,
        rows: [], imageResources: [:], cursor: nil, preeditOverlay: nil,
        presentedSnapshot: emptySnapshot, updateHint: .initial
    )
}

/// Compact render-thread state flags & lifecycle counters owned exclusively by `TerminalRenderSurface`.
struct TerminalSurfaceRenderFlags {
    var hasCompleteFrame = false
    var needsPresentation = false
    var needsEffectiveContentMark = false
    var pendingBlinkOnly = false
    var isClearingForSessionSwitch = false
    var sessionSwitchClearColor: TerminalLinearColor?
    var wasRenderable: Bool
    var lastSubmittedID: UInt64 = 0
    var lastKnownDeviceGeneration: UInt64
    var lastProcessedAsyncFailureID: UInt64 = 0
    var lastProcessedCompletedSuccessID: UInt64 = 0
    var pendingWorkReadyTime: ContinuousClock.Instant?
    var accumulatedReasons: RenderInvalidationReasons = []

    init(wasRenderable: Bool, deviceGeneration: UInt64) {
        self.wasRenderable = wasRenderable
        self.lastKnownDeviceGeneration = deviceGeneration
    }

    mutating func resetForUnbind() {
        hasCompleteFrame = false
        needsPresentation = false
        needsEffectiveContentMark = false
        pendingBlinkOnly = false
        isClearingForSessionSwitch = false
        sessionSwitchClearColor = nil
        accumulatedReasons = []
        pendingWorkReadyTime = nil
    }

    mutating func resetForCrossSession(clearColor: TerminalLinearColor?) {
        hasCompleteFrame = false
        isClearingForSessionSwitch = true
        sessionSwitchClearColor = clearColor
        needsPresentation = true
        needsEffectiveContentMark = false
        pendingBlinkOnly = false
    }

    mutating func noteContentChanged() {
        hasCompleteFrame = true
        isClearingForSessionSwitch = false
        needsPresentation = true
        needsEffectiveContentMark = true
        pendingBlinkOnly = false
    }

    mutating func markNeedsPresentation(effective: Bool) {
        needsPresentation = true
        if effective { needsEffectiveContentMark = true }
        pendingBlinkOnly = false
    }

    mutating func markBlinkLitIfIdle() {
        if !needsPresentation { pendingBlinkOnly = true }
        needsPresentation = true
    }

    enum PolicyAction {
        case none
        case becameNonRenderable
        case becameRenderable
        case geometryOrFocusChanged(needsFullBuild: Bool)
    }

    mutating func evaluatePolicyChange(
        previous: TerminalSurfacePolicyState,
        next: TerminalSurfacePolicyState
    ) -> PolicyAction {
        let becameRenderable = !wasRenderable && next.isRenderable
        let becameNonRenderable = wasRenderable && !next.isRenderable
        let sizeChanged = previous.drawableSize != next.drawableSize
        let focusOrA11yChanged = previous.isFocused != next.isFocused || previous.accessibility != next.accessibility
        wasRenderable = next.isRenderable
        if becameNonRenderable { return .becameNonRenderable }
        if becameRenderable { return .becameRenderable }
        if (sizeChanged || focusOrA11yChanged) && next.isRenderable {
            return .geometryOrFocusChanged(needsFullBuild: focusOrA11yChanged)
        }
        return .none
    }
}

/// Encapsulates render-thread-exclusive mutable state transitions (`rebind`, `policy`, `presentation`)
/// so `TerminalRenderSurface` stays strictly modular and ≤ 500 lines.
final class TerminalSurfaceRenderThreadState {
    var frame = TerminalRenderFrame()
    var boundSource: (any TerminalFrameProviding)?
    var bindingTracker = TerminalRenderBindingTracker()
    var appliedPresentation: TerminalPresentationState
    var appliedPolicy: TerminalSurfacePolicyState
    var sceneState = TerminalSurfaceSubmitter.SceneResolveState()
    var prePrepareCache = TerminalSurfacePrePrepareCache()
    var flags: TerminalSurfaceRenderFlags
    var activeSurfaceResumeSignpost: OSSignpostIntervalState?

    init(presentation: TerminalPresentationState, policy: TerminalSurfacePolicyState, deviceGeneration: UInt64) {
        self.appliedPresentation = presentation
        self.appliedPolicy = policy
        self.flags = TerminalSurfaceRenderFlags(wasRenderable: policy.isRenderable, deviceGeneration: deviceGeneration)
    }

    var cursorIsPresent: Bool { flags.hasCompleteFrame && frame.cursor != nil }
    var hasPendingWorkExcludingReasons: Bool {
        flags.needsPresentation || sceneState.deferredFrameNeedsBuild
            || sceneState.pendingPresentationNeedsFullBuild || sceneState.pendingPresentationTransformOnly
    }
    var hasPendingRenderWork: Bool { !flags.accumulatedReasons.isEmpty || hasPendingWorkExcludingReasons }

    func isStrictlyBlinkOnlyPending(contentChanged: Bool) -> Bool {
        flags.pendingBlinkOnly && !sceneState.deferredFrameNeedsBuild && !sceneState.pendingPresentationNeedsFullBuild
            && !sceneState.pendingPresentationTransformOnly && !contentChanged && !flags.accumulatedReasons.contains(.content)
    }

    func endActiveResumeSignpostIfNeeded(diagnostics: TerminalRenderDiagnostics) {
        if let sp = activeSurfaceResumeSignpost {
            diagnostics.signposter.endInterval(.surfaceResume, sp)
            activeSurfaceResumeSignpost = nil
        }
    }

    func syncSurfaceAndDeviceGenerations(gate: TerminalSurfaceGenerationTuple, deviceGeneration: UInt64) {
        guard gate.sessionID == bindingTracker.appliedSourceID,
              gate.bindingGeneration == bindingTracker.appliedBindingGeneration else { return }
        bindingTracker.syncSurfaceGeneration(gate.surfaceGeneration, deviceGeneration: deviceGeneration)
        sceneState.syncSurfaceAndDeviceGenerations(
            sessionID: gate.sessionID, bindingGeneration: gate.bindingGeneration,
            surfaceGeneration: gate.surfaceGeneration, deviceGeneration: deviceGeneration
        )
    }

    func recordCopiedContent(context ctx: TerminalCapturedFrameContext, scheduler: TerminalFrameScheduler, at now: ContinuousClock.Instant) {
        bindingTracker.recordCopiedFrameProvenance(ctx)
        flags.noteContentChanged(); sceneState.deferredFrameNeedsBuild = true; prePrepareCache.clear()
        let prev = sceneState.latestScene; let prevCtx = sceneState.latestSceneContext
        scheduler.noteContentUpdate(
            hint: frame.updateHint, hasPreviousCompleteScene: prev != nil,
            isInteractiveGestureActive: appliedPresentation.interaction.isInteractiveGestureActive, at: now
        )
        if scheduler.isCoalescingErase, sceneState.heldPreEraseScene == nil,
           let prev, let prevCtx, prevCtx.sourceID == ctx.sourceID && prevCtx.bindingGeneration == ctx.bindingGeneration {
            sceneState.heldPreEraseScene = prev; sceneState.heldPreEraseContext = prevCtx
        }
    }

    func resetAfterInvalidatedCopy() {
        frame = TerminalRenderFrame(); bindingTracker.clearFrameProvenance()
        flags.hasCompleteFrame = false; sceneState.resetForClear(); prePrepareCache.clear()
    }

    func applySourceRebind(
        _ rebind: TerminalPendingSourceRebind, gpuBackend: any TerminalGPUBackend,
        rowModel: any TerminalRowModeling, scheduler: TerminalFrameScheduler, diagnostics: TerminalRenderDiagnostics
    ) {
        boundSource = rebind.source; prePrepareCache.clear()
        let decision = bindingTracker.applyRebind(
            targetSourceID: rebind.newSessionID, targetBindingGeneration: rebind.newBindingGeneration,
            targetSurfaceGeneration: rebind.newSurfaceGeneration,
            mailboxObservedCrossSession: rebind.hadCrossSessionTransition || rebind.isCrossSession
        )
        if rebind.source == nil {
            if decision.previousAppliedSourceID != 0 { gpuBackend.invalidateSessionResources(sessionID: decision.previousAppliedSourceID) }
            if rebind.previousSessionID != 0 && rebind.previousSessionID != decision.previousAppliedSourceID {
                gpuBackend.invalidateSessionResources(sessionID: rebind.previousSessionID)
            }
            frame = TerminalRenderFrame(); sceneState.resetForClear(); flags.resetForUnbind()
            rowModel.invalidateAll(); scheduler.resetForUnbind()
            diagnostics.resetEffectivePresentationBaseline(); endActiveResumeSignpostIfNeeded(diagnostics: diagnostics)
            return
        }
        if decision.isCrossSession {
            if decision.requiresOldSessionResourcePurge { gpuBackend.invalidateSessionResources(sessionID: decision.previousAppliedSourceID) }
            if rebind.previousSessionID != 0 && rebind.previousSessionID != decision.previousAppliedSourceID
                && rebind.previousSessionID != rebind.newSessionID {
                gpuBackend.invalidateSessionResources(sessionID: rebind.previousSessionID)
            }
            frame = TerminalRenderFrame(); sceneState.resetForClear()
            rowModel.invalidateAll(); scheduler.resetForSessionSwitch(); diagnostics.resetEffectivePresentationBaseline()
            flags.resetForCrossSession(clearColor: rebind.clearColorOverride)
        } else {
            bindingTracker.refreshSameSessionProvenance(deviceGeneration: gpuBackend.deviceGeneration)
            flags.isClearingForSessionSwitch = false
            sceneState.deferredFrameNeedsBuild = flags.hasCompleteFrame; flags.needsPresentation = flags.hasCompleteFrame
        }
        flags.accumulatedReasons.insert(.content)
    }

    func applyPolicyChange(
        next: TerminalSurfacePolicyState, hasUnpresentedTarget: Bool,
        scheduler: TerminalFrameScheduler, diagnostics: TerminalRenderDiagnostics, at now: ContinuousClock.Instant
    ) {
        let action = flags.evaluatePolicyChange(previous: appliedPolicy, next: next)
        appliedPolicy = next
        switch action {
        case .none: break
        case .becameNonRenderable:
            prePrepareCache.clear(); flags.pendingWorkReadyTime = nil; endActiveResumeSignpostIfNeeded(diagnostics: diagnostics)
        case .becameRenderable:
            endActiveResumeSignpostIfNeeded(diagnostics: diagnostics)
            activeSurfaceResumeSignpost = diagnostics.signposter.beginInterval(.surfaceResume)
            diagnostics.resetEffectivePresentationBaseline()
            flags.needsPresentation = flags.hasCompleteFrame || flags.isClearingForSessionSwitch || hasUnpresentedTarget
            flags.pendingBlinkOnly = false; prePrepareCache.clear()
            scheduler.clearDroppedPresentationBackoff(); scheduler.noteDiscreteWake(at: now)
        case .geometryOrFocusChanged(let needsFullBuild):
            if needsFullBuild { sceneState.pendingPresentationNeedsFullBuild = true }
            flags.needsPresentation = flags.hasCompleteFrame || flags.isClearingForSessionSwitch
            flags.pendingBlinkOnly = false; prePrepareCache.clear()
            scheduler.noteDiscreteWake(isTransformGesture: appliedPresentation.interaction.isInteractiveGestureActive, at: now)
        }
    }

    func applyPendingPresentationDelta(
        next: TerminalPresentationState, scheduler: TerminalFrameScheduler, at now: ContinuousClock.Instant
    ) {
        guard next != appliedPresentation else { return }
        let prev = appliedPresentation; appliedPresentation = next
        let litRedraw = scheduler.noteInteraction(next.interaction, policy: appliedPolicy, at: now)
        let delta = TerminalSurfaceSubmitter.classifyPresentationDelta(previous: prev, next: next)
        if delta.needsFullBuild {
            sceneState.pendingPresentationNeedsFullBuild = true; flags.markNeedsPresentation(effective: true); prePrepareCache.clear()
            scheduler.noteDiscreteWake(isTransformGesture: next.interaction.isInteractiveGestureActive, at: now)
        } else if delta.transformOnly {
            sceneState.pendingPresentationTransformOnly = true; flags.markNeedsPresentation(effective: true); prePrepareCache.clear()
            scheduler.noteDiscreteWake(isTransformGesture: true, at: now)
        } else if litRedraw { flags.markBlinkLitIfIdle() }
    }
}

/// Optional internal extension for shared multi-pane GPU backends (`TerminalMetalRenderer`)
/// providing per-surface in-flight accounting (preventing cross-pane backpressure starvation),
/// non-screen completion callbacks, device rebuild wakeups, and asynchronous image decode wakeups.
protocol TerminalSurfaceScopedGPUBackend: TerminalGPUBackend {
    func inFlightCount(forSurfaceID surfaceID: UInt64) -> Int
    func submit(
        surfaceID: UInt64, scene: TerminalRenderScene, cursorBlinkOn: Bool,
        token: TerminalSubmissionToken, correlation: TerminalPresentationCorrelation,
        target: TerminalGPURenderTarget,
        onComplete: @escaping @Sendable (TerminalGPUCompletionEvent) -> Void,
        onPresented: @escaping @Sendable (TerminalGPUPresentedEvent) -> Void
    ) -> TerminalGPUSubmissionOutcome
    func submit(
        surfaceID: UInt64, scene: TerminalRenderScene, cursorBlinkOn: Bool,
        token: TerminalSubmissionToken, correlation: TerminalPresentationCorrelation,
        target: TerminalGPURenderTarget,
        onComplete: @escaping @Sendable (TerminalGPUCompletionEvent) -> Void,
        onPresented: @escaping @Sendable (TerminalGPUPresentedEvent) -> Void,
        onNonScreenComplete: @escaping @Sendable (TerminalGPUNonScreenCompletionEvent) -> Void
    ) -> TerminalGPUSubmissionOutcome
    func registerSurfaceWakeHandler(
        surfaceID: UInt64,
        activeSessionID: @escaping @Sendable () -> UInt64,
        onAsyncImageReady: @escaping @Sendable () -> Void
    )
    func registerDeviceInvalidationHandler(surfaceID: UInt64, onDeviceInvalidated: @escaping @Sendable (UInt64) -> Void)
    func registerSurfacePreCommitGate(surfaceID: UInt64, gate: @escaping @Sendable (TerminalSubmissionToken, TerminalGPURenderTarget) -> Bool)
    func unregisterSurfaceWakeHandler(surfaceID: UInt64)
}

extension TerminalSurfaceScopedGPUBackend {
    func submit(
        surfaceID: UInt64, scene: TerminalRenderScene, cursorBlinkOn: Bool,
        token: TerminalSubmissionToken, correlation: TerminalPresentationCorrelation, target: TerminalGPURenderTarget,
        onComplete: @escaping @Sendable (TerminalGPUCompletionEvent) -> Void,
        onPresented: @escaping @Sendable (TerminalGPUPresentedEvent) -> Void,
        onNonScreenComplete: @escaping @Sendable (TerminalGPUNonScreenCompletionEvent) -> Void
    ) -> TerminalGPUSubmissionOutcome {
        _ = onNonScreenComplete
        return submit(
            surfaceID: surfaceID, scene: scene, cursorBlinkOn: cursorBlinkOn, token: token,
            correlation: correlation, target: target, onComplete: onComplete, onPresented: onPresented
        )
    }
    func registerDeviceInvalidationHandler(surfaceID: UInt64, onDeviceInvalidated: @escaping @Sendable (UInt64) -> Void) { _ = surfaceID; _ = onDeviceInvalidated }
    func registerSurfacePreCommitGate(surfaceID: UInt64, gate: @escaping @Sendable (TerminalSubmissionToken, TerminalGPURenderTarget) -> Bool) { _ = surfaceID; _ = gate }
}
