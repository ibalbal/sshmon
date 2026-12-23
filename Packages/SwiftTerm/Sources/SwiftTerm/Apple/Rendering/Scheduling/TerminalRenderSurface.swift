import Foundation
import os

/// Sole per-pane state machine coordinator bridging `TerminalRenderSource`, `TerminalRowModeling`,
/// `TerminalFrameScheduler`, `TerminalDrawableProviding`, and `TerminalGPUBackend`
/// (§5.2.1「取缓冲方式改定」, B2, B6, B7, S1, S5, S6, S9, O2, O3).
public final class TerminalRenderSurface: @unchecked Sendable {
    private static let surfaceIDSequence = OSAllocatedUnfairLock(initialState: UInt64(0))
    private static let submissionIDSequence = OSAllocatedUnfairLock(initialState: UInt64(0))

    public let surfaceID: UInt64
    public let invalidation: TerminalRenderInvalidation
    public let diagnostics: TerminalRenderDiagnostics
    public let sessionGate: TerminalSurfaceSessionGate
    public let layerIsolator: TerminalCrossSessionLayerIsolator
    public var onCrossSessionIsolation: (@Sendable (_ oldSessionID: UInt64, _ newSessionID: UInt64) -> Void)?

    private let accessBinding = TerminalSurfaceRenderAccess()
    let mailbox: TerminalSurfaceMailbox
    private var submitter: TerminalSurfaceSubmitter
    private let rowModel: any TerminalRowModeling
    private let scheduler: TerminalFrameScheduler
    private var gpuBackend: any TerminalGPUBackend
    /// Render-thread-exclusive mutable state (frame, source, scene, pre-prepare cache, flags).
    private let rt: TerminalSurfaceRenderThreadState

    public init(
        rowModel: any TerminalRowModeling, gpuBackend: any TerminalGPUBackend,
        scheduler: TerminalFrameScheduler = TerminalFrameScheduler(),
        presentation: TerminalPresentationState = .default,
        policy: TerminalSurfacePolicyState = .default,
        diagnostics: TerminalRenderDiagnostics = TerminalRenderDiagnostics(),
        layerIsolator: TerminalCrossSessionLayerIsolator = TerminalCrossSessionLayerIsolator()
    ) {
        self.surfaceID = Self.surfaceIDSequence.withLock { $0 &+= 1; return $0 }
        self.rowModel = rowModel; self.gpuBackend = gpuBackend
        self.scheduler = scheduler; self.diagnostics = diagnostics; self.layerIsolator = layerIsolator
        let invalidation = TerminalRenderInvalidation(); self.invalidation = invalidation
        let devGen = gpuBackend.deviceGeneration
        let gate = TerminalSurfaceSessionGate(
            initial: TerminalSurfaceGenerationTuple(sessionID: 0, surfaceGeneration: 1, deviceGeneration: devGen, bindingGeneration: 0)
        )
        self.sessionGate = gate
        let mailbox = TerminalSurfaceMailbox(presentation: presentation, policy: policy, sessionGate: gate, clock: scheduler.clock)
        self.mailbox = mailbox
        self.rt = TerminalSurfaceRenderThreadState(
            presentation: mailbox.latestPresentation, policy: mailbox.latestPolicy, deviceGeneration: devGen
        )
        if !mailbox.latestPolicy.isRenderable { invalidation.setWakeSuppressed(true) }
        self.submitter = TerminalSurfaceSubmitter(
            surfaceID: self.surfaceID, gpuBackend: gpuBackend, mailbox: mailbox, sessionGate: gate,
            diagnostics: diagnostics, invalidation: invalidation, clock: scheduler.clock
        )
        registerBackendWakeHandlers(gpuBackend)
        diagnostics.updateGenerations(surfaceGeneration: 1, deviceGeneration: devGen, bindingGeneration: 0)
    }

    deinit { invalidate() }

    // MARK: - Cross-Thread Public API

    public var latestPresentedSnapshot: TerminalPresentedSnapshot? { mailbox.latestPresentedSnapshot }
    public var onPresentedSnapshot: (@Sendable (TerminalPresentedSnapshot) -> Void)? { get { mailbox.onPresentedSnapshot } set { mailbox.onPresentedSnapshot = newValue } }
    public var activeGenerations: TerminalSurfaceGenerationTuple { sessionGate.current }
    public var recentSubmissionRecords: [TerminalSubmissionCorrelationRecord] { mailbox.recentSubmissionRecords }
    public func submissionRecord(forSubmissionID id: UInt64) -> TerminalSubmissionCorrelationRecord? {
        mailbox.submissionRecord(forSubmissionID: id)
    }

    public func bind(to source: TerminalRenderSource, clearColor: TerminalLinearColor? = nil) { accessBinding.bind(source, color: clearColor, to: self) }
    func bind(to source: any TerminalFrameProviding, clearColor: TerminalLinearColor? = nil) { accessBinding.bind(source, color: clearColor, to: self) }
    public func installLayerSwapDriver(_ driver: any TerminalLayerSwapDriver) { layerIsolator.installDriver(driver) }
    func captureOffscreenOnRenderThread(completion: @escaping @Sendable (Result<TerminalOffscreenCaptureResult?, Error>) -> Void) {
        submitter.captureOffscreenAsync(scene: rt.sceneState.latestScene, cursorBlinkOn: scheduler.cursorBlinkOn, completion: completion)
    }

    func applyBind(
        _ source: any TerminalFrameProviding, clearColor: TerminalLinearColor?, ticket: TerminalRenderAccessTicket? = nil
    ) {
        let result = mailbox.beginBind(source: source, clearColor: clearColor, ticket: ticket)
        guard result.accepted else { return }
        if sessionGate.current.bindingGeneration == result.tuple.bindingGeneration {
            if (result.isCrossSession && result.previousSessionID != 0) || layerIsolator.activeLayerID == 0 {
                _ = layerIsolator.isolateForSessionSwitch(from: result.previousSessionID, to: source.sourceID, clearColor: result.resolvedClearColor)
            } else { layerIsolator.syncSessionWithoutSwap(source.sourceID) }
        }
        result.oldBinding?.unbind()
        let newBinding = source.bind(to: invalidation)
        if mailbox.finishBind(newBinding: newBinding, expectedGeneration: result.tuple.bindingGeneration) { newBinding.unbind(); return }
        syncDiagnosticsGenerations(result.tuple)
        if result.isCrossSession && result.previousSessionID != 0 { onCrossSessionIsolation?(result.previousSessionID, source.sourceID) }
        invalidation.invalidate([.content, .surface])
    }

    public func unbind() { accessBinding.unbind(self) }

    func applyUnbind() {
        let result = mailbox.unbind(diagnostics: diagnostics)
        if result.previousSessionID != 0 && sessionGate.current.bindingGeneration == result.tuple.bindingGeneration {
            _ = layerIsolator.isolateForSessionSwitch(from: result.previousSessionID, to: 0, clearColor: .black)
        }
        result.oldBinding?.unbind()
        syncDiagnosticsGenerations(result.tuple)
        if result.previousSessionID != 0 { onCrossSessionIsolation?(result.previousSessionID, 0) }
        invalidation.invalidate(.surface)
    }

    public func updatePresentation(_ presentation: TerminalPresentationState) {
        let outcome = mailbox.updatePresentation(presentation)
        guard outcome.changed else { return }
        invalidation.invalidate(.presentation)
        if !outcome.isRenderable { diagnostics.recordSuppressedHiddenWakeup() }
    }

    public func updatePolicy(_ policy: TerminalSurfacePolicyState) {
        let outcome = mailbox.updatePolicy(policy)
        guard outcome.changed else { return }
        if outcome.becameNonRenderable { invalidation.invalidateAndSuppress(.surface) }
        else if outcome.becameRenderable { invalidation.unsuppressAndInvalidate(.surface) }
        else if outcome.isRenderable { invalidation.invalidate(.surface) }
        else { invalidation.invalidate(.surface); diagnostics.recordSuppressedHiddenWakeup() }
    }

    public func noteSurfaceChanged() { syncDiagnosticsGenerations(sessionGate.update { $0.surfaceGeneration &+= 1 }); invalidation.invalidate(.surface) }
    public func noteDeviceInvalidated(newDeviceGeneration: UInt64) { syncDiagnosticsGenerations(mailbox.noteDeviceInvalidated(newDeviceGeneration)); invalidation.invalidate(.surface) }
    public func invalidate() {
        accessBinding.unbind(self, closing: true)
        if let scoped = gpuBackend as? any TerminalSurfaceScopedGPUBackend { scoped.unregisterSurfaceWakeHandler(surfaceID: surfaceID) }
        rt.endActiveResumeSignpostIfNeeded(diagnostics: diagnostics); mailbox.close(diagnostics: diagnostics)?.unbind(); invalidation.close()
    }

    // MARK: - Internal Render-Thread Entry Points (O2)

    var currentRefreshPeriod: Duration { scheduler.refreshPeriodDuration(policy: rt.appliedPolicy) }
    var hasWorkForPrePrepare: Bool {
        rt.appliedPolicy.isRenderable && !rt.appliedPolicy.drawableSize.isEmpty && rt.hasPendingRenderWork && rt.prePrepareCache.isEmpty
    }

    func handOffGPUBackend(_ newBackend: any TerminalGPUBackend) {
        guard gpuBackend !== newBackend else { return }
        if let oldScoped = gpuBackend as? any TerminalSurfaceScopedGPUBackend { oldScoped.unregisterSurfaceWakeHandler(surfaceID: surfaceID) }
        gpuBackend = newBackend; submitter.gpuBackend = newBackend
        registerBackendWakeHandlers(newBackend); rt.prePrepareCache.clear()
        let newDevGen = newBackend.deviceGeneration
        rt.flags.lastKnownDeviceGeneration = newDevGen
        let gateTuple = sessionGate.update { $0.deviceGeneration = newDevGen }
        rt.syncSurfaceAndDeviceGenerations(gate: gateTuple, deviceGeneration: newDevGen)
        syncDiagnosticsGenerations(gateTuple)
        scheduler.clearRetryBackoff()
        scheduler.resetSubmissionPacingForNewSurface()
        rt.flags.needsPresentation = rt.flags.hasCompleteFrame || rt.flags.isClearingForSessionSwitch; rt.flags.pendingBlinkOnly = false
        invalidation.invalidate(.surface)
    }

    func prepareWakeup(at instant: ContinuousClock.Instant? = nil) -> TerminalSchedulerDecision {
        let now = instant ?? scheduler.clock.now
        drainControlAndInvalidation(at: now)
        let latestInteraction = mailbox.latestPresentation.interaction
        if latestInteraction != rt.appliedPresentation.interaction,
           scheduler.noteInteraction(latestInteraction, policy: rt.appliedPolicy, at: now) { rt.flags.markBlinkLitIfIdle() }
        if rt.hasPendingRenderWork && rt.flags.pendingWorkReadyTime == nil { rt.flags.pendingWorkReadyTime = now }
        let inFlightFull = mailbox.waitingForInFlightRelease && submitter.surfaceInFlightCount >= gpuBackend.maxInFlightFrames
        let decision = scheduler.evaluate(
            policy: rt.appliedPolicy, interaction: latestInteraction, cursorPresent: rt.cursorIsPresent,
            cursorModeBlinks: rt.frame.modes.cursorBlink, hasPendingWork: rt.hasPendingRenderWork,
            isBlinkOnlyPending: rt.isStrictlyBlinkOnlyPending(contentChanged: false), inFlightFull: inFlightFull, at: now
        )
        if decision.blinkPhaseChanged { rt.flags.markBlinkLitIfIdle(); diagnostics.recordBlinkWakeup() }
        return decision
    }

    @discardableResult
    func prePrepareFrameIfNeeded(at instant: ContinuousClock.Instant? = nil) -> Bool {
        let now = instant ?? scheduler.clock.now
        drainControlAndInvalidation(at: now)
        let targetSize = rt.appliedPolicy.drawableSize
        guard rt.appliedPolicy.isRenderable && !targetSize.isEmpty else { return false }
        let consumed = consumePendingInvalidationAndContent(at: now)
        guard rt.hasPendingWorkExcludingReasons else { return false }
        let inFlightFull = submitter.surfaceInFlightCount >= gpuBackend.maxInFlightFrames
        let decision = evaluateActiveTick(contentChanged: consumed.contentChanged, inFlightFull: inFlightFull, at: now)
        guard !decision.isBackoffActive && !inFlightFull && !decision.isHoldingForEraseCoalescing else { return false }
        return prePrepareResolvedScene(decision: decision, reasons: consumed.reasons, targetSize: targetSize, at: now)
    }

    /// Wakeup entry point (§5.2.1「取缓冲方式改定」): submits discrete updates immediately via `nextDrawable()`
    /// when not yet submitted in the current refresh period; otherwise pre-prepares for the next cadence tick.
    func renderImmediateIfNeeded(drawableSource: any TerminalDrawableProviding, allowPrePrepare: Bool = true, at instant: ContinuousClock.Instant? = nil) -> TerminalSurfaceTickOutcome {
        runRenderStep(cadenceTick: nil, targetSize: drawableSource.drawablePixelSize, acquireTarget: { drawableSource.acquireDrawableIfAvailable() }, drawableSource: drawableSource, allowPrePrepare: allowPrePrepare, at: instant)
    }

    /// Per-window `CADisplayLink` cadence tick entry point (≤ 1 submit/tick, §5.2.1「取缓冲方式改定」).
    func renderCadenceTick(tick: TerminalDisplayCadenceTick, drawableSource: any TerminalDrawableProviding, at instant: ContinuousClock.Instant? = nil) -> TerminalSurfaceTickOutcome {
        runRenderStep(cadenceTick: tick, targetSize: drawableSource.drawablePixelSize, acquireTarget: { drawableSource.acquireDrawableIfAvailable() }, drawableSource: drawableSource, allowPrePrepare: false, at: instant)
    }

    /// Direct test helper injecting a pre-built `TerminalGPURenderTarget` without a drawable provider (O2).
    func renderTick(tick: TerminalDisplayCadenceTick, target: TerminalGPURenderTarget, at instant: ContinuousClock.Instant? = nil) -> TerminalSurfaceTickOutcome {
        runRenderStep(cadenceTick: tick, targetSize: target.pixelSize, acquireTarget: { .acquired(target) }, drawableSource: nil, allowPrePrepare: false, at: instant)
    }

    private func runRenderStep(
        cadenceTick: TerminalDisplayCadenceTick?, targetSize: TerminalPixelSize,
        acquireTarget: () -> TerminalDrawableAcquireResult, drawableSource: (any TerminalDrawableProviding)?,
        allowPrePrepare: Bool, at instant: ContinuousClock.Instant?
    ) -> TerminalSurfaceTickOutcome {
        let now = instant ?? scheduler.clock.now
        if let tick = cadenceTick {
            let period: Duration? = tick.duration > 0 ? .nanoseconds(Int64((tick.duration * 1_000_000_000.0).rounded())) : nil
            scheduler.noteCadenceTick(periodDuration: period, at: now)
        }
        drainControlAndInvalidation(at: now)
        guard rt.appliedPolicy.isRenderable && !targetSize.isEmpty else {
            rt.prePrepareCache.clear(); rt.flags.pendingWorkReadyTime = nil
            return TerminalSurfaceTickOutcome(decision: evaluateIdleScheduler(at: now), shouldPauseDisplayLink: true)
        }
        if !rt.hasPendingRenderWork && rt.prePrepareCache.isEmpty {
            let idle = evaluateIdleScheduler(at: now)
            if !idle.blinkPhaseChanged {
                let pause = !idle.requiresCadenceClock && !invalidation.hasPending
                if cadenceTick != nil && pause { diagnostics.recordIdlePause() }
                return TerminalSurfaceTickOutcome(decision: idle, shouldPauseDisplayLink: pause)
            }
            rt.flags.markBlinkLitIfIdle(); diagnostics.recordBlinkWakeup()
        }
        let waitDuration: Duration?
        if cadenceTick != nil {
            waitDuration = rt.flags.pendingWorkReadyTime.map { $0.duration(to: now) }
            if let waitDuration { diagnostics.recordDisplayLinkWait(waitDuration) }
            rt.flags.pendingWorkReadyTime = nil
        } else { waitDuration = .zero }

        let consumed = consumePendingInvalidationAndContent(at: now)
        let inFlightFull = checkInFlightCapacity(drawableSource: drawableSource)
        let decision = evaluateActiveTick(contentChanged: consumed.contentChanged, inFlightFull: inFlightFull, at: now)
        if decision.isBackoffActive || inFlightFull {
            return TerminalSurfaceTickOutcome(decision: decision, didCopyFrame: consumed.didCopy, shouldPauseDisplayLink: !decision.requiresCadenceClock)
        }
        if cadenceTick == nil && !decision.canSubmitImmediately {
            if rt.hasPendingWorkExcludingReasons && !decision.isHoldingForEraseCoalescing {
                if rt.flags.pendingWorkReadyTime == nil { rt.flags.pendingWorkReadyTime = now }
                if allowPrePrepare && rt.prePrepareCache.isEmpty && !scheduler.isCadenceDrivenContinuous(policy: rt.appliedPolicy, at: now) {
                    _ = prePrepareResolvedScene(decision: decision, reasons: consumed.reasons, targetSize: targetSize, at: now)
                }
            }
            return finishTick(didCopy: consumed.didCopy, didBuild: false, didTransform: false, usedPrePrepared: false, outcome: nil, drawableSource: drawableSource, at: now)
        }
        if cadenceTick == nil { rt.flags.pendingWorkReadyTime = nil }
        return resolvePrepareAcquireAndSubmit(
            consumed: consumed, decision: decision, cadenceTick: cadenceTick, targetSize: targetSize,
            acquireTarget: acquireTarget, drawableSource: drawableSource, waitDuration: waitDuration, at: now
        )
    }

    private func resolvePrepareAcquireAndSubmit(
        consumed: (reasons: RenderInvalidationReasons, didCopy: Bool, contentChanged: Bool),
        decision: TerminalSchedulerDecision, cadenceTick: TerminalDisplayCadenceTick?, targetSize: TerminalPixelSize,
        acquireTarget: () -> TerminalDrawableAcquireResult, drawableSource: (any TerminalDrawableProviding)?,
        waitDuration: Duration?, at now: ContinuousClock.Instant
    ) -> TerminalSurfaceTickOutcome {
        let prep = submitter.resolveAndPrepareScene(
            cache: &rt.prePrepareCache, sceneState: &rt.sceneState, bindingTracker: rt.bindingTracker,
            flags: &rt.flags, rowModel: rowModel, frame: rt.frame, presentation: rt.appliedPresentation,
            decision: decision, reasons: consumed.reasons, targetSize: targetSize, scheduler: scheduler, at: now
        )
        let scene: TerminalRenderScene; let frameContext: TerminalCapturedFrameContext
        let didBuild: Bool; let didTransform: Bool; let isHeldPreErase: Bool; let usedPrePrepared: Bool
        switch prep {
        case .ready(let s, let ctx, let b, let t, let held, let pre):
            scene = s; frameContext = ctx; didBuild = b; didTransform = t; isHeldPreErase = held; usedPrePrepared = pre
        case .noScene(let b, let t):
            return finishTick(didCopy: consumed.didCopy, didBuild: b, didTransform: t, usedPrePrepared: false, outcome: nil, drawableSource: drawableSource, at: now)
        case .failed(let outcome, let b, let t, let isDevInvalid, _):
            if isDevInvalid { syncDeviceInvalidation(newGeneration: gpuBackend.deviceGeneration, invalidateSurface: true) }
            return finishTick(didCopy: consumed.didCopy, didBuild: b, didTransform: t, usedPrePrepared: false, outcome: outcome, drawableSource: drawableSource, at: now)
        }

        switch acquireTarget() {
        case .acquired(let target):
            let outcome = submitResolvedScene(
                scene, frameContext: frameContext, isHeldPreErase: isHeldPreErase, decision: decision, cadenceTick: cadenceTick,
                target: target, releaseSlot: drawableSource?.slotRelease(for: target), waitDuration: waitDuration, at: now
            )
            return finishTick(didCopy: consumed.didCopy, didBuild: didBuild, didTransform: didTransform, usedPrePrepared: usedPrePrepared, outcome: outcome, drawableSource: drawableSource, at: now)
        case .inFlightDrawablesFull:
            if !isHeldPreErase { rt.prePrepareCache.store(scene: scene, context: frameContext, targetSize: targetSize) }
            mailbox.waitingForInFlightRelease = true
            if let ds = drawableSource, ds.inFlightDrawableCount < ds.maximumDrawableCount {
                mailbox.waitingForInFlightRelease = false; invalidation.invalidate(.retry)
            }
            return finishTick(didCopy: consumed.didCopy, didBuild: didBuild, didTransform: didTransform, usedPrePrepared: usedPrePrepared, outcome: .skipped(reason: .inFlightLimitReached), drawableSource: drawableSource, at: now)
        case .unavailable:
            let returnedAt = scheduler.clock.now // nextDrawable() can outlast the retry delay.
            if !isHeldPreErase { rt.prePrepareCache.store(scene: scene, context: frameContext, targetSize: targetSize) }
            diagnostics.recordFailedSubmission(isRetry: true); _ = scheduler.recordTransientFailure(at: returnedAt)
            return finishTick(didCopy: consumed.didCopy, didBuild: didBuild, didTransform: didTransform, usedPrePrepared: usedPrePrepared, outcome: .retryableFailure(reason: .drawableUnavailable), drawableSource: drawableSource, at: returnedAt)
        case .drawableSizeZero:
            rt.prePrepareCache.clear()
            return TerminalSurfaceTickOutcome(decision: evaluateIdleScheduler(at: now), didCopyFrame: consumed.didCopy, shouldPauseDisplayLink: true)
        }
    }

    @discardableResult
    private func prePrepareResolvedScene(
        decision: TerminalSchedulerDecision, reasons: RenderInvalidationReasons, targetSize: TerminalPixelSize, at now: ContinuousClock.Instant
    ) -> Bool {
        let prep = submitter.resolveAndPrepareScene(
            cache: &rt.prePrepareCache, sceneState: &rt.sceneState, bindingTracker: rt.bindingTracker,
            flags: &rt.flags, rowModel: rowModel, frame: rt.frame, presentation: rt.appliedPresentation,
            decision: decision, reasons: reasons, targetSize: targetSize, scheduler: scheduler, at: now
        )
        switch prep {
        case .ready(let scene, let ctx, _, _, let isHeldPreErase, _):
            guard !isHeldPreErase else { return false }
            rt.prePrepareCache.store(scene: scene, context: ctx, targetSize: targetSize)
            if rt.flags.pendingWorkReadyTime == nil { rt.flags.pendingWorkReadyTime = now }
            diagnostics.recordPrePreparedFrame(); return true
        case .failed(_, _, _, let isDevInvalid, _):
            if isDevInvalid { syncDeviceInvalidation(newGeneration: gpuBackend.deviceGeneration, invalidateSurface: true) }
            rt.prePrepareCache.clear(); return false
        case .noScene: return false
        }
    }

    private func checkInFlightCapacity(drawableSource: (any TerminalDrawableProviding)?) -> Bool {
        let isFull = { self.submitter.surfaceInFlightCount >= self.gpuBackend.maxInFlightFrames
            || (drawableSource.map { $0.inFlightDrawableCount >= $0.maximumDrawableCount } ?? false) }
        guard isFull() else { return false }
        mailbox.waitingForInFlightRelease = true
        if !isFull() { mailbox.waitingForInFlightRelease = false; return false }
        return true
    }

    private func finishTick(
        didCopy: Bool, didBuild: Bool, didTransform: Bool, usedPrePrepared: Bool,
        outcome: TerminalGPUSubmissionOutcome?, drawableSource: (any TerminalDrawableProviding)?, at now: ContinuousClock.Instant
    ) -> TerminalSurfaceTickOutcome {
        let inFlightFull = mailbox.waitingForInFlightRelease && (
            submitter.surfaceInFlightCount >= gpuBackend.maxInFlightFrames
                || (drawableSource.map { $0.inFlightDrawableCount >= $0.maximumDrawableCount } ?? false)
        )
        let post = scheduler.evaluate(
            policy: rt.appliedPolicy, interaction: rt.appliedPresentation.interaction,
            cursorPresent: rt.cursorIsPresent, cursorModeBlinks: rt.frame.modes.cursorBlink,
            hasPendingWork: rt.hasPendingRenderWork, isBlinkOnlyPending: rt.isStrictlyBlinkOnlyPending(contentChanged: false),
            inFlightFull: inFlightFull, at: now
        )
        let pause = !post.requiresCadenceClock && !invalidation.hasPending
        if pause && outcome != nil { diagnostics.recordIdlePause() }
        return TerminalSurfaceTickOutcome(
            decision: post, didCopyFrame: didCopy, didBuildScene: didBuild, didTransformOnly: didTransform,
            usedPrePreparedScene: usedPrePrepared, submissionOutcome: outcome, shouldPauseDisplayLink: pause
        )
    }

    private func evaluateIdleScheduler(at now: ContinuousClock.Instant) -> TerminalSchedulerDecision {
        scheduler.evaluate(
            policy: rt.appliedPolicy, interaction: rt.appliedPresentation.interaction,
            cursorPresent: rt.cursorIsPresent, cursorModeBlinks: rt.frame.modes.cursorBlink, hasPendingWork: false, at: now
        )
    }

    private func consumePendingInvalidationAndContent(at now: ContinuousClock.Instant) -> (reasons: RenderInvalidationReasons, didCopy: Bool, contentChanged: Bool) {
        let reasons = rt.flags.accumulatedReasons; rt.flags.accumulatedReasons = []
        rt.applyPendingPresentationDelta(next: mailbox.latestPresentation, scheduler: scheduler, at: now)
        if reasons.contains(.surface) { rt.flags.markNeedsPresentation(effective: false); rt.prePrepareCache.clear() }
        var didCopy = false; var contentChanged = false
        if reasons.contains(.content), let source = rt.boundSource {
            let capture = TerminalBoundFrameCapture(
                source: source, context: rt.bindingTracker.captureContext(deviceGeneration: rt.flags.lastKnownDeviceGeneration)
            )
            switch capture.executeValidatedCopy(into: &rt.frame, gate: sessionGate, copy: { submitter.copyFrameWithDiagnostics(from: $0, into: &$1) }) {
            case .copied(let changed, let ctx):
                didCopy = true; contentChanged = changed
                if changed { rt.recordCopiedContent(context: ctx, scheduler: scheduler, at: now) }
            case .invalidatedBeforeCopy, .invalidatedDuringCopy:
                rt.resetAfterInvalidatedCopy()
            }
        }
        return (reasons, didCopy, contentChanged)
    }

    private func evaluateActiveTick(contentChanged: Bool, inFlightFull: Bool, at now: ContinuousClock.Instant) -> TerminalSchedulerDecision {
        let decision = scheduler.evaluate(
            policy: rt.appliedPolicy, interaction: rt.appliedPresentation.interaction,
            cursorPresent: rt.cursorIsPresent, cursorModeBlinks: rt.frame.modes.cursorBlink,
            hasPendingWork: rt.hasPendingWorkExcludingReasons,
            isBlinkOnlyPending: rt.isStrictlyBlinkOnlyPending(contentChanged: contentChanged),
            inFlightFull: inFlightFull, at: now
        )
        if decision.blinkPhaseChanged { rt.flags.markBlinkLitIfIdle(); diagnostics.recordBlinkWakeup() }
        return decision
    }

    private func registerBackendWakeHandlers(_ backend: any TerminalGPUBackend) {
        guard let scoped = backend as? any TerminalSurfaceScopedGPUBackend else { return }
        let gate = sessionGate; let inv = invalidation
        scoped.registerSurfaceWakeHandler(
            surfaceID: surfaceID, activeSessionID: { [weak gate] in gate?.current.sessionID ?? 0 },
            onAsyncImageReady: { [weak inv] in inv?.invalidate(.surface) }
        )
        scoped.registerDeviceInvalidationHandler(surfaceID: surfaceID) { [weak self] newGen in self?.noteDeviceInvalidated(newDeviceGeneration: newGen) }
        scoped.registerSurfacePreCommitGate(surfaceID: surfaceID, gate: layerIsolator.makePreCommitGate(sessionGate: sessionGate))
    }

    private func submitResolvedScene(
        _ scene: TerminalRenderScene, frameContext: TerminalCapturedFrameContext, isHeldPreErase: Bool,
        decision: TerminalSchedulerDecision, cadenceTick: TerminalDisplayCadenceTick?, target: TerminalGPURenderTarget,
        releaseSlot: (@Sendable () -> Void)?, waitDuration: Duration?, at now: ContinuousClock.Instant
    ) -> TerminalGPUSubmissionOutcome {
        let submissionID = Self.submissionIDSequence.withLock { $0 &+= 1; return $0 }
        let effective = rt.flags.needsEffectiveContentMark && !rt.flags.pendingBlinkOnly && !rt.flags.isClearingForSessionSwitch && !isHeldPreErase
        let ctx = TerminalSurfaceSubmitter.SubmitContext(
            scene: scene, frameContext: frameContext, cursorBlinkOn: decision.cursorBlinkOn, target: target, cadenceTick: cadenceTick,
            interaction: rt.appliedPresentation.interaction, inputEventMediaTime: mailbox.lastInputEventMediaTime,
            displayLinkWaitDuration: waitDuration, isEffectiveContentChange: effective,
            isClearingForSessionSwitch: rt.flags.isClearingForSessionSwitch, submissionID: submissionID,
            skipResourcePrepare: true
        )
        let (outcome, shouldBackoff, fatalStop) = submitter.prepareAndSubmit(
            ctx,
            // A submitted frame owns its slot until GPU completion, even if the surface dies.
            // Return it before waking a waiter. Presentation may never be reported.
            onComplete: { [weak self] event in releaseSlot?(); self?.handleGPUCompletion(event) },
            onPresented: { [weak self] event in self?.handleGPUPresented(event) },
            onNonScreenComplete: { [weak self] event in self?.handleNonScreenCompletion(event) }
        )
        switch outcome {
        case .submitted:
            rt.flags.lastSubmittedID = submissionID
            rt.flags.needsPresentation = decision.isHoldingForEraseCoalescing && rt.sceneState.deferredFrameNeedsBuild
            if !rt.flags.needsPresentation {
                rt.flags.needsEffectiveContentMark = false; rt.flags.pendingBlinkOnly = false
                scheduler.markFrameSubmitted(armWatchdog: mailbox.hasUnpresentedTarget, at: now)
            }
        default:
            releaseSlot?() // No command buffer was committed, so there will be no completion.
            if case .deviceInvalidated = outcome { syncDeviceInvalidation(newGeneration: gpuBackend.deviceGeneration, invalidateSurface: true) }
            if shouldBackoff { _ = scheduler.recordTransientFailure(at: now) }
            if fatalStop { rt.flags.needsPresentation = false }
        }
        return outcome
    }

    private func drainControlAndInvalidation(at now: ContinuousClock.Instant) {
        rt.flags.accumulatedReasons.formUnion(invalidation.takePending())
        let control = mailbox.drainControl()
        if let rebind = control.rebind { rt.applySourceRebind(rebind, gpuBackend: gpuBackend, rowModel: rowModel, scheduler: scheduler, diagnostics: diagnostics) }
        let backendDeviceGen = control.deviceGeneration ?? gpuBackend.deviceGeneration
        if backendDeviceGen != rt.flags.lastKnownDeviceGeneration {
            syncDeviceInvalidation(newGeneration: backendDeviceGen, invalidateSurface: false); rt.flags.accumulatedReasons.insert(.surface)
        }
        rt.syncSurfaceAndDeviceGenerations(gate: sessionGate.current, deviceGeneration: rt.flags.lastKnownDeviceGeneration)
        if control.completedSuccessID > rt.flags.lastProcessedCompletedSuccessID { rt.flags.lastProcessedCompletedSuccessID = control.completedSuccessID; scheduler.markCompletionSucceeded() }
        if rt.flags.lastSubmittedID > 0 && (!mailbox.hasUnpresentedTarget || mailbox.lastPresentedSubmissionID >= rt.flags.lastSubmittedID) {
            scheduler.noteLatestSubmissionPresented()
        } else if rt.flags.lastSubmittedID > 0 && scheduler.consumeExpiredPresentationWatchdog(at: now) {
            if mailbox.hasActiveGPUWork { scheduler.armPresentationWatchdog(at: now) }
            else if let recovery = mailbox.handleMissingPresentationWatchdog(upToSubmissionID: rt.flags.lastSubmittedID, now: now, diagnostics: diagnostics) {
                rt.flags.markNeedsPresentation(effective: recovery.wasEffective); rt.prePrepareCache.clear()
                if let dl = recovery.retryDeadline { scheduler.setDroppedPresentationBackoff(until: dl) }
                else { scheduler.clearDroppedPresentationBackoff(); scheduler.noteLatestSubmissionPresented(); scheduler.noteDiscreteWake(at: now) }
            }
        }
        if control.asyncFailureID > rt.flags.lastProcessedAsyncFailureID {
            rt.flags.lastProcessedAsyncFailureID = control.asyncFailureID
            if control.asyncFailureID >= rt.flags.lastSubmittedID && control.asyncFailureID > mailbox.lastCompletedSuccessSubmissionID {
                rt.flags.markNeedsPresentation(effective: false); rt.prePrepareCache.clear(); diagnostics.recordRetryAttempt(); _ = scheduler.recordTransientFailure(at: now)
            }
        }
        if control.droppedPresentationRetry {
            rt.flags.markNeedsPresentation(effective: control.droppedPresentationWasEffective); rt.prePrepareCache.clear()
            scheduler.setDroppedPresentationBackoff(until: control.droppedPresentationBackoffDeadline)
            if control.droppedPresentationBackoffDeadline == nil { scheduler.noteDiscreteWake(at: now) }
        }
        if control.policy != rt.appliedPolicy {
            rt.applyPolicyChange(next: control.policy, hasUnpresentedTarget: control.hasUnpresentedTarget, scheduler: scheduler, diagnostics: diagnostics, at: now)
        }
    }

    private func handleGPUCompletion(_ event: TerminalGPUCompletionEvent) { if mailbox.handleGPUCompletion(event, diagnostics: diagnostics) { invalidation.invalidate(.retry) } }
    private func handleNonScreenCompletion(_ event: TerminalGPUNonScreenCompletionEvent) { mailbox.handleNonScreenCompletion(event, diagnostics: diagnostics) }
    private func handleGPUPresented(_ event: TerminalGPUPresentedEvent) {
        let outcome = mailbox.handleGPUPresented(event, presentedAt: scheduler.clock.now, diagnostics: diagnostics)
        if outcome.didRealPresent { rt.endActiveResumeSignpostIfNeeded(diagnostics: diagnostics) }
        if outcome.shouldWakeRetry { invalidation.invalidate(.retry) }
    }
    private func syncDeviceInvalidation(newGeneration: UInt64, invalidateSurface: Bool) {
        rt.flags.lastKnownDeviceGeneration = newGeneration
        let gateTuple = sessionGate.update { $0.deviceGeneration = newGeneration }
        rt.syncSurfaceAndDeviceGenerations(gate: gateTuple, deviceGeneration: newGeneration)
        syncDiagnosticsGenerations(gateTuple)
        scheduler.clearRetryBackoff(); rt.prePrepareCache.clear()
        rt.flags.needsPresentation = rt.flags.hasCompleteFrame || rt.flags.isClearingForSessionSwitch; rt.flags.pendingBlinkOnly = false
        if invalidateSurface { invalidation.invalidate(.surface) }
    }
    private func syncDiagnosticsGenerations(_ tuple: TerminalSurfaceGenerationTuple) {
        diagnostics.updateGenerations(surfaceGeneration: tuple.surfaceGeneration, deviceGeneration: tuple.deviceGeneration, bindingGeneration: tuple.bindingGeneration)
    }
}
