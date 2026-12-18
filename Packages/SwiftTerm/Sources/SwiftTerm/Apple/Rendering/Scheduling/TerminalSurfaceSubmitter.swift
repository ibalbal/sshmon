import Foundation
import os

/// Encapsulates GPU resource preparation, submission token stamping, O3 correlation assembly,
/// and GPU completion/presentation/non-screen callback forwarding for `TerminalRenderSurface`.
struct TerminalSurfaceSubmitter {
    let surfaceID: UInt64
    var gpuBackend: any TerminalGPUBackend
    let mailbox: TerminalSurfaceMailbox
    let sessionGate: TerminalSurfaceSessionGate
    let diagnostics: TerminalRenderDiagnostics
    let invalidation: TerminalRenderInvalidation
    let clock: any TerminalRenderClock

    var surfaceInFlightCount: Int {
        if let scoped = gpuBackend as? any TerminalSurfaceScopedGPUBackend {
            return scoped.inFlightCount(forSurfaceID: surfaceID)
        }
        return mailbox.surfaceInFlightCount
    }

    struct SubmitContext {
        let scene: TerminalRenderScene
        let frameContext: TerminalCapturedFrameContext
        let cursorBlinkOn: Bool
        let target: TerminalGPURenderTarget
        let cadenceTick: TerminalDisplayCadenceTick?
        let interaction: TerminalInteractionPresentation
        let inputEventMediaTime: CFTimeInterval?
        let displayLinkWaitDuration: Duration?
        let isEffectiveContentChange: Bool
        let isClearingForSessionSwitch: Bool
        let submissionID: UInt64
        let skipResourcePrepare: Bool
        let drawableSlotRelease: OnceDrawableSlotRelease?
    }

    struct PresentationDelta {
        let needsFullBuild: Bool
        let transformOnly: Bool
    }

    static func classifyPresentationDelta(
        previous prev: TerminalPresentationState,
        next: TerminalPresentationState
    ) -> PresentationDelta {
        let fullBuild = prev.layout != next.layout
            || prev.appearance != next.appearance
            || prev.accessibility != next.accessibility
            || prev.interaction.isFocused != next.interaction.isFocused
            || prev.interaction.ime != next.interaction.ime
            || prev.interaction.hoveredLink != next.interaction.hoveredLink
            || prev.interaction.linkModifierActive != next.interaction.linkModifierActive
        if fullBuild {
            return PresentationDelta(needsFullBuild: true, transformOnly: false)
        }
        if prev.transform != next.transform {
            return PresentationDelta(needsFullBuild: false, transformOnly: true)
        }
        return PresentationDelta(needsFullBuild: false, transformOnly: false)
    }

    func buildSceneWithDiagnostics(
        rowModel: any TerminalRowModeling,
        frame: TerminalRenderFrame,
        presentation: TerminalPresentationState,
        targetSize: TerminalPixelSize,
        sessionID: UInt64,
        bindingGeneration: UInt64,
        sceneRevision: UInt64
    ) -> TerminalRenderScene {
        let shapeState = diagnostics.signposter.beginInterval(.rowShape)
        let shapeStart = clock.now
        var effectivePresentation = presentation
        if effectivePresentation.transform.drawableSize != targetSize {
            effectivePresentation.transform.drawableSize = targetSize
        }
        var built = rowModel.buildScene(
            frame: frame,
            presentation: effectivePresentation,
            sessionID: sessionID,
            bindingGeneration: bindingGeneration,
            sceneRevision: sceneRevision
        )
        built.renderTicket = frame.renderTicket
        let shapeEnd = clock.now
        diagnostics.signposter.endInterval(.rowShape, shapeState)
        diagnostics.recordRowModel(metrics: rowModel.metrics, shapeDuration: shapeStart.duration(to: shapeEnd))
        return built
    }

    func copyFrameWithDiagnostics(
        from source: any TerminalFrameProviding,
        into frame: inout TerminalRenderFrame
    ) -> Bool {
        let waitState = diagnostics.signposter.beginInterval(.viewportLockWait)
        let beginCopy = clock.now
        var lockAcquired = beginCopy
        var lockReleased = beginCopy
        var copyInterval: OSSignpostIntervalState?
        let changed = source.copyFrame(
            into: &frame,
            onLock: {
                lockAcquired = clock.now
                diagnostics.signposter.endInterval(.viewportLockWait, waitState)
                copyInterval = diagnostics.signposter.beginInterval(.frameCopy)
            },
            onUnlock: {
                lockReleased = clock.now
                if let copyInterval { diagnostics.signposter.endInterval(.frameCopy, copyInterval) }
            }
        )
        let copyDone = clock.now
        if copyInterval == nil { diagnostics.signposter.endInterval(.viewportLockWait, waitState) }
        diagnostics.recordCopy(
            changed: changed, copiedLines: frame.dirtyLines.count,
            lockWait: beginCopy.duration(to: lockAcquired),
            lockHold: lockAcquired.duration(to: lockReleased),
            totalCopy: beginCopy.duration(to: copyDone)
        )
        return changed
    }

    func prepareResourcesWithDiagnostics(for scene: TerminalRenderScene) -> TerminalResourcePrepareResult {
        let prepState = diagnostics.signposter.beginInterval(.prepareTextures)
        let prepStart = clock.now
        let prepResult = gpuBackend.prepareResources(for: scene)
        let prepEnd = clock.now
        diagnostics.signposter.endInterval(.prepareTextures, prepState)
        if case .ready(let atlasGen, let glyphBytes, let imageBytes) = prepResult {
            diagnostics.recordResourcePrepare(
                atlasGeneration: atlasGen, glyphAtlasBytes: glyphBytes,
                imageTextureBytes: imageBytes, duration: prepStart.duration(to: prepEnd)
            )
        }
        return prepResult
    }

    func prepareAndSubmit(
        _ context: SubmitContext,
        onComplete: @escaping @Sendable (TerminalGPUCompletionEvent) -> Void,
        onPresented: @escaping @Sendable (TerminalGPUPresentedEvent) -> Void,
        onNonScreenComplete: @escaping @Sendable (TerminalGPUNonScreenCompletionEvent) -> Void
    ) -> (outcome: TerminalGPUSubmissionOutcome, shouldBackoff: Bool, fatalStop: Bool) {
        let frameContext = context.frameContext
        guard frameContext.matchesScene(context.scene), frameContext.isStillEligible(against: sessionGate) else {
            context.drawableSlotRelease?.releaseOnce()
            return (.skipped(reason: .staleSession), false, false)
        }
        if !context.skipResourcePrepare {
            switch prepareResourcesWithDiagnostics(for: context.scene) {
            case .ready: break
            case .retryableFailure(let reason):
                context.drawableSlotRelease?.releaseOnce(); diagnostics.recordFailedSubmission(isRetry: true)
                return (.retryableFailure(reason: reason), true, false)
            case .deviceInvalidated:
                context.drawableSlotRelease?.releaseOnce(); return (.deviceInvalidated, false, false)
            case .fatalShaderError(let message):
                context.drawableSlotRelease?.releaseOnce(); diagnostics.recordFailedSubmission()
                return (.fatalError(message), false, true)
            }
        }
        guard frameContext.deviceGeneration == gpuBackend.deviceGeneration else {
            context.drawableSlotRelease?.releaseOnce(); return (.deviceInvalidated, false, false)
        }
        let token = frameContext.makeSubmissionToken(sceneRevision: context.scene.revision, submissionID: context.submissionID)
        guard sessionGate.isEligible(token) else {
            context.drawableSlotRelease?.releaseOnce(); return (.skipped(reason: .staleSession), false, false)
        }

        let encodeState = diagnostics.signposter.beginInterval(.metalEncode)
        let encodeStart = clock.now
        // B7: capture submit timestamp immediately around GPU submission (backend overwrites at exact commit()).
        let submitInstant = clock.now
        let submitMedia = clock.mediaTime
        let correlation = TerminalPresentationCorrelation(
            submissionID: context.submissionID,
            sourceID: token.sessionID,
            inputEventSequence: context.interaction.lastInputEventSequence,
            contentRevision: context.scene.contentRevision,
            interactionRevision: context.scene.interactionRevision,
            layoutRevision: context.scene.layoutRevision,
            appearanceRevision: context.scene.appearanceRevision,
            transformRevision: context.scene.transformRevision,
            sceneRevision: context.scene.revision,
            bindingGeneration: token.bindingGeneration,
            surfaceGeneration: token.surfaceGeneration,
            deviceGeneration: token.deviceGeneration,
            submittedTime: submitInstant,
            submittedMediaTime: submitMedia,
            inputEventMediaTime: context.isClearingForSessionSwitch ? nil : context.inputEventMediaTime,
            displayLinkCallbackMediaTime: context.cadenceTick.flatMap { $0.timestamp > 0 ? $0.timestamp : nil },
            displayLinkTargetPresentationTime: context.cadenceTick.flatMap { $0.targetTimestamp > 0 ? $0.targetTimestamp : nil },
            displayLinkWaitDuration: context.displayLinkWaitDuration,
            isEffectiveContentChange: context.isEffectiveContentChange
        )

        let gpuSp = diagnostics.signposter.beginInterval(.gpuComplete)
        let presSp = diagnostics.signposter.beginInterval(.presented)
        mailbox.recordInFlightSubmission(
            token: token,
            correlation: correlation,
            ticket: context.scene.renderTicket,
            snapshot: context.isClearingForSessionSwitch ? nil : context.scene.presentedSnapshot,
            isCrossSessionClear: context.isClearingForSessionSwitch,
            submitTime: submitInstant,
            gpuSignpost: gpuSp,
            presentSignpost: presSp,
            drawableSlotRelease: context.drawableSlotRelease
        )

        let outcome: TerminalGPUSubmissionOutcome
        if let scoped = gpuBackend as? any TerminalSurfaceScopedGPUBackend {
            outcome = scoped.submit(
                surfaceID: surfaceID, scene: context.scene, cursorBlinkOn: context.cursorBlinkOn,
                token: token, correlation: correlation, target: context.target,
                onComplete: onComplete, onPresented: onPresented, onNonScreenComplete: onNonScreenComplete
            )
        } else {
            outcome = gpuBackend.submit(
                scene: context.scene, cursorBlinkOn: context.cursorBlinkOn,
                token: token, correlation: correlation, target: context.target,
                onComplete: onComplete, onPresented: onPresented, onNonScreenComplete: onNonScreenComplete
            )
        }
        let encodeEnd = clock.now
        diagnostics.signposter.endInterval(.metalEncode, encodeState)

        switch outcome {
        case .submitted:
            mailbox.waitingForInFlightRelease = false
            diagnostics.recordSubmission(
                encodeDuration: encodeStart.duration(to: encodeEnd),
                inFlightFrames: surfaceInFlightCount,
                maxInFlightFrames: gpuBackend.maxInFlightFrames
            )
            return (outcome, false, false)
        case .skipped(let reason):
            mailbox.removeInFlightSubmission(submissionID: context.submissionID, diagnostics: diagnostics)
            if reason == .inFlightLimitReached {
                mailbox.waitingForInFlightRelease = true
                if surfaceInFlightCount < gpuBackend.maxInFlightFrames {
                    mailbox.waitingForInFlightRelease = false
                    invalidation.invalidate(.retry)
                }
            }
            return (outcome, false, false)
        case .retryableFailure:
            mailbox.removeInFlightSubmission(submissionID: context.submissionID, diagnostics: diagnostics)
            diagnostics.recordFailedSubmission(isRetry: true)
            return (outcome, true, false)
        case .deviceInvalidated:
            mailbox.removeInFlightSubmission(submissionID: context.submissionID, diagnostics: diagnostics)
            return (outcome, false, false)
        case .fatalError:
            mailbox.removeInFlightSubmission(submissionID: context.submissionID, diagnostics: diagnostics)
            diagnostics.recordFailedSubmission()
            return (outcome, false, true)
        }
    }

    func applyTransformWithDiagnostics(
        rowModel: any TerminalRowModeling,
        to scene: TerminalRenderScene,
        baseTransform: TerminalTransformPresentation,
        targetSize: TerminalPixelSize,
        sceneRevision: UInt64
    ) -> TerminalRenderScene {
        var transform = baseTransform
        transform.drawableSize = targetSize
        var updated = rowModel.updateTransform(for: scene, transform: transform, sceneRevision: sceneRevision)
        updated.renderTicket = scene.renderTicket
        return updated
    }

    struct ResolvedScene {
        let scene: TerminalRenderScene?
        let context: TerminalCapturedFrameContext?
        let didBuild: Bool
        let didTransform: Bool
        let isHeldPreErase: Bool
    }

    struct SceneResolveState {
        var latestScene: TerminalRenderScene?
        var latestSceneContext: TerminalCapturedFrameContext?
        var heldPreEraseScene: TerminalRenderScene?
        var heldPreEraseContext: TerminalCapturedFrameContext?
        var deferredFrameNeedsBuild: Bool = false
        var pendingPresentationNeedsFullBuild: Bool = false
        var pendingPresentationTransformOnly: Bool = false
        var nextSceneRevision: UInt64 = 1

        mutating func allocateSceneRevision() -> UInt64 {
            let rev = nextSceneRevision; nextSceneRevision &+= 1; return rev
        }

        mutating func syncSurfaceAndDeviceGenerations(
            sessionID: UInt64, bindingGeneration: UInt64, surfaceGeneration: UInt64, deviceGeneration: UInt64
        ) {
            if let ctx = latestSceneContext, ctx.sourceID == sessionID, ctx.bindingGeneration == bindingGeneration {
                latestSceneContext = ctx.withSurfaceAndDeviceGenerations(surfaceGeneration: surfaceGeneration, deviceGeneration: deviceGeneration)
            }
            if let ctx = heldPreEraseContext, ctx.sourceID == sessionID, ctx.bindingGeneration == bindingGeneration {
                heldPreEraseContext = ctx.withSurfaceAndDeviceGenerations(surfaceGeneration: surfaceGeneration, deviceGeneration: deviceGeneration)
            }
        }

        mutating func resetForClear() {
            latestScene = nil; latestSceneContext = nil
            heldPreEraseScene = nil; heldPreEraseContext = nil
            deferredFrameNeedsBuild = false; pendingPresentationNeedsFullBuild = false; pendingPresentationTransformOnly = false
        }
    }

    func resolveScene(
        state: inout SceneResolveState, bindingTracker: TerminalRenderBindingTracker,
        rowModel: any TerminalRowModeling, frame: TerminalRenderFrame, hasCompleteFrame: Bool,
        isClearingForSessionSwitch: Bool, sessionSwitchClearColor: TerminalLinearColor?,
        presentation: TerminalPresentationState, decision: TerminalSchedulerDecision,
        reasons: RenderInvalidationReasons, targetSize: TerminalPixelSize
    ) -> ResolvedScene {
        if isClearingForSessionSwitch && !hasCompleteFrame {
            let clearCtx = bindingTracker.captureContext(deviceGeneration: gpuBackend.deviceGeneration, isCrossSessionClear: true)
            guard clearCtx.sourceID != 0, clearCtx.isStillEligible(against: sessionGate) else {
                return ResolvedScene(scene: nil, context: nil, didBuild: false, didTransform: false, isHeldPreErase: false)
            }
            let rev = state.allocateSceneRevision()
            var clearScene = makeTerminalCrossSessionClearScene(
                context: clearCtx, sceneRevision: rev, drawableSize: targetSize,
                presentation: presentation, clearColorOverride: sessionSwitchClearColor
            )
            clearScene.renderTicket = frame.renderTicket
            return ResolvedScene(scene: clearScene, context: clearCtx, didBuild: false, didTransform: false, isHeldPreErase: false)
        }
        if decision.isHoldingForEraseCoalescing {
            guard let held = state.heldPreEraseScene, let heldCtx = state.heldPreEraseContext,
                  heldCtx.matchesScene(held), heldCtx.isStillEligible(against: sessionGate) else {
                return ResolvedScene(scene: nil, context: nil, didBuild: false, didTransform: false, isHeldPreErase: true)
            }
            if held.layout.drawableSize != targetSize || state.pendingPresentationTransformOnly {
                let rev = state.allocateSceneRevision()
                let clipped = applyTransformWithDiagnostics(
                    rowModel: rowModel, to: held, baseTransform: presentation.transform, targetSize: targetSize, sceneRevision: rev
                )
                guard heldCtx.isStillEligible(against: sessionGate) else {
                    return ResolvedScene(scene: nil, context: nil, didBuild: false, didTransform: false, isHeldPreErase: true)
                }
                state.heldPreEraseScene = clipped; state.pendingPresentationTransformOnly = false
                return ResolvedScene(scene: clipped, context: heldCtx, didBuild: false, didTransform: true, isHeldPreErase: true)
            }
            let scene: TerminalRenderScene? = (reasons.contains(.surface) || decision.blinkPhaseChanged) ? held : nil
            return ResolvedScene(scene: scene, context: scene != nil ? heldCtx : nil, didBuild: false, didTransform: false, isHeldPreErase: true)
        }
        guard hasCompleteFrame, let provenance = bindingTracker.frameProvenance,
              provenance.isStillEligible(against: sessionGate) else {
            return ResolvedScene(scene: nil, context: nil, didBuild: false, didTransform: false, isHeldPreErase: false)
        }
        state.heldPreEraseScene = nil; state.heldPreEraseContext = nil
        if state.deferredFrameNeedsBuild || state.pendingPresentationNeedsFullBuild || state.latestScene == nil {
            let rev = state.allocateSceneRevision()
            let built = buildSceneWithDiagnostics(
                rowModel: rowModel, frame: frame, presentation: presentation, targetSize: targetSize,
                sessionID: provenance.sourceID, bindingGeneration: provenance.bindingGeneration, sceneRevision: rev
            )
            guard provenance.isStillEligible(against: sessionGate) else {
                return ResolvedScene(scene: nil, context: nil, didBuild: false, didTransform: false, isHeldPreErase: false)
            }
            state.latestScene = built; state.latestSceneContext = provenance
            state.deferredFrameNeedsBuild = false; state.pendingPresentationNeedsFullBuild = false; state.pendingPresentationTransformOnly = false
            return ResolvedScene(scene: built, context: provenance, didBuild: true, didTransform: false, isHeldPreErase: false)
        }
        guard let existing = state.latestScene, let existingCtx = state.latestSceneContext,
              existingCtx.matchesScene(existing), existingCtx.isStillEligible(against: sessionGate) else {
            return ResolvedScene(scene: nil, context: nil, didBuild: false, didTransform: false, isHeldPreErase: false)
        }
        if state.pendingPresentationTransformOnly || existing.layout.drawableSize != targetSize {
            let rev = state.allocateSceneRevision()
            let updated = applyTransformWithDiagnostics(
                rowModel: rowModel, to: existing, baseTransform: presentation.transform, targetSize: targetSize, sceneRevision: rev
            )
            guard existingCtx.isStillEligible(against: sessionGate) else {
                return ResolvedScene(scene: nil, context: nil, didBuild: false, didTransform: false, isHeldPreErase: false)
            }
            state.latestScene = updated; state.pendingPresentationTransformOnly = false
            return ResolvedScene(scene: updated, context: existingCtx, didBuild: false, didTransform: true, isHeldPreErase: false)
        }
        return ResolvedScene(scene: existing, context: existingCtx, didBuild: false, didTransform: false, isHeldPreErase: false)
    }

    enum PreparedSceneResult {
        case ready(scene: TerminalRenderScene, context: TerminalCapturedFrameContext, didBuild: Bool, didTransform: Bool, isHeldPreErase: Bool, usedPrePrepared: Bool)
        case noScene(didBuild: Bool, didTransform: Bool)
        case failed(outcome: TerminalGPUSubmissionOutcome, didBuild: Bool, didTransform: Bool, isDeviceInvalidated: Bool, isFatal: Bool)
    }

    /// Resolves a scene (preferring `prePrepareCache` when fresh) and prepares GPU resources BEFORE
    /// acquiring a scarce `CAMetalDrawable`, minimizing drawable hold duration (§5.2.1 / B4).
    func resolveAndPrepareScene(
        cache: inout TerminalSurfacePrePrepareCache, sceneState: inout SceneResolveState,
        bindingTracker: TerminalRenderBindingTracker, flags: inout TerminalSurfaceRenderFlags,
        rowModel: any TerminalRowModeling, frame: TerminalRenderFrame, presentation: TerminalPresentationState,
        decision: TerminalSchedulerDecision, reasons: RenderInvalidationReasons,
        targetSize: TerminalPixelSize, scheduler: TerminalFrameScheduler, at now: ContinuousClock.Instant
    ) -> PreparedSceneResult {
        let blocked = sceneState.deferredFrameNeedsBuild || sceneState.pendingPresentationNeedsFullBuild
            || sceneState.pendingPresentationTransformOnly || decision.isHoldingForEraseCoalescing
        if let prepared = cache.takeIfFresh(
            gate: sessionGate.current, deviceGeneration: gpuBackend.deviceGeneration, targetSize: targetSize, blocked: blocked
        ) {
            return .ready(scene: prepared.scene, context: prepared.context, didBuild: false, didTransform: false, isHeldPreErase: false, usedPrePrepared: true)
        }
        cache.clear()
        let resolved = resolveScene(
            state: &sceneState, bindingTracker: bindingTracker, rowModel: rowModel, frame: frame,
            hasCompleteFrame: flags.hasCompleteFrame, isClearingForSessionSwitch: flags.isClearingForSessionSwitch,
            sessionSwitchClearColor: flags.sessionSwitchClearColor, presentation: presentation,
            decision: decision, reasons: reasons, targetSize: targetSize
        )
        if resolved.didBuild { flags.needsPresentation = true }
        guard flags.needsPresentation, let scene = resolved.scene, scene.hasRenderAccess, let ctx = resolved.context else {
            return .noScene(didBuild: resolved.didBuild, didTransform: resolved.didTransform)
        }
        switch prepareResourcesWithDiagnostics(for: scene) {
        case .ready:
            guard ctx.isStillEligible(against: sessionGate) else {
                return .noScene(didBuild: resolved.didBuild, didTransform: resolved.didTransform)
            }
            return .ready(
                scene: scene, context: ctx, didBuild: resolved.didBuild, didTransform: resolved.didTransform,
                isHeldPreErase: resolved.isHeldPreErase, usedPrePrepared: false
            )
        case .retryableFailure(let reason):
            diagnostics.recordFailedSubmission(isRetry: true); _ = scheduler.recordTransientFailure(at: now)
            return .failed(outcome: .retryableFailure(reason: reason), didBuild: resolved.didBuild, didTransform: resolved.didTransform, isDeviceInvalidated: false, isFatal: false)
        case .deviceInvalidated:
            return .failed(outcome: .deviceInvalidated, didBuild: resolved.didBuild, didTransform: resolved.didTransform, isDeviceInvalidated: true, isFatal: false)
        case .fatalShaderError(let message):
            diagnostics.recordFailedSubmission(); flags.needsPresentation = false
            return .failed(outcome: .fatalError(message), didBuild: resolved.didBuild, didTransform: resolved.didTransform, isDeviceInvalidated: false, isFatal: true)
        }
    }

    /// Executes asynchronous offscreen screenshot capture from an immutable scene frozen on the render
    /// thread and re-validates session/binding generation on completion (S1).
    func captureOffscreenAsync(
        scene: TerminalRenderScene?,
        cursorBlinkOn: Bool,
        completion: @escaping @Sendable (Result<TerminalOffscreenCaptureResult?, Error>) -> Void
    ) {
        guard let scene, scene.isCapturable(on: sessionGate) else { completion(.success(nil)); return }
        let gate = sessionGate
        gpuBackend.captureOffscreenAsync(scene: scene, cursorBlinkOn: cursorBlinkOn) { result in
            guard scene.isCapturable(on: gate) else { completion(.success(nil)); return }
            switch result {
            case .success(let capture):
                completion(.success(capture))
            case .failure(let error):
                completion(.failure(error))
            }
        }
    }
}
