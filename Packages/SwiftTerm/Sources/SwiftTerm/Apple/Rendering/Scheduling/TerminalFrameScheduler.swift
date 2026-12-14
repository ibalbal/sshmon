import Foundation

/// Outcome of evaluating the frame scheduler at a point on the monotonic clock (§5.2.1「取缓冲方式改定」).
public struct TerminalSchedulerDecision: Equatable, Sendable {
    public let activity: TerminalRefreshActivity
    public let frameRateTarget: TerminalFrameRateTarget
    public let isHoldingForEraseCoalescing: Bool
    public let isBackoffActive: Bool
    public let cursorBlinkOn: Bool
    public let blinkPhaseChanged: Bool
    /// True when the per-window `CADisplayLink` cadence clock must be unpaused (continuous mode,
    /// coalesced discrete update waiting for next refresh period, or fast dropped-drawable retry).
    /// False when idle, hidden, backed off, or a single discrete update submits immediately.
    public let requiresCadenceClock: Bool
    /// True when the surface may immediately call `nextDrawable()`, encode, and commit right now
    /// on the render thread wakeup without waiting for a cadence tick (discrete update not yet
    /// submitted in the current refresh period, or first frame exiting idle).
    public let canSubmitImmediately: Bool
    public let nextWakeDeadline: ContinuousClock.Instant?
    public let nextWakeReason: RenderInvalidationReasons

    public init(
        activity: TerminalRefreshActivity,
        frameRateTarget: TerminalFrameRateTarget,
        isHoldingForEraseCoalescing: Bool,
        isBackoffActive: Bool,
        cursorBlinkOn: Bool,
        blinkPhaseChanged: Bool,
        requiresCadenceClock: Bool = false,
        canSubmitImmediately: Bool = false,
        nextWakeDeadline: ContinuousClock.Instant?,
        nextWakeReason: RenderInvalidationReasons
    ) {
        self.activity = activity
        self.frameRateTarget = frameRateTarget
        self.isHoldingForEraseCoalescing = isHoldingForEraseCoalescing
        self.isBackoffActive = isBackoffActive
        self.cursorBlinkOn = cursorBlinkOn
        self.blinkPhaseChanged = blinkPhaseChanged
        self.requiresCadenceClock = requiresCadenceClock
        self.canSubmitImmediately = canSubmitImmediately
        self.nextWakeDeadline = nextWakeDeadline
        self.nextWakeReason = nextWakeReason
    }
}

/// Per-pane adaptive refresh rate, cursor blink, non-DEC erase coalescing, retry backoff, and
/// on-demand `nextDrawable()` vs per-window cadence-clock pacing scheduler (§5.2.1「取缓冲方式改定」).
///
/// Confined to the owning window render thread:
/// - Discrete updates (echo, sporadic output, cursor lit-phase, single-step selection, appearance switch)
///   submit IMMEDIATELY when this surface has not yet submitted in the current refresh period (`T`);
///   if already submitted this period, coalesce to the next cadence tick.
/// - Continuous mode (active scroll/drag/resize gesture, sustained high-rate output burst) is paced
///   by the per-window `CADisplayLink` cadence clock (≤ 1 submit/tick), with exact 500 ms exit ceiling.
/// - When no surface is in continuous mode or awaiting a coalesced tick, the cadence clock is paused.
public final class TerminalFrameScheduler {
    public let clock: any TerminalRenderClock
    public let erasePolicy: TerminalEraseCoalescingPolicy
    public let activeWindowDuration: Duration
    public let burstDetectionWindow: Duration
    public let presentationWatchdogTimeout: Duration

    private var blinkController: TerminalCursorBlinkController
    private var eraseController: TerminalEraseCoalescingController
    private var backoffController: TerminalRetryBackoffController
    private var droppedPresentationBackoffDeadline: ContinuousClock.Instant?
    private var presentationWatchdogDeadline: ContinuousClock.Instant?

    private var activeWindowDeadline: ContinuousClock.Instant?
    private var activeTier: TerminalRefreshActivity = .idle
    private var highRefreshPreferenceDeadline: ContinuousClock.Instant?
    private var singleFrameWakePending: Bool = false
    private var pendingFastDropRetry: Bool = false
    private var lastContentUpdateTime: ContinuousClock.Instant?
    private var lastSubmittedInstant: ContinuousClock.Instant?
    private var lastCadenceTickInstant: ContinuousClock.Instant?
    private var lastCadencePeriodDuration: Duration?
    private var lastObservedInputSequence: UInt64 = 0
    private var lastContentInputSequence: UInt64 = 0
    private var lastObservedInputActivityTime: ContinuousClock.Instant?
    private var wasFocused: Bool = false
    private var wasIMEActive: Bool = false

    public init(
        clock: any TerminalRenderClock = SystemTerminalRenderClock(),
        erasePolicy: TerminalEraseCoalescingPolicy = .default,
        activeWindowDuration: Duration = .milliseconds(500),
        blinkInterval: Duration = .milliseconds(500),
        retryBaseDelay: Duration = .milliseconds(8),
        retryMaxDelay: Duration = .milliseconds(250),
        burstDetectionWindow: Duration = .milliseconds(150),
        presentationWatchdogTimeout: Duration = .milliseconds(100)
    ) {
        self.clock = clock; self.erasePolicy = erasePolicy
        self.activeWindowDuration = activeWindowDuration; self.burstDetectionWindow = burstDetectionWindow
        self.presentationWatchdogTimeout = presentationWatchdogTimeout
        self.blinkController = TerminalCursorBlinkController(blinkInterval: blinkInterval)
        self.eraseController = TerminalEraseCoalescingController(policy: erasePolicy)
        self.backoffController = TerminalRetryBackoffController(baseDelay: retryBaseDelay, maxDelay: retryMaxDelay)
    }

    public var cursorBlinkOn: Bool { blinkController.isOn }
    public var consecutiveFailureCount: Int { backoffController.consecutiveFailures }
    public var isCoalescingErase: Bool { eraseController.isActive }

    public func resetForSessionSwitch() {
        eraseController.resetForSessionSwitch()
        backoffController.reset()
        droppedPresentationBackoffDeadline = nil; presentationWatchdogDeadline = nil
        pendingFastDropRetry = false; singleFrameWakePending = true
        activeWindowDeadline = nil; activeTier = .discreteUpdate
        lastContentUpdateTime = nil; lastSubmittedInstant = nil
    }

    /// Clears all pending timers (blink, erase coalescing, retry backoff, watchdog, active window) on `unbind()` (S5).
    public func resetForUnbind() {
        blinkController.resetForUnbind(); eraseController.resetForSessionSwitch(); backoffController.reset()
        droppedPresentationBackoffDeadline = nil; presentationWatchdogDeadline = nil
        pendingFastDropRetry = false; singleFrameWakePending = false
        activeWindowDeadline = nil; highRefreshPreferenceDeadline = nil
        activeTier = .idle; lastContentUpdateTime = nil; lastSubmittedInstant = nil
        lastObservedInputSequence = 0; lastContentInputSequence = 0
        wasFocused = false; wasIMEActive = false
    }

    /// Records arrival of a per-window `CADisplayLink` tick, opening a fresh refresh period.
    public func noteCadenceTick(periodDuration: Duration? = nil, at instant: ContinuousClock.Instant? = nil) {
        lastCadenceTickInstant = instant ?? clock.now
        if let periodDuration {
            lastCadencePeriodDuration = periodDuration
        }
    }

    /// True if this surface already submitted a frame during the current display refresh period.
    public func hasSubmittedInCurrentRefreshPeriod(
        policy: TerminalSurfacePolicyState,
        at instant: ContinuousClock.Instant? = nil
    ) -> Bool {
        let now = instant ?? clock.now
        guard let lastSubmit = lastSubmittedInstant else { return false }
        if let lastTick = lastCadenceTickInstant, lastTick > lastSubmit { return false }
        let periodNs = refreshPeriodNanoseconds(policy: policy)
        let elapsedNs = TerminalTimingRingBuffer.nanoseconds(from: lastSubmit.duration(to: now))
        return elapsedNs < periodNs
    }

    public func refreshPeriodDuration(policy: TerminalSurfacePolicyState) -> Duration {
        .nanoseconds(Int64(refreshPeriodNanoseconds(policy: policy)))
    }

    private func refreshPeriodNanoseconds(policy: TerminalSurfacePolicyState) -> UInt64 {
        if let measured = lastCadencePeriodDuration {
            let ns = TerminalTimingRingBuffer.nanoseconds(from: measured)
            if ns >= 2_000_000 && ns <= 100_000_000 { return ns }
        }
        return UInt64(1_000_000_000 / max(1, policy.displayMaxRefreshRateHz))
    }

    private func hasRecentCadenceTick(policy: TerminalSurfacePolicyState, at now: ContinuousClock.Instant) -> Bool {
        guard let lastTick = lastCadenceTickInstant else { return false }
        let periodNs = refreshPeriodNanoseconds(policy: policy)
        let elapsedNs = TerminalTimingRingBuffer.nanoseconds(from: lastTick.duration(to: now))
        return elapsedNs <= periodNs &* 2
    }

    /// Evaluates focus gain, keypress, and IME start against the single authoritative `policy.isFocused`.
    /// Returns `true` when the cursor transitioned from dark to lit and MUST trigger an immediate redraw
    /// even when terminal echo is disabled (S5).
    @discardableResult
    public func noteInteraction(
        _ interaction: TerminalInteractionPresentation,
        policy: TerminalSurfacePolicyState,
        at instant: ContinuousClock.Instant? = nil
    ) -> Bool {
        let now = instant ?? clock.now
        let effectiveFocused = policy.isFocused
        let focusGained = effectiveFocused && !wasFocused
        let imeActive = interaction.ime != nil
        let imeStarted = imeActive && !wasIMEActive
        let inputSequenceAdvanced = interaction.lastInputEventSequence > lastObservedInputSequence
        let inputTimeAdvanced: Bool
        if let inputTime = interaction.lastInputActivityTime {
            inputTimeAdvanced = lastObservedInputActivityTime.map { inputTime > $0 } ?? true
            lastObservedInputActivityTime = inputTime
        } else {
            inputTimeAdvanced = false
        }
        if inputSequenceAdvanced { lastObservedInputSequence = interaction.lastInputEventSequence }
        wasFocused = effectiveFocused
        wasIMEActive = imeActive

        var litRedrawRequested = false
        if focusGained || inputSequenceAdvanced || inputTimeAdvanced || imeStarted {
            litRedrawRequested = blinkController.resetSolid(at: now)
        }
        if interaction.isInteractiveGestureActive {
            armActiveWindow(tier: .interactive, now: now)
        } else if inputSequenceAdvanced || inputTimeAdvanced {
            // Discrete keyboard input prefers immediate on-demand submission without holding CADisplayLink
            // awake when idle, while keeping high-refresh preference for rapid back-to-back echoes.
            highRefreshPreferenceDeadline = now.advanced(by: activeWindowDuration)
        }
        return litRedrawRequested
    }

    public func noteContentUpdate(
        hint: TerminalFrameUpdateHint,
        hasPreviousCompleteScene: Bool,
        isInteractiveGestureActive: Bool,
        at instant: ContinuousClock.Instant? = nil
    ) {
        let now = instant ?? clock.now
        let isRecentInteractive = isInteractiveGestureActive
            || (lastObservedInputActivityTime.map { $0.duration(to: now) <= erasePolicy.interactiveEchoWindow } ?? false)
        eraseController.noteContentUpdate(
            hint: hint,
            hasPreviousCompleteScene: hasPreviousCompleteScene,
            isRecentInteractive: isRecentInteractive,
            now: now
        )

        let isFirstResponseToDiscreteInput = isRecentInteractive && !isInteractiveGestureActive
            && lastObservedInputSequence > lastContentInputSequence
        let isSmallInteractiveEcho = isRecentInteractive && !isInteractiveGestureActive && hint.changedRowCount <= 4
        if isFirstResponseToDiscreteInput { lastContentInputSequence = lastObservedInputSequence }
        let isBurst: Bool
        if isFirstResponseToDiscreteInput || isSmallInteractiveEcho { isBurst = false }
        else if let prev = lastContentUpdateTime, prev.duration(to: now) <= burstDetectionWindow { isBurst = true }
        else { isBurst = hint.changedRowCount > 4 }
        lastContentUpdateTime = now

        if isInteractiveGestureActive {
            armActiveWindow(tier: .interactive, now: now)
        } else if isBurst {
            armActiveWindow(tier: .continuousOutput, now: now)
        } else {
            singleFrameWakePending = true
            if activeTier == .idle { activeTier = .discreteUpdate }
        }
    }

    public func noteDiscreteWake(isTransformGesture: Bool = false, at instant: ContinuousClock.Instant? = nil) {
        let now = instant ?? clock.now
        if isTransformGesture {
            armActiveWindow(tier: .interactive, now: now)
        } else {
            singleFrameWakePending = true
            if activeTier == .idle { activeTier = .discreteUpdate }
        }
    }

    /// Marks a frame submitted at `instant`. Records submission timestamp for refresh-period coalescing
    /// and clears single-frame / fast-drop flags. Intentionally does NOT reset transient failure backoff;
    /// backoff is reset ONLY on actual GPU completion success via `markCompletionSucceeded()` (B6.4).
    public func markFrameSubmitted(armWatchdog: Bool = false, at instant: ContinuousClock.Instant? = nil) {
        let now = instant ?? clock.now
        lastSubmittedInstant = now; singleFrameWakePending = false; pendingFastDropRetry = false
        presentationWatchdogDeadline = armWatchdog ? now.advanced(by: presentationWatchdogTimeout) : nil
    }

    public func markCompletionSucceeded() { backoffController.reset() }
    public func setDroppedPresentationBackoff(until deadline: ContinuousClock.Instant?) {
        droppedPresentationBackoffDeadline = deadline; presentationWatchdogDeadline = nil
        pendingFastDropRetry = (deadline == nil)
    }
    public func clearDroppedPresentationBackoff() { droppedPresentationBackoffDeadline = nil; pendingFastDropRetry = false }
    public func clearFastDropRetry() { pendingFastDropRetry = false }
    @discardableResult
    public func recordTransientFailure(at instant: ContinuousClock.Instant? = nil) -> ContinuousClock.Instant {
        presentationWatchdogDeadline = nil
        return backoffController.recordFailure(at: instant ?? clock.now)
    }
    public func clearRetryBackoff() {
        backoffController.reset(); droppedPresentationBackoffDeadline = nil; presentationWatchdogDeadline = nil; pendingFastDropRetry = false
    }
    public func resetSubmissionPacingForNewSurface() { lastSubmittedInstant = nil; lastCadenceTickInstant = nil; presentationWatchdogDeadline = nil }
    /// Clears per-period throttle and presentation watchdog once the latest submission achieves real display scanout.
    public func noteLatestSubmissionPresented() { lastSubmittedInstant = nil; presentationWatchdogDeadline = nil }
    public func armPresentationWatchdog(at instant: ContinuousClock.Instant? = nil) {
        presentationWatchdogDeadline = (instant ?? clock.now).advanced(by: presentationWatchdogTimeout)
    }
    public func consumeExpiredPresentationWatchdog(at instant: ContinuousClock.Instant? = nil) -> Bool {
        let now = instant ?? clock.now
        guard let dl = presentationWatchdogDeadline, now >= dl else { return false }
        presentationWatchdogDeadline = nil; return true
    }
    /// True when actively paced by the per-window `CADisplayLink` in continuous mode (skips redundant
    /// intermediate pre-prepares during high-rate output floods).
    public func isCadenceDrivenContinuous(policy: TerminalSurfacePolicyState, at instant: ContinuousClock.Instant? = nil) -> Bool {
        let now = instant ?? clock.now
        guard let dl = activeWindowDeadline, now < dl else { return false }
        return hasRecentCadenceTick(policy: policy, at: now)
    }

    public func evaluate(
        policy: TerminalSurfacePolicyState,
        interaction: TerminalInteractionPresentation,
        cursorPresent: Bool,
        cursorModeBlinks: Bool,
        hasPendingWork: Bool,
        isBlinkOnlyPending: Bool = false,
        inFlightFull: Bool = false,
        at instant: ContinuousClock.Instant? = nil
    ) -> TerminalSchedulerDecision {
        let now = instant ?? clock.now
        guard policy.isRenderable else {
            singleFrameWakePending = false
            pendingFastDropRetry = false
            activeWindowDeadline = nil
            highRefreshPreferenceDeadline = nil
            activeTier = .idle
            blinkController.suspend()
            backoffController.pauseTimerWhileHidden()
            droppedPresentationBackoffDeadline = nil; presentationWatchdogDeadline = nil
            return TerminalSchedulerDecision(
                activity: .idle, frameRateTarget: .paused, isHoldingForEraseCoalescing: false,
                isBackoffActive: false, cursorBlinkOn: blinkController.isOn, blinkPhaseChanged: false,
                requiresCadenceClock: false, canSubmitImmediately: false, nextWakeDeadline: nil, nextWakeReason: []
            )
        }

        let effectiveFocused = policy.isFocused
        let shouldBlink = cursorPresent && cursorModeBlinks && effectiveFocused
            && interaction.ime == nil && !policy.accessibility.prefersNonBlinkingCursor
        let (blinkChanged, nextBlinkDeadline) = blinkController.evaluate(
            shouldBlink: shouldBlink, cursorPresent: cursorPresent, now: now
        )
        let (holdingErase, activeCoalesceDeadline) = eraseController.evaluate(at: now)
        let (transientBackoff, transientRetryDeadline) = backoffController.evaluate(at: now)
        let droppedBackoff: Bool
        let droppedRetryDeadline: ContinuousClock.Instant?
        if let dl = droppedPresentationBackoffDeadline {
            if now < dl { droppedBackoff = true; droppedRetryDeadline = dl }
            else { droppedPresentationBackoffDeadline = nil; droppedBackoff = false; droppedRetryDeadline = nil }
        } else { droppedBackoff = false; droppedRetryDeadline = nil }

        let backoffActive = transientBackoff || droppedBackoff
        let activeRetryDeadline: ContinuousClock.Instant? = {
            if let t = transientRetryDeadline, let d = droppedRetryDeadline { return max(t, d) }
            return transientRetryDeadline ?? droppedRetryDeadline
        }()

        if interaction.isInteractiveGestureActive { armActiveWindow(tier: .interactive, now: now) }
        if let prefDl = highRefreshPreferenceDeadline, now >= prefDl { highRefreshPreferenceDeadline = nil }

        let inContinuousWindow: Bool
        if let deadline = activeWindowDeadline {
            if now < deadline {
                inContinuousWindow = true
            } else {
                activeWindowDeadline = nil
                activeTier = .idle
                inContinuousWindow = false
            }
        } else {
            inContinuousWindow = false
        }

        let activeWatchdogDeadline: ContinuousClock.Instant? = {
            guard let dl = presentationWatchdogDeadline, now < dl else { return nil }
            return dl
        }()
        let (nextWakeDeadline, nextWakeReason) = earliestWakeup(
            coalesceDeadline: activeCoalesceDeadline, retryDeadline: activeRetryDeadline,
            blinkDeadline: nextBlinkDeadline, watchdogDeadline: activeWatchdogDeadline
        )

        if backoffActive {
            return TerminalSchedulerDecision(
                activity: .idle, frameRateTarget: .paused, isHoldingForEraseCoalescing: holdingErase,
                isBackoffActive: true, cursorBlinkOn: blinkController.isOn, blinkPhaseChanged: blinkChanged,
                requiresCadenceClock: false, canSubmitImmediately: false,
                nextWakeDeadline: nextWakeDeadline, nextWakeReason: nextWakeReason
            )
        }
        if inFlightFull {
            let target = inContinuousWindow ? computeFrameRateTarget(activity: activeTier, policy: policy, isInteractiveGestureActive: interaction.isInteractiveGestureActive) : .paused
            return TerminalSchedulerDecision(
                activity: inContinuousWindow ? activeTier : .idle, frameRateTarget: target,
                isHoldingForEraseCoalescing: holdingErase, isBackoffActive: false,
                cursorBlinkOn: blinkController.isOn, blinkPhaseChanged: blinkChanged,
                requiresCadenceClock: inContinuousWindow, canSubmitImmediately: false,
                nextWakeDeadline: nextWakeDeadline, nextWakeReason: nextWakeReason
            )
        }

        if holdingErase && !inContinuousWindow && !blinkChanged {
            return TerminalSchedulerDecision(
                activity: .idle, frameRateTarget: .paused, isHoldingForEraseCoalescing: true,
                isBackoffActive: false, cursorBlinkOn: blinkController.isOn, blinkPhaseChanged: false,
                requiresCadenceClock: false, canSubmitImmediately: false,
                nextWakeDeadline: nextWakeDeadline, nextWakeReason: nextWakeReason
            )
        }

        let workReady = (hasPendingWork && !holdingErase) || blinkChanged
        let submittedThisPeriod = hasSubmittedInCurrentRefreshPeriod(policy: policy, at: now)
        let hasHighRefreshPref = highRefreshPreferenceDeadline != nil

        let resolvedActivity: TerminalRefreshActivity
        if inContinuousWindow {
            resolvedActivity = activeTier
        } else if blinkChanged || (workReady && isBlinkOnlyPending && !singleFrameWakePending) {
            resolvedActivity = .blinkOnly
        } else if workReady {
            resolvedActivity = hasHighRefreshPref ? .interactive : .discreteUpdate
        } else {
            resolvedActivity = .idle
        }

        let cadenceRunning = hasRecentCadenceTick(policy: policy, at: now)
        let canSubmitNow = workReady && !submittedThisPeriod && !pendingFastDropRetry && (!inContinuousWindow || !cadenceRunning)
        let needsCoalescedTick = workReady && (submittedThisPeriod || pendingFastDropRetry)
        let requiresCadence = inContinuousWindow || needsCoalescedTick

        var target = computeFrameRateTarget(activity: resolvedActivity, policy: policy, isInteractiveGestureActive: interaction.isInteractiveGestureActive)
        if !requiresCadence { target.shouldPauseDisplayLink = true }

        return TerminalSchedulerDecision(
            activity: resolvedActivity,
            frameRateTarget: target,
            isHoldingForEraseCoalescing: holdingErase,
            isBackoffActive: false,
            cursorBlinkOn: blinkController.isOn,
            blinkPhaseChanged: blinkChanged,
            requiresCadenceClock: requiresCadence,
            canSubmitImmediately: canSubmitNow,
            nextWakeDeadline: nextWakeDeadline,
            nextWakeReason: nextWakeReason
        )
    }

    private func armActiveWindow(tier: TerminalRefreshActivity, now: ContinuousClock.Instant) {
        activeWindowDeadline = now.advanced(by: activeWindowDuration)
        if tier.rawValue > activeTier.rawValue || activeTier == .idle || activeTier == .discreteUpdate {
            activeTier = tier
        }
    }

    private func computeFrameRateTarget(
        activity: TerminalRefreshActivity, policy: TerminalSurfacePolicyState, isInteractiveGestureActive: Bool
    ) -> TerminalFrameRateTarget {
        guard activity != .idle else { return .paused }
        let hardwareCap = Float(min(120, max(1, policy.displayMaxRefreshRateHz)))
        let powerCap = policy.isLowPowerModeEnabled ? min(hardwareCap, 60.0) : hardwareCap
        switch activity {
        case .idle:
            return .paused
        case .blinkOnly:
            let rate = min(powerCap, 60.0)
            return TerminalFrameRateTarget(minimumHz: min(rate, 2.0), maximumHz: rate, preferredHz: min(rate, 30.0), shouldPauseDisplayLink: false)
        case .discreteUpdate:
            let cap = policy.isFocused ? powerCap : min(powerCap, 60.0)
            return TerminalFrameRateTarget(minimumHz: min(cap, 30.0), maximumHz: cap, preferredHz: cap, shouldPauseDisplayLink: false)
        case .continuousOutput:
            let cap = policy.isFocused ? powerCap : min(powerCap, 60.0)
            let minHz = policy.isLowPowerModeEnabled ? min(cap, 30.0) : min(cap, 60.0)
            return TerminalFrameRateTarget(minimumHz: minHz, maximumHz: cap, preferredHz: cap, shouldPauseDisplayLink: false)
        case .interactive:
            let cap = (policy.isFocused || isInteractiveGestureActive) ? powerCap : min(powerCap, 60.0)
            let minHz = policy.isLowPowerModeEnabled ? min(cap, 30.0) : min(cap, 60.0)
            return TerminalFrameRateTarget(minimumHz: minHz, maximumHz: cap, preferredHz: cap, shouldPauseDisplayLink: false)
        }
    }

    private func earliestWakeup(
        coalesceDeadline: ContinuousClock.Instant?, retryDeadline: ContinuousClock.Instant?,
        blinkDeadline: ContinuousClock.Instant?, watchdogDeadline: ContinuousClock.Instant?
    ) -> (ContinuousClock.Instant?, RenderInvalidationReasons) {
        var best: ContinuousClock.Instant?
        var reasons: RenderInvalidationReasons = []
        for (candidate, reason) in [
            (coalesceDeadline, RenderInvalidationReasons.content),
            (retryDeadline, RenderInvalidationReasons.retry),
            (blinkDeadline, RenderInvalidationReasons.blink),
            (watchdogDeadline, RenderInvalidationReasons())
        ] {
            guard let candidate else { continue }
            if let current = best {
                if candidate < current { best = candidate; reasons = reason }
                else if candidate == current { reasons.formUnion(reason) }
            } else { best = candidate; reasons = reason }
        }
        return (best, reasons)
    }
}
