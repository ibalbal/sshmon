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
    /// or a coalesced redraw waiting for its next refresh opportunity).
    /// False when idle, hidden, backed off, or a single discrete update submits immediately.
    public let requiresCadenceClock: Bool
    /// True when the surface may immediately call `nextDrawable()`, encode, and commit right now
    /// on the render thread wakeup without waiting for a cadence tick (discrete update not yet
    /// submitted in the current refresh period, or first frame exiting idle).
    public let canSubmitImmediately: Bool
    public let nextWakeDeadline: ContinuousClock.Instant?
    public let nextWakeReason: RenderInvalidationReasons

    public init(
        activity: TerminalRefreshActivity, frameRateTarget: TerminalFrameRateTarget,
        isHoldingForEraseCoalescing: Bool, isBackoffActive: Bool,
        cursorBlinkOn: Bool, blinkPhaseChanged: Bool,
        requiresCadenceClock: Bool = false, canSubmitImmediately: Bool = false,
        nextWakeDeadline: ContinuousClock.Instant?, nextWakeReason: RenderInvalidationReasons
    ) {
        self.activity = activity; self.frameRateTarget = frameRateTarget
        self.isHoldingForEraseCoalescing = isHoldingForEraseCoalescing; self.isBackoffActive = isBackoffActive
        self.cursorBlinkOn = cursorBlinkOn; self.blinkPhaseChanged = blinkPhaseChanged
        self.requiresCadenceClock = requiresCadenceClock; self.canSubmitImmediately = canSubmitImmediately
        self.nextWakeDeadline = nextWakeDeadline; self.nextWakeReason = nextWakeReason
    }
}

/// Per-pane adaptive refresh rate, cursor blink, non-DEC erase coalescing, retry backoff, and
/// on-demand `nextDrawable()` vs per-window cadence-clock pacing scheduler (§5.2.1「取缓冲方式改定」).
///
/// Confined to the owning window render thread:
/// - Discrete updates (echo, sporadic output, cursor lit-phase, single-step selection, appearance switch)
///   submit IMMEDIATELY when this surface has not yet submitted in the current refresh period (`T`);
///   if already submitted this period, coalesce until the next tick or refresh deadline.
/// - Continuous mode (active scroll/drag/resize gesture, sustained high-rate output burst) is paced
///   by the per-window `CADisplayLink` cadence clock (≤ 1 submit/tick), with exact 500 ms exit ceiling.
/// - When no surface is in continuous mode or awaiting a coalesced tick, the cadence clock is paused.
public final class TerminalFrameScheduler {
    public let clock: any TerminalRenderClock
    public let erasePolicy: TerminalEraseCoalescingPolicy
    public let activeWindowDuration: Duration
    public let burstDetectionWindow: Duration
    /// How long a presentation receipt may lag the GPU completion of its frame before the
    /// receipt counts as lost. After completion the drawable still waits in the compositor
    /// queue for several refresh periods, longer under load, so a late receipt is not a drop.
    /// It bounds only the recovery of a lost receipt: newer content never waits for it.
    public let presentationWatchdogTimeout: Duration

    private var blinkController: TerminalCursorBlinkController
    private var eraseController: TerminalEraseCoalescingController
    private var backoffController: TerminalRetryBackoffController
    private var dropBackoff = TerminalRetryBackoffController(
        baseDelay: .milliseconds(16), maxDelay: .milliseconds(500), immediateRetries: 3
    )
    private var presentationWatchdogDeadline: ContinuousClock.Instant?

    private var activeWindowDeadline: ContinuousClock.Instant?
    private var activeTier: TerminalRefreshActivity = .idle
    private var highRefreshPreferenceDeadline: ContinuousClock.Instant?
    private var lastContentUpdateTime: ContinuousClock.Instant?
    private var lastSubmittedInstant: ContinuousClock.Instant?
    private var blinkPreemptionInputSeq: UInt64 = 0
    private var hasPendingEchoPreemption: Bool = false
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
        presentationWatchdogTimeout: Duration = .milliseconds(500)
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
        dropBackoff.reset(); presentationWatchdogDeadline = nil
        activeWindowDeadline = nil; activeTier = .idle
        lastContentUpdateTime = nil; lastSubmittedInstant = nil
        blinkPreemptionInputSeq = 0; hasPendingEchoPreemption = false
    }

    /// Clears all pending timers (blink, erase coalescing, retry backoff, watchdog, active window) on `unbind()` (S5).
    public func resetForUnbind() {
        blinkController.resetForUnbind(); eraseController.resetForSessionSwitch(); backoffController.reset()
        dropBackoff.reset(); presentationWatchdogDeadline = nil
        activeWindowDeadline = nil; highRefreshPreferenceDeadline = nil
        activeTier = .idle; lastContentUpdateTime = nil; lastSubmittedInstant = nil
        blinkPreemptionInputSeq = 0; hasPendingEchoPreemption = false
        lastObservedInputSequence = 0; lastContentInputSequence = 0
        wasFocused = false; wasIMEActive = false
    }

    /// Records arrival of a per-window `CADisplayLink` tick, opening a fresh refresh period.
    public func noteCadenceTick(periodDuration: Duration? = nil, at instant: ContinuousClock.Instant? = nil) {
        lastCadenceTickInstant = instant ?? clock.now; blinkPreemptionInputSeq = 0; hasPendingEchoPreemption = false
        if let periodDuration { lastCadencePeriodDuration = periodDuration }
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
        let nominal = UInt64(1_000_000_000 / max(1, policy.displayMaxRefreshRateHz))
        if let measured = lastCadencePeriodDuration {
            let ns = TerminalTimingRingBuffer.nanoseconds(from: measured)
            if ns >= 2_000_000 { return min(ns, nominal * 2) }
        }
        return nominal
    }

    private func hasRecentCadenceTick(policy: TerminalSurfacePolicyState, at now: ContinuousClock.Instant) -> Bool {
        guard let lastTick = lastCadenceTickInstant else { return false }
        let periodNs = refreshPeriodNanoseconds(policy: policy)
        let elapsedNs = TerminalTimingRingBuffer.nanoseconds(from: lastTick.duration(to: now))
        return elapsedNs < periodNs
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
        dropBackoff.reset()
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
        let isSmallDiscreteEcho = isRecentInteractive && !isInteractiveGestureActive
            && hint.changedRowCount >= 1 && hint.changedRowCount <= 2 && hint.touchesCursorRow
        if isFirstResponseToDiscreteInput { lastContentInputSequence = lastObservedInputSequence }
        if isSmallDiscreteEcho && blinkPreemptionInputSeq != 0 && blinkPreemptionInputSeq <= lastObservedInputSequence {
            hasPendingEchoPreemption = true
        }
        let isBurst: Bool
        if isFirstResponseToDiscreteInput || isSmallInteractiveEcho { isBurst = false }
        else if let prev = lastContentUpdateTime, prev.duration(to: now) <= burstDetectionWindow { isBurst = true }
        else { isBurst = hint.changedRowCount > 4 }
        if isBurst { hasPendingEchoPreemption = false }
        if isInteractiveGestureActive { blinkPreemptionInputSeq = 0; hasPendingEchoPreemption = false }
        lastContentUpdateTime = now

        if isInteractiveGestureActive {
            armActiveWindow(tier: .interactive, now: now)
        } else if isBurst {
            armActiveWindow(tier: .continuousOutput, now: now)
        }
    }

    public func noteDiscreteWake(isTransformGesture: Bool = false, at instant: ContinuousClock.Instant? = nil) {
        let now = instant ?? clock.now
        dropBackoff.reset()
        if isTransformGesture {
            armActiveWindow(tier: .interactive, now: now)
        }
    }

    /// Marks a frame submitted at `instant`. Records submission timestamp for refresh-period coalescing
    /// without resetting transient failure backoff;
    /// backoff is reset ONLY on actual GPU completion success via `markCompletionSucceeded()` (B6.4).
    public func markFrameSubmitted(
        armWatchdog: Bool = false, isBlinkOnly: Bool = false,
        includesContentUpdate: Bool = true, at instant: ContinuousClock.Instant? = nil
    ) {
        let now = instant ?? clock.now; lastSubmittedInstant = now
        if isBlinkOnly {
            if lastObservedInputSequence > lastContentInputSequence { blinkPreemptionInputSeq = lastObservedInputSequence }
        } else if includesContentUpdate {
            blinkPreemptionInputSeq = 0; hasPendingEchoPreemption = false
        }
        presentationWatchdogDeadline = armWatchdog ? now.advanced(by: presentationWatchdogTimeout) : nil
    }

    public func markCompletionSucceeded() { backoffController.reset() }
    func recordDroppedPresentation(at now: ContinuousClock.Instant) {
        presentationWatchdogDeadline = nil
        dropBackoff.recordFailure(at: now)
    }
    @discardableResult
    public func recordTransientFailure(at instant: ContinuousClock.Instant? = nil) -> ContinuousClock.Instant {
        presentationWatchdogDeadline = nil
        return backoffController.recordFailure(at: instant ?? clock.now)
    }
    public func clearRetryBackoff() {
        backoffController.reset(); dropBackoff.reset(); presentationWatchdogDeadline = nil
    }
    public func resetSubmissionPacingForNewSurface() { lastSubmittedInstant = nil; blinkPreemptionInputSeq = 0; hasPendingEchoPreemption = false; lastCadenceTickInstant = nil; presentationWatchdogDeadline = nil }
    /// Clears per-period throttle and presentation watchdog once the latest submission achieves real display scanout.
    public func noteLatestSubmissionPresented() { lastSubmittedInstant = nil; blinkPreemptionInputSeq = 0; hasPendingEchoPreemption = false; presentationWatchdogDeadline = nil; dropBackoff.reset() }
    /// True once the latest submission's receipt is a full timeout past its GPU completion.
    /// Until the GPU finishes, or while the compositor may still report, the watchdog moves
    /// its deadline to that point instead of declaring a drop.
    func consumeOverduePresentationReceipt(gpuCompletedAt: ContinuousClock.Instant?, at now: ContinuousClock.Instant) -> Bool {
        guard let dl = presentationWatchdogDeadline, now >= dl else { return false }
        let overdueAt = (gpuCompletedAt ?? now).advanced(by: presentationWatchdogTimeout)
        guard gpuCompletedAt == nil || now < overdueAt else { presentationWatchdogDeadline = nil; return true }
        presentationWatchdogDeadline = overdueAt; return false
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
            activeWindowDeadline = nil
            highRefreshPreferenceDeadline = nil
            activeTier = .idle
            blinkController.suspend()
            backoffController.pauseTimerWhileHidden()
            dropBackoff.reset(); presentationWatchdogDeadline = nil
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
        let (droppedBackoff, droppedRetryDeadline) = dropBackoff.evaluate(at: now)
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
        // Anchor the next opportunity to the last actual submit/tick, never to the
        // latest input. Continuous input cannot keep sliding this deadline forward.
        let workReady = (hasPendingWork && !holdingErase) || blinkChanged
        let period = refreshPeriodDuration(policy: policy)
        // A dark-cursor blink-reset on keydown must not throttle that key's small discrete character echo
        // (and neither `.surface` redraws nor bulk multi-row background output can consume this preemption slot).
        let allowEchoPreemptBlink = hasPendingEchoPreemption && hasPendingWork && !isBlinkOnlyPending && !interaction.isInteractiveGestureActive
        let submitBoundary = (!allowEchoPreemptBlink && hasSubmittedInCurrentRefreshPeriod(policy: policy, at: now))
            ? lastSubmittedInstant?.advanced(by: period) : nil
        let tickBoundary = inContinuousWindow ? lastCadenceTickInstant?.advanced(by: period) : nil
        let boundary = max(submitBoundary ?? now, tickBoundary ?? now)
        let pacingDeadline = boundary > now ? boundary : nil
        let canSubmitNow = workReady && pacingDeadline == nil
        let requiresCadence = (inContinuousWindow && (activeTier == .interactive || workReady))
            || (workReady && !canSubmitNow)
        let cadenceDeadline: ContinuousClock.Instant?
        if backoffActive || holdingErase {
            cadenceDeadline = nil
        } else if workReady && !inFlightFull {
            cadenceDeadline = pacingDeadline
        } else {
            cadenceDeadline = requiresCadence && !interaction.isInteractiveGestureActive ? activeWindowDeadline : nil
        }
        let (nextWakeDeadline, nextWakeReason) = earliestWakeup(
            coalesceDeadline: activeCoalesceDeadline, retryDeadline: activeRetryDeadline,
            blinkDeadline: nextBlinkDeadline, watchdogDeadline: activeWatchdogDeadline, cadenceDeadline: cadenceDeadline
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

        let hasHighRefreshPref = highRefreshPreferenceDeadline != nil

        let resolvedActivity: TerminalRefreshActivity
        if inContinuousWindow {
            resolvedActivity = activeTier
        } else if blinkChanged || (workReady && isBlinkOnlyPending) {
            resolvedActivity = .blinkOnly
        } else if workReady {
            resolvedActivity = hasHighRefreshPref ? .interactive : .discreteUpdate
        } else {
            resolvedActivity = .idle
        }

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
        if tier.rawValue > activeTier.rawValue {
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
        blinkDeadline: ContinuousClock.Instant?, watchdogDeadline: ContinuousClock.Instant?, cadenceDeadline: ContinuousClock.Instant?
    ) -> (ContinuousClock.Instant?, RenderInvalidationReasons) {
        var best: ContinuousClock.Instant?
        var reasons: RenderInvalidationReasons = []
        for (candidate, reason) in [
            (coalesceDeadline, RenderInvalidationReasons.content),
            (retryDeadline, RenderInvalidationReasons.retry),
            (blinkDeadline, RenderInvalidationReasons.blink),
            (watchdogDeadline, RenderInvalidationReasons()),
            (cadenceDeadline, RenderInvalidationReasons())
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
