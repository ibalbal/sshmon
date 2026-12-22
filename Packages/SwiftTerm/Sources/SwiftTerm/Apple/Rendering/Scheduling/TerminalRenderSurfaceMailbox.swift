import Foundation
import os

/// Thread-safe cross-thread mailbox & in-flight callback store owned by `TerminalRenderSurface`.
/// Isolates lock-protected cross-thread publishing (presentation, policy, bindings, snapshots,
/// O3 correlation records, drawable-slot recycle tokens, and GPU callbacks) from the render thread.
final class TerminalSurfaceMailbox: Sendable {
    struct State: Sendable {
        var presentation: TerminalPresentationState
        var policy: TerminalSurfacePolicyState
        var activeBinding: TerminalRenderBinding?
        var activeSourceID: UInt64 = 0
        var pendingRebind: TerminalPendingSourceRebind?
        var pendingCrossSessionTransition: Bool = false
        var pendingDeviceGeneration: UInt64?
        var pendingAsyncFailureSubmissionID: UInt64 = 0
        var waitingForInFlightRelease: Bool = false
        var droppedTracker = TerminalDroppedPresentationTracker(
            fastRetryCount: 3, baseDelay: .milliseconds(16), maxDelay: .milliseconds(500)
        )
        var pendingDroppedPresentationRetry: Bool = false
        var pendingDroppedPresentationWasEffective: Bool = false
        var pendingDroppedPresentationBackoffDeadline: ContinuousClock.Instant?
        var boundTicket: TerminalRenderAccessTicket?
        var publishedSnapshot: TerminalPresentedSnapshot?
        var onPresentedSnapshot: (@Sendable (TerminalPresentedSnapshot) -> Void)?
        var publishedSceneRevision: UInt64 = 0
        var inFlightSnapshots: [UInt64: TerminalPresentedSnapshot] = [:]
        var inFlightSubmitTimes: [UInt64: ContinuousClock.Instant] = [:]
        var inFlightGPUSignposts: [UInt64: SendableSignpostState] = [:]
        var inFlightPresentSignposts: [UInt64: SendableSignpostState] = [:]
        var inFlightDrawableReleases: [UInt64: OnceDrawableSlotRelease] = [:]
        var activeSubmissionIDs: Set<UInt64> = []
        var lastCompletedSuccessSubmissionID: UInt64 = 0
        var lastPresentedSubmissionID: UInt64 = 0
        var lastInputEventMediaTime: CFTimeInterval?
        var submissionRecords = TerminalSubmissionRecordRing(capacity: 128)
        var isClosed: Bool = false
    }

    struct DrainedControl: Sendable {
        let rebind: TerminalPendingSourceRebind?
        let policy: TerminalSurfacePolicyState
        let deviceGeneration: UInt64?
        let asyncFailureID: UInt64
        let completedSuccessID: UInt64
        let droppedPresentationRetry: Bool
        let droppedPresentationWasEffective: Bool
        let droppedPresentationBackoffDeadline: ContinuousClock.Instant?
        let hasUnpresentedTarget: Bool
    }

    private let storage: OSAllocatedUnfairLock<State>
    let sessionGate: TerminalSurfaceSessionGate
    private let clock: any TerminalRenderClock

    init(
        presentation: TerminalPresentationState,
        policy: TerminalSurfacePolicyState,
        sessionGate: TerminalSurfaceSessionGate,
        clock: any TerminalRenderClock
    ) {
        self.sessionGate = sessionGate
        self.clock = clock
        var unifiedPolicy = policy
        var unifiedPresentation = presentation
        if policy.isFocused != TerminalSurfacePolicyState.default.isFocused {
            unifiedPresentation.interaction.isFocused = policy.isFocused
        } else if presentation.interaction.isFocused != TerminalInteractionPresentation.default.isFocused {
            unifiedPolicy.isFocused = presentation.interaction.isFocused
        }
        if policy.accessibility != .default {
            unifiedPresentation.accessibility = policy.accessibility
        } else if presentation.accessibility != .default {
            unifiedPolicy.accessibility = presentation.accessibility
        }
        self.storage = OSAllocatedUnfairLock(
            initialState: State(presentation: unifiedPresentation, policy: unifiedPolicy)
        )
    }

    var latestPresentedSnapshot: TerminalPresentedSnapshot? { storage.withLock { $0.boundTicket?.isVisible == false ? nil : $0.publishedSnapshot } }
    var onPresentedSnapshot: (@Sendable (TerminalPresentedSnapshot) -> Void)? { get { storage.withLock { $0.onPresentedSnapshot } } set { storage.withLock { $0.onPresentedSnapshot = newValue } } }
    var latestPresentation: TerminalPresentationState { storage.withLock { $0.presentation } }
    var latestPolicy: TerminalSurfacePolicyState { storage.withLock { $0.policy } }
    var lastInputEventMediaTime: CFTimeInterval? { storage.withLock { $0.lastInputEventMediaTime } }
    var lastCompletedSuccessSubmissionID: UInt64 { storage.withLock { $0.lastCompletedSuccessSubmissionID } }
    var lastPresentedSubmissionID: UInt64 { storage.withLock { $0.lastPresentedSubmissionID } }
    var hasUnpresentedTarget: Bool { storage.withLock { $0.droppedTracker.hasUnpresentedTarget } }
    var hasActiveGPUWork: Bool { storage.withLock { !$0.activeSubmissionIDs.isEmpty } }
    var surfaceInFlightCount: Int { storage.withLock { $0.activeSubmissionIDs.count } }
    var recentSubmissionRecords: [TerminalSubmissionCorrelationRecord] { storage.withLock { $0.submissionRecords.allRecords } }

    var waitingForInFlightRelease: Bool {
        get { storage.withLock { $0.waitingForInFlightRelease } }
        set { storage.withLock { $0.waitingForInFlightRelease = newValue } }
    }

    func submissionRecord(forSubmissionID id: UInt64) -> TerminalSubmissionCorrelationRecord? {
        storage.withLock { $0.submissionRecords[id] }
    }

    func beginBind(
        source: any TerminalFrameProviding, clearColor: TerminalLinearColor?, ticket: TerminalRenderAccessTicket? = nil
    ) -> (oldBinding: TerminalRenderBinding?, isCrossSession: Bool, previousSessionID: UInt64, tuple: TerminalSurfaceGenerationTuple, resolvedClearColor: TerminalLinearColor, accepted: Bool) {
        storage.withLock { box in
            let fallbackClear = clearColor ?? MetalColorSpace.linearColor(from: box.presentation.appearance.defaultBackground)
            guard !box.isClosed else { return (nil, false, 0, sessionGate.current, fallbackClear, false) }
            let newSessionID = source.sourceID
            let previousID = box.activeSourceID
            let crossSession = (previousID != newSessionID)
            if crossSession { box.pendingCrossSessionTransition = true }
            let old = box.activeBinding
            box.boundTicket = ticket
            box.activeBinding = nil; box.activeSourceID = newSessionID

            let tuple = sessionGate.update { t in
                t.sessionID = newSessionID; t.bindingGeneration &+= 1
                if crossSession { t.surfaceGeneration &+= 1 }
            }
            Self.resetDroppedPresentationState(&box)
            if crossSession {
                box.publishedSnapshot = nil; box.publishedSceneRevision = 0
                box.lastPresentedSubmissionID = 0; box.pendingAsyncFailureSubmissionID = 0
                box.inFlightSnapshots.removeAll(keepingCapacity: true)
            }
            box.pendingRebind = TerminalPendingSourceRebind(
                source: source, clearColorOverride: clearColor, isCrossSession: crossSession,
                hadCrossSessionTransition: box.pendingCrossSessionTransition,
                previousSessionID: previousID, newSessionID: newSessionID,
                newBindingGeneration: tuple.bindingGeneration, newSurfaceGeneration: tuple.surfaceGeneration
            )
            return (old, crossSession, previousID, tuple, fallbackClear, true)
        }
    }

    func finishBind(newBinding: TerminalRenderBinding, expectedGeneration: UInt64) -> Bool {
        storage.withLock { box in
            guard !box.isClosed, sessionGate.current.bindingGeneration == expectedGeneration else { return true }
            box.activeBinding = newBinding
            return false
        }
    }

    func unbind(diagnostics: TerminalRenderDiagnostics) -> (oldBinding: TerminalRenderBinding?, previousSessionID: UInt64, tuple: TerminalSurfaceGenerationTuple) {
        let result = storage.withLock { box -> (TerminalRenderBinding?, UInt64, TerminalSurfaceGenerationTuple, [SendableSignpostState], [SendableSignpostState]) in
            let old = box.activeBinding; let prev = box.activeSourceID
            box.pendingAsyncFailureSubmissionID = 0
            box.boundTicket = nil
            box.activeBinding = nil; box.activeSourceID = 0
            box.publishedSnapshot = nil; box.publishedSceneRevision = 0; box.lastPresentedSubmissionID = 0
            Self.resetDroppedPresentationState(&box)
            box.inFlightSnapshots.removeAll(keepingCapacity: true)
            let (gpuSp, presSp) = Self.drainAllSignposts(&box)
            let tuple = sessionGate.update { t in t.sessionID = 0; t.bindingGeneration &+= 1; t.surfaceGeneration &+= 1 }
            box.pendingCrossSessionTransition = true
            box.pendingRebind = TerminalPendingSourceRebind(
                source: nil, clearColorOverride: nil, isCrossSession: true,
                hadCrossSessionTransition: true,
                previousSessionID: prev, newSessionID: 0,
                newBindingGeneration: tuple.bindingGeneration, newSurfaceGeneration: tuple.surfaceGeneration
            )
            return (old, prev, tuple, gpuSp, presSp)
        }
        Self.endSignposts(gpu: result.3, presented: result.4, diagnostics: diagnostics)
        return (result.0, result.1, result.2)
    }

    func close(diagnostics: TerminalRenderDiagnostics) -> TerminalRenderBinding? {
        let result = storage.withLock { box -> (TerminalRenderBinding?, [SendableSignpostState], [SendableSignpostState]) in
            guard !box.isClosed else { return (nil, [], []) }
            box.isClosed = true
            let old = box.activeBinding
            box.activeBinding = nil; box.publishedSnapshot = nil; box.lastPresentedSubmissionID = 0; box.onPresentedSnapshot = nil
            Self.resetDroppedPresentationState(&box)
            box.inFlightSnapshots.removeAll(); box.inFlightSubmitTimes.removeAll()
            let (gpuSp, presSp) = Self.drainAllSignposts(&box)
            _ = sessionGate.update { t in t.sessionID = 0; t.surfaceGeneration &+= 1; t.bindingGeneration &+= 1 }
            return (old, gpuSp, presSp)
        }
        Self.endSignposts(gpu: result.1, presented: result.2, diagnostics: diagnostics)
        return result.0
    }

    func updatePresentation(_ presentation: TerminalPresentationState) -> (changed: Bool, isRenderable: Bool) {
        let nowInstant = clock.now; let nowMedia = clock.mediaTime
        return storage.withLock { box in
            guard !box.isClosed else { return (false, false) }
            guard box.presentation != presentation else { return (false, box.policy.isRenderable) }
            if presentation.interaction.isFocused != box.presentation.interaction.isFocused {
                box.policy.isFocused = presentation.interaction.isFocused
            }
            if presentation.accessibility != box.presentation.accessibility {
                box.policy.accessibility = presentation.accessibility
            }
            if presentation.interaction.lastInputEventSequence > box.presentation.interaction.lastInputEventSequence
                || presentation.interaction.lastInputActivityTime != box.presentation.interaction.lastInputActivityTime {
                if let inputInstant = presentation.interaction.lastInputActivityTime {
                    let elapsedNs = TerminalTimingRingBuffer.nanoseconds(from: inputInstant.duration(to: nowInstant))
                    box.lastInputEventMediaTime = max(0, nowMedia - Double(elapsedNs) / 1_000_000_000.0)
                } else {
                    box.lastInputEventMediaTime = nowMedia
                }
            }
            box.presentation = presentation
            return (true, box.policy.isRenderable)
        }
    }

    func updatePolicy(_ policy: TerminalSurfacePolicyState) -> (changed: Bool, becameRenderable: Bool, becameNonRenderable: Bool, isRenderable: Bool) {
        storage.withLock { box in
            guard !box.isClosed else { return (false, false, false, false) }
            guard box.policy != policy else { return (false, false, false, box.policy.isRenderable) }
            let wasRenderable = box.policy.isRenderable; let nowRenderable = policy.isRenderable
            box.policy = policy
            box.presentation.interaction.isFocused = policy.isFocused
            box.presentation.accessibility = policy.accessibility
            if wasRenderable && !nowRenderable {
                box.droppedTracker.noteHidden()
                box.pendingDroppedPresentationRetry = false
                box.pendingDroppedPresentationBackoffDeadline = nil
            } else if !wasRenderable && nowRenderable, box.droppedTracker.noteBecameVisible() {
                box.pendingDroppedPresentationRetry = true
                box.pendingDroppedPresentationWasEffective = box.droppedTracker.targetWasEffective
                box.pendingDroppedPresentationBackoffDeadline = nil
            }
            return (true, !wasRenderable && nowRenderable, wasRenderable && !nowRenderable, nowRenderable)
        }
    }

    func noteDeviceInvalidated(_ newDeviceGeneration: UInt64) -> TerminalSurfaceGenerationTuple {
        let tuple = sessionGate.update { $0.deviceGeneration = newDeviceGeneration }
        storage.withLock { box in
            box.pendingDeviceGeneration = newDeviceGeneration
            Self.resetDroppedPresentationState(&box)
        }
        return tuple
    }

    func drainControl() -> DrainedControl {
        storage.withLock { box in
            let rebind = box.pendingRebind; box.pendingRebind = nil
            if rebind != nil { box.pendingCrossSessionTransition = false }
            let devGen = box.pendingDeviceGeneration; box.pendingDeviceGeneration = nil
            let droppedRetry = box.pendingDroppedPresentationRetry
            let droppedEffective = box.pendingDroppedPresentationWasEffective
            let droppedBackoff = box.pendingDroppedPresentationBackoffDeadline
            box.pendingDroppedPresentationRetry = false
            box.pendingDroppedPresentationWasEffective = false
            box.pendingDroppedPresentationBackoffDeadline = nil
            return DrainedControl(
                rebind: rebind, policy: box.policy, deviceGeneration: devGen,
                asyncFailureID: box.pendingAsyncFailureSubmissionID,
                completedSuccessID: box.lastCompletedSuccessSubmissionID,
                droppedPresentationRetry: droppedRetry, droppedPresentationWasEffective: droppedEffective,
                droppedPresentationBackoffDeadline: droppedBackoff,
                hasUnpresentedTarget: box.droppedTracker.hasUnpresentedTarget
            )
        }
    }

    func recordInFlightSubmission(
        token: TerminalSubmissionToken, correlation: TerminalPresentationCorrelation,
        ticket: TerminalRenderAccessTicket? = nil, snapshot: TerminalPresentedSnapshot?, isCrossSessionClear: Bool,
        submitTime: ContinuousClock.Instant,
        gpuSignpost: OSSignpostIntervalState, presentSignpost: OSSignpostIntervalState,
        drawableSlotRelease: OnceDrawableSlotRelease?
    ) {
        storage.withLock { box in
            let id = token.submissionID
            box.activeSubmissionIDs.insert(id)
            if let snapshot, sessionGate.isEligible(token) { box.inFlightSnapshots[id] = snapshot }
            box.inFlightSubmitTimes[id] = submitTime
            box.inFlightGPUSignposts[id] = SendableSignpostState(state: gpuSignpost)
            box.inFlightPresentSignposts[id] = SendableSignpostState(state: presentSignpost)
            if let drawableSlotRelease { box.inFlightDrawableReleases[id] = drawableSlotRelease }
            box.droppedTracker.noteSubmitted(
                sceneRevision: token.sceneRevision, isEffective: correlation.isEffectiveContentChange
            )
            box.submissionRecords.record(ticket, for: id)
            box.submissionRecords[id] = TerminalSubmissionCorrelationRecord(
                token: token, correlation: correlation, presentedSnapshot: snapshot,
                gpuCompleted: false, isCrossSessionClear: isCrossSessionClear
            )
        }
    }

    func removeInFlightSubmission(submissionID: UInt64, diagnostics: TerminalRenderDiagnostics) {
        let (gpuSp, presSp, slotRelease) = storage.withLock { box -> (SendableSignpostState?, SendableSignpostState?, OnceDrawableSlotRelease?) in
            box.activeSubmissionIDs.remove(submissionID); box.inFlightSnapshots.removeValue(forKey: submissionID)
            box.inFlightSubmitTimes.removeValue(forKey: submissionID); box.submissionRecords[submissionID] = nil
            return (box.inFlightGPUSignposts.removeValue(forKey: submissionID), box.inFlightPresentSignposts.removeValue(forKey: submissionID), box.inFlightDrawableReleases.removeValue(forKey: submissionID))
        }
        slotRelease?.releaseOnce()
        if let gpuSp { diagnostics.signposter.endInterval(.gpuComplete, gpuSp.state) }
        if let presSp { diagnostics.signposter.endInterval(.presented, presSp.state) }
    }

    func handleGPUCompletion(_ event: TerminalGPUCompletionEvent, diagnostics: TerminalRenderDiagnostics) -> Bool {
        let id = event.token.submissionID
        let out = storage.withLock { box -> (eligible: Bool, shouldWake: Bool, gpuDuration: Duration?, remaining: Int, gpuSp: SendableSignpostState?, presSp: SendableSignpostState?, rec: TerminalSubmissionCorrelationRecord?, slotRelease: OnceDrawableSlotRelease?) in
            box.activeSubmissionIDs.remove(id)
            let submitTime = box.inFlightSubmitTimes.removeValue(forKey: id)
            let gpuSp = box.inFlightGPUSignposts.removeValue(forKey: id)
            let remaining = box.activeSubmissionIDs.count

            // B6.2: decouple in-flight slot release wakeup from stale-generation publish eligibility!
            var shouldWake = false
            if box.waitingForInFlightRelease { box.waitingForInFlightRelease = false; shouldWake = true }
            let errorSlotRelease: OnceDrawableSlotRelease? = event.succeeded ? nil : box.inFlightDrawableReleases.removeValue(forKey: id)

            guard box.boundTicket?.isCurrent != false, sessionGate.isEligible(event.token) else {
                box.inFlightSnapshots.removeValue(forKey: id)
                return (false, shouldWake, nil, remaining, gpuSp, box.inFlightPresentSignposts.removeValue(forKey: id), nil, errorSlotRelease)
            }

            let effectiveSubmit = event.submittedTime ?? submitTime
            let gpuDuration = effectiveSubmit.map { $0.duration(to: event.completedTime) }
            if var rec = box.submissionRecords[id] {
                rec.gpuCompleted = true; rec.gpuSucceeded = event.succeeded; rec.gpuErrorDescription = event.errorDescription
                rec.nonScreenCompletionKind = event.nonScreenKind ?? rec.nonScreenCompletionKind
                rec.correlation.submittedTime = effectiveSubmit ?? rec.correlation.submittedTime
                rec.correlation.gpuCompletedTime = event.completedTime
                rec.correlation.gpuStartTime = event.gpuStartTime ?? rec.correlation.gpuStartTime
                rec.correlation.gpuEndTime = event.gpuEndTime ?? rec.correlation.gpuEndTime
                box.submissionRecords[id] = rec
            }
            var failPresSp: SendableSignpostState?
            if event.succeeded {
                box.lastCompletedSuccessSubmissionID = max(box.lastCompletedSuccessSubmissionID, id)
            } else {
                box.inFlightSnapshots.removeValue(forKey: id)
                failPresSp = box.inFlightPresentSignposts.removeValue(forKey: id)
                box.pendingAsyncFailureSubmissionID = max(box.pendingAsyncFailureSubmissionID, id)
                shouldWake = true
            }
            return (true, shouldWake, gpuDuration, remaining, gpuSp, failPresSp, box.submissionRecords[id], errorSlotRelease)
        }
        out.slotRelease?.releaseOnce()
        if let sp = out.gpuSp { diagnostics.signposter.endInterval(.gpuComplete, sp.state) }
        if let sp = out.presSp { diagnostics.signposter.endInterval(.presented, sp.state) }
        if out.eligible {
            diagnostics.recordGPUCompletion(succeeded: event.succeeded, gpuDuration: out.gpuDuration, inFlightFrames: out.remaining)
            if let rec = out.rec { diagnostics.recordSubmissionCorrelation(rec) }
        }
        return out.shouldWake
    }

    func handleNonScreenCompletion(_ event: TerminalGPUNonScreenCompletionEvent, diagnostics: TerminalRenderDiagnostics) -> Bool {
        let id = event.token.submissionID
        let out = storage.withLock { box -> (eligible: Bool, wake: Bool, presSp: SendableSignpostState?, rec: TerminalSubmissionCorrelationRecord?, slotRelease: OnceDrawableSlotRelease?) in
            box.inFlightSnapshots.removeValue(forKey: id)
            let presSp = box.inFlightPresentSignposts.removeValue(forKey: id)
            let slotRelease = box.inFlightDrawableReleases.removeValue(forKey: id)
            var wake = false
            if slotRelease != nil && box.waitingForInFlightRelease { box.waitingForInFlightRelease = false; wake = true }
            guard box.boundTicket?.isCurrent != false, sessionGate.isEligible(event.token) else { return (false, wake, presSp, nil, slotRelease) }
            if event.succeeded {
                _ = box.droppedTracker.noteRealPresentation(sceneRevision: event.token.sceneRevision)
            }
            if var rec = box.submissionRecords[id] {
                rec.gpuCompleted = true; rec.gpuSucceeded = event.succeeded; rec.gpuErrorDescription = event.errorDescription
                rec.nonScreenCompletionKind = event.kind; rec.correlation.nonScreenCompletionKind = event.kind
                rec.correlation.presentedTime = 0
                rec.correlation.submittedTime = event.submittedTime ?? rec.correlation.submittedTime
                rec.correlation.gpuCompletedTime = event.gpuCompletedTime
                rec.correlation.gpuStartTime = event.gpuStartTime ?? rec.correlation.gpuStartTime
                rec.correlation.gpuEndTime = event.gpuEndTime ?? rec.correlation.gpuEndTime
                box.submissionRecords[id] = rec
            }
            return (true, wake, presSp, box.submissionRecords[id], slotRelease)
        }
        out.slotRelease?.releaseOnce()
        if let sp = out.presSp { diagnostics.signposter.endInterval(.presented, sp.state) }
        if out.eligible {
            diagnostics.recordNonScreenCompletion(event: event)
            if let rec = out.rec { diagnostics.recordSubmissionCorrelation(rec) }
        }
        return out.wake
    }

    @discardableResult
    func handleGPUPresented(
        _ event: TerminalGPUPresentedEvent, presentedAt now: ContinuousClock.Instant, diagnostics: TerminalRenderDiagnostics
    ) -> (shouldWakeRetry: Bool, didRealPresent: Bool) {
        let id = event.token.submissionID
        let out = storage.withLock { box -> (eligible: Bool, latency: Duration?, wake: Bool, realPresent: Bool, presSp: SendableSignpostState?, rec: TerminalSubmissionCorrelationRecord?, merged: TerminalGPUPresentedEvent, slotRelease: OnceDrawableSlotRelease?, published: TerminalPresentedSnapshot?, observer: (@Sendable (TerminalPresentedSnapshot) -> Void)?) in
            let snapshot = box.inFlightSnapshots.removeValue(forKey: id)
            let presSp = box.inFlightPresentSignposts.removeValue(forKey: id)
            let slotRelease = box.inFlightDrawableReleases.removeValue(forKey: id)
            var slotWake = false
            if slotRelease != nil && box.waitingForInFlightRelease { box.waitingForInFlightRelease = false; slotWake = true }
            guard box.boundTicket?.isCurrent != false, sessionGate.isEligible(event.token) else {
                return (false, nil, slotWake, false, presSp, nil, event, slotRelease, nil, nil)
            }
            var corr = event.correlation
            if let existing = box.submissionRecords[id] {
                corr.gpuCompletedTime = corr.gpuCompletedTime ?? existing.correlation.gpuCompletedTime
                corr.gpuStartTime = corr.gpuStartTime ?? existing.correlation.gpuStartTime
                corr.gpuEndTime = corr.gpuEndTime ?? existing.correlation.gpuEndTime
                corr.submittedTime = corr.submittedTime ?? existing.correlation.submittedTime
                corr.submittedMediaTime = corr.submittedMediaTime ?? existing.correlation.submittedMediaTime
                corr.inputEventMediaTime = corr.inputEventMediaTime ?? existing.correlation.inputEventMediaTime
            }
            let mergedEvent = TerminalGPUPresentedEvent(
                token: event.token, presentedTime: event.presentedTime,
                callbackInvokedTime: event.callbackInvokedTime, correlation: corr
            )
            if mergedEvent.presentedTime > 0 && corr.nonScreenCompletionKind == nil {
                box.lastPresentedSubmissionID = max(box.lastPresentedSubmissionID, id)
                if box.droppedTracker.noteRealPresentation(sceneRevision: event.token.sceneRevision) {
                    box.pendingDroppedPresentationRetry = false
                    box.pendingDroppedPresentationWasEffective = false
                    box.pendingDroppedPresentationBackoffDeadline = nil
                }
                var newlyPublished: TerminalPresentedSnapshot?
                if let snapshot, event.token.sceneRevision >= box.publishedSceneRevision {
                    box.publishedSnapshot = snapshot; box.publishedSceneRevision = event.token.sceneRevision; newlyPublished = snapshot
                }
                if var rec = box.submissionRecords[id] { rec.correlation = corr; box.submissionRecords[id] = rec }
                // STRICT B7: latency computed strictly from real presentedTime (never gpuCompletedTime or now).
                let originMedia = corr.inputEventMediaTime ?? corr.submittedMediaTime
                let latency: Duration?
                if let originMedia, mergedEvent.presentedTime >= originMedia {
                    let deltaNs = UInt64(((mergedEvent.presentedTime - originMedia) * 1_000_000_000.0).rounded())
                    latency = .nanoseconds(Int64(min(deltaNs, UInt64(Int64.max))))
                } else { latency = nil }
                return (true, latency, slotWake, true, presSp, box.submissionRecords[id], mergedEvent, slotRelease, newlyPublished, newlyPublished != nil ? box.onPresentedSnapshot : nil)
            }
            if var rec = box.submissionRecords[id] { rec.correlation.presentedTime = 0; box.submissionRecords[id] = rec }
            let wasAsyncFail = id <= box.pendingAsyncFailureSubmissionID && id > box.lastCompletedSuccessSubmissionID
            var wakeRetry = slotWake
            if !wasAsyncFail && box.droppedTracker.hasUnpresentedTarget && id > box.lastPresentedSubmissionID {
                let drop = box.droppedTracker.noteDropped(
                    sceneRevision: event.token.sceneRevision, wasEffective: corr.isEffectiveContentChange, at: now
                )
                if drop.shouldRetry {
                    box.pendingDroppedPresentationRetry = true
                    box.pendingDroppedPresentationWasEffective = box.droppedTracker.targetWasEffective
                    box.pendingDroppedPresentationBackoffDeadline = drop.retryDeadline
                    wakeRetry = wakeRetry || box.policy.isRenderable
                }
            }
            return (true, nil, wakeRetry, false, presSp, box.submissionRecords[id], mergedEvent, slotRelease, nil, nil)
        }
        out.slotRelease?.releaseOnce()
        if let sp = out.presSp { diagnostics.signposter.endInterval(.presented, sp.state) }
        guard out.eligible else { return (out.wake, false) }
        diagnostics.recordPresentation(event: out.merged, inputToPresentDuration: out.latency)
        if let rec = out.rec { diagnostics.recordSubmissionCorrelation(rec) }
        if let published = out.published { out.observer?(published) }
        return (out.wake, out.realPresent)
    }

    /// B6 recovery when `MTLCommandBuffer.addCompletedHandler` fired but QuartzCore silently dropped
    /// `MTLDrawable.addPresentedHandler`: reclaims leaked drawable slots/signposts for completed
    /// submissions and transitions `droppedTracker` to B6 bounded retry so the surface never hangs.
    func handleMissingPresentationWatchdog(
        upToSubmissionID: UInt64, now: ContinuousClock.Instant, diagnostics: TerminalRenderDiagnostics
    ) -> (wasEffective: Bool, retryDeadline: ContinuousClock.Instant?)? {
        let out = storage.withLock { box -> (retry: (Bool, ContinuousClock.Instant?)?, releases: [OnceDrawableSlotRelease], signposts: [SendableSignpostState], dropEvent: TerminalGPUPresentedEvent?) in
            guard !box.isClosed, box.droppedTracker.hasUnpresentedTarget, upToSubmissionID > box.lastPresentedSubmissionID else { return (nil, [], [], nil) }
            var releases: [OnceDrawableSlotRelease] = []; var signposts: [SendableSignpostState] = []
            for id in Array(box.inFlightDrawableReleases.keys) where id <= upToSubmissionID && !box.activeSubmissionIDs.contains(id) {
                if let rel = box.inFlightDrawableReleases.removeValue(forKey: id) { releases.append(rel) }
                if let sp = box.inFlightPresentSignposts.removeValue(forKey: id) { signposts.append(sp) }
                box.inFlightSnapshots.removeValue(forKey: id)
            }
            for id in Array(box.inFlightPresentSignposts.keys) where id <= upToSubmissionID && !box.activeSubmissionIDs.contains(id) {
                if let sp = box.inFlightPresentSignposts.removeValue(forKey: id) { signposts.append(sp) }; box.inFlightSnapshots.removeValue(forKey: id)
            }
            if !releases.isEmpty { box.waitingForInFlightRelease = false }
            var dropEvent: TerminalGPUPresentedEvent?
            if var rec = box.submissionRecords[upToSubmissionID] {
                rec.correlation.presentedTime = 0; box.submissionRecords[upToSubmissionID] = rec
                dropEvent = TerminalGPUPresentedEvent(token: rec.token, presentedTime: 0, callbackInvokedTime: now, correlation: rec.correlation)
            }
            let drop = box.droppedTracker.noteDropped(sceneRevision: box.droppedTracker.targetSceneRevision, wasEffective: box.droppedTracker.targetWasEffective, at: now)
            return (drop.shouldRetry ? (box.droppedTracker.targetWasEffective, drop.retryDeadline) : nil, releases, signposts, dropEvent)
        }
        for rel in out.releases { rel.releaseOnce() }
        for sp in out.signposts { diagnostics.signposter.endInterval(.presented, sp.state) }
        if let event = out.dropEvent { diagnostics.recordPresentation(event: event, inputToPresentDuration: nil) }
        return out.retry
    }

    private static func resetDroppedPresentationState(_ box: inout State) {
        box.droppedTracker.reset(); box.pendingDroppedPresentationRetry = false
        box.pendingDroppedPresentationWasEffective = false; box.pendingDroppedPresentationBackoffDeadline = nil
    }
    private static func drainAllSignposts(_ box: inout State) -> ([SendableSignpostState], [SendableSignpostState]) {
        let gpu = Array(box.inFlightGPUSignposts.values); let pres = Array(box.inFlightPresentSignposts.values)
        box.inFlightGPUSignposts.removeAll(keepingCapacity: true); box.inFlightPresentSignposts.removeAll(keepingCapacity: true)
        return (gpu, pres)
    }
    private static func endSignposts(gpu: [SendableSignpostState], presented: [SendableSignpostState], diagnostics: TerminalRenderDiagnostics) {
        for sp in gpu { diagnostics.signposter.endInterval(.gpuComplete, sp.state) }
        for sp in presented { diagnostics.signposter.endInterval(.presented, sp.state) }
    }
}
