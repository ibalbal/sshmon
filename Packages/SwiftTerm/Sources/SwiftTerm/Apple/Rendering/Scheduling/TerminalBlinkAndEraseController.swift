import Foundation

/// Monotonic-clock-derived cursor blink phase controller (§5.2.1 & §6.3).
///
/// Guarantees:
/// - 500 ms half-period (1 s full cycle); never backfills missed toggles after stalls.
/// - Immediate solid-on on focus gain, keystroke, or IME start; stays solid-on for 500 ms after last keystroke.
/// - Stops timer when unfocused, IME composing, cursor hidden/offscreen, surface non-renderable, or
///   `accessibility.prefersNonBlinkingCursor == true`.
struct TerminalCursorBlinkController: Sendable {
    let blinkInterval: Duration
    private var anchor: ContinuousClock.Instant?
    private(set) var isOn: Bool = true
    private var wasBlinkEnabled: Bool = false
    /// Latched when `resetSolid` turns a dark cursor back on so `evaluate` MUST emit a lit-phase
    /// redraw request even when echo is disabled and no terminal content changed (S5).
    private var pendingLitRedraw: Bool = false

    init(blinkInterval: Duration = .milliseconds(500)) {
        self.blinkInterval = blinkInterval
    }

    @discardableResult
    mutating func resetSolid(at now: ContinuousClock.Instant) -> Bool {
        let wasDark = !isOn
        anchor = now
        isOn = true
        if wasDark {
            pendingLitRedraw = true
        }
        return wasDark
    }

    mutating func suspend() {
        wasBlinkEnabled = false
    }

    mutating func resetForUnbind() {
        anchor = nil
        isOn = true
        wasBlinkEnabled = false
        pendingLitRedraw = false
    }

    mutating func evaluate(
        shouldBlink: Bool,
        cursorPresent: Bool,
        now: ContinuousClock.Instant
    ) -> (changed: Bool, nextDeadline: ContinuousClock.Instant?) {
        let forcedLit = pendingLitRedraw && cursorPresent
        pendingLitRedraw = false

        guard shouldBlink else {
            let changed = (!isOn && cursorPresent) || forcedLit
            isOn = true
            anchor = nil
            wasBlinkEnabled = false
            return (changed, nil)
        }

        let base: ContinuousClock.Instant
        if let existing = anchor, wasBlinkEnabled {
            base = existing
        } else {
            base = now
            anchor = now
            wasBlinkEnabled = true
        }

        let intervalNs = max(1, TerminalTimingRingBuffer.nanoseconds(from: blinkInterval))
        let elapsedNs = TerminalTimingRingBuffer.nanoseconds(from: base.duration(to: now))
        let step = elapsedNs / intervalNs
        let desiredOn = (step % 2 == 0)
        let changed = (desiredOn != isOn) || forcedLit
        isOn = desiredOn

        let nextStepNs = (step &+ 1).multipliedReportingOverflow(by: intervalNs)
        let offsetNs = nextStepNs.overflow ? UInt64(Int64.max) : min(nextStepNs.partialValue, UInt64(Int64.max))
        return (changed, base.advanced(by: .nanoseconds(Int64(offsetNs))))
    }
}

/// Bounded coalescing guard for non-DEC destructive erases and DEC+resize crossover (§5.2.1 & S6).
///
/// Tracks per-surface monotonic `eraseRevision`, `synchronizedRevision`, and `resizeInterruptedSyncRevision`.
/// Hard deadlines are computed from `hint.lastMutationTime` (subtracting elapsed time before render-thread
/// arrival; if already past hard deadline or quiet settle window, presents immediately).
/// Full DEC 2026 atomic commits never add extra hold. Standalone `clear` always presents by `maxWindow`.
struct TerminalEraseCoalescingController: Sendable {
    let policy: TerminalEraseCoalescingPolicy

    private var lastSeenEraseRevision: UInt64 = 0
    private var lastSeenSynchronizedRevision: UInt64 = 0
    private var lastSeenResizeInterruptedSyncRevision: UInt64 = 0
    private var windowStart: ContinuousClock.Instant?
    private var maxDeadline: ContinuousClock.Instant?
    private var targetDeadline: ContinuousClock.Instant?

    init(policy: TerminalEraseCoalescingPolicy = .default) {
        self.policy = policy
    }

    var isActive: Bool { targetDeadline != nil }

    mutating func resetForSessionSwitch() {
        lastSeenEraseRevision = 0
        lastSeenSynchronizedRevision = 0
        lastSeenResizeInterruptedSyncRevision = 0
        clearHold()
    }

    mutating func clearHold() {
        windowStart = nil
        maxDeadline = nil
        targetDeadline = nil
    }

    mutating func noteContentUpdate(
        hint: TerminalFrameUpdateHint,
        hasPreviousCompleteScene: Bool,
        isRecentInteractive: Bool,
        now: ContinuousClock.Instant
    ) {
        let syncAdvanced = hint.synchronizedRevision > lastSeenSynchronizedRevision
        let resizeSyncInterrupted = hint.resizeInterruptedSyncRevision > lastSeenResizeInterruptedSyncRevision
        let eraseAdvanced = hint.eraseRevision > lastSeenEraseRevision

        lastSeenSynchronizedRevision = max(lastSeenSynchronizedRevision, hint.synchronizedRevision)
        lastSeenResizeInterruptedSyncRevision = max(lastSeenResizeInterruptedSyncRevision, hint.resizeInterruptedSyncRevision)
        lastSeenEraseRevision = max(lastSeenEraseRevision, hint.eraseRevision)

        // Full DEC 2026 atomic commit (not interrupted by resize) presents immediately with zero extra hold.
        if syncAdvanced && !resizeSyncInterrupted {
            clearHold()
            return
        }
        guard hasPreviousCompleteScene else { return }

        let settle = isRecentInteractive ? policy.interactiveSettleDuration : policy.normalSettleDuration
        let maxWindow = isRecentInteractive ? policy.interactiveMaxWindow : policy.normalMaxWindow
        let mutationOrigin: ContinuousClock.Instant
        if let stamped = hint.lastMutationTime, stamped <= now {
            mutationOrigin = stamped
        } else {
            mutationOrigin = now
        }

        if eraseAdvanced || resizeSyncInterrupted {
            if windowStart == nil {
                windowStart = mutationOrigin
                maxDeadline = mutationOrigin.advanced(by: maxWindow)
            }
            if let hardCap = maxDeadline {
                if now >= hardCap {
                    clearHold()
                    return
                }
                let settleDeadline = mutationOrigin.advanced(by: settle)
                let resolved = settleDeadline < hardCap ? settleDeadline : hardCap
                if now >= resolved {
                    clearHold()
                } else {
                    targetDeadline = resolved
                }
            }
        } else if let hardCap = maxDeadline {
            if now >= hardCap {
                clearHold()
                return
            }
            let settleDeadline = mutationOrigin.advanced(by: settle)
            let resolved = settleDeadline < hardCap ? settleDeadline : hardCap
            if now >= resolved {
                clearHold()
            } else {
                targetDeadline = resolved
            }
        }
    }

    mutating func evaluate(at now: ContinuousClock.Instant) -> (holding: Bool, deadline: ContinuousClock.Instant?) {
        guard let deadline = targetDeadline else {
            return (false, nil)
        }
        if now < deadline {
            return (true, deadline)
        }
        clearHold()
        return (false, nil)
    }
}

/// Bounded exponential retry backoff preventing 120 Hz busy spinning on temporary GPU failures.
/// Reset ONLY after an actual successful GPU completion (B6.4 — never reset on submit alone).
struct TerminalRetryBackoffController: Sendable {
    let baseDelay: Duration
    let maxDelay: Duration

    private(set) var consecutiveFailures: Int = 0
    private var retryNotBefore: ContinuousClock.Instant?

    init(baseDelay: Duration = .milliseconds(8), maxDelay: Duration = .milliseconds(250)) {
        self.baseDelay = baseDelay
        self.maxDelay = maxDelay
    }

    @discardableResult
    mutating func recordFailure(at now: ContinuousClock.Instant) -> ContinuousClock.Instant {
        consecutiveFailures += 1
        let shift = min(consecutiveFailures - 1, 10)
        let multiplier = UInt64(1 << shift)
        let baseNs = TerminalTimingRingBuffer.nanoseconds(from: baseDelay)
        let maxNs = TerminalTimingRingBuffer.nanoseconds(from: maxDelay)
        let scaled = baseNs.multipliedReportingOverflow(by: multiplier)
        let delayNs = scaled.overflow ? maxNs : min(maxNs, scaled.partialValue)
        let deadline = now.advanced(by: .nanoseconds(Int64(min(delayNs, UInt64(Int64.max)))))
        retryNotBefore = deadline
        return deadline
    }

    mutating func reset() {
        consecutiveFailures = 0
        retryNotBefore = nil
    }

    mutating func pauseTimerWhileHidden() {
        retryNotBefore = nil
    }

    mutating func evaluate(at now: ContinuousClock.Instant) -> (isBackedOff: Bool, deadline: ContinuousClock.Instant?) {
        guard let deadline = retryNotBefore else {
            return (false, nil)
        }
        if now < deadline {
            return (true, deadline)
        }
        retryNotBefore = nil
        return (false, nil)
    }
}

/// Tracks the latest unpresented target scene revision without any permanent frame-dropping cap (B6.1).
///
/// Behavior:
/// - First `fastRetryCount` (3) dropped presentations retry immediately on the next display-link tick.
/// - Subsequent drops enter bounded exponential backoff (`baseDelay`..`maxDelay`) — NEVER dropping permanently.
/// - Only cleared when a real non-zero `presentedTime > 0` confirms `sceneRevision >= targetSceneRevision`.
/// - Pauses retry timer while hidden (`noteHidden`) and proactively retries immediately on visibility resume.
struct TerminalDroppedPresentationTracker: Sendable {
    let fastRetryCount: Int
    let baseDelay: Duration
    let maxDelay: Duration

    private(set) var targetSceneRevision: UInt64 = 0
    private(set) var targetWasEffective: Bool = false
    private(set) var droppedAttempts: Int = 0
    private var retryNotBefore: ContinuousClock.Instant?

    init(
        fastRetryCount: Int = 3,
        baseDelay: Duration = .milliseconds(16),
        maxDelay: Duration = .milliseconds(500)
    ) {
        self.fastRetryCount = max(1, fastRetryCount)
        self.baseDelay = baseDelay
        self.maxDelay = maxDelay
    }

    var hasUnpresentedTarget: Bool { targetSceneRevision > 0 }

    mutating func noteSubmitted(sceneRevision: UInt64, isEffective: Bool) {
        if sceneRevision > targetSceneRevision {
            targetSceneRevision = sceneRevision
            // Fresh scene gets fresh fast-retry budget while keeping any pending effective flag.
            droppedAttempts = 0
            retryNotBefore = nil
        }
        if isEffective {
            targetWasEffective = true
        }
    }

    /// Clears the target ONLY when `presentedSceneRevision >= targetSceneRevision`.
    /// An older in-flight submission presenting NEVER clears a newer unpresented target (B6.1).
    @discardableResult
    mutating func noteRealPresentation(sceneRevision: UInt64) -> Bool {
        guard targetSceneRevision > 0, sceneRevision >= targetSceneRevision else {
            return false
        }
        reset()
        return true
    }

    /// Records a `presentedTime == 0` drop. Returns whether immediate fast retry applies and any backoff deadline.
    mutating func noteDropped(
        sceneRevision: UInt64,
        wasEffective: Bool,
        at now: ContinuousClock.Instant
    ) -> (shouldRetry: Bool, isFastRetry: Bool, retryDeadline: ContinuousClock.Instant?) {
        if sceneRevision > targetSceneRevision {
            targetSceneRevision = sceneRevision
        }
        if wasEffective {
            targetWasEffective = true
        }
        guard targetSceneRevision > 0 else {
            return (false, false, nil)
        }
        droppedAttempts += 1
        if droppedAttempts <= fastRetryCount {
            retryNotBefore = nil
            return (true, true, nil)
        }
        let backoffStep = droppedAttempts - fastRetryCount - 1
        let shift = min(backoffStep, 10)
        let multiplier = UInt64(1 << shift)
        let baseNs = TerminalTimingRingBuffer.nanoseconds(from: baseDelay)
        let maxNs = TerminalTimingRingBuffer.nanoseconds(from: maxDelay)
        let scaled = baseNs.multipliedReportingOverflow(by: multiplier)
        let delayNs = scaled.overflow ? maxNs : min(maxNs, scaled.partialValue)
        let deadline = now.advanced(by: .nanoseconds(Int64(min(delayNs, UInt64(Int64.max)))))
        retryNotBefore = deadline
        return (true, false, deadline)
    }

    mutating func noteHidden() {
        retryNotBefore = nil
    }

    /// Resets backoff and returns whether an unpresented target must proactively retry on becoming visible.
    @discardableResult
    mutating func noteBecameVisible() -> Bool {
        droppedAttempts = 0
        retryNotBefore = nil
        return targetSceneRevision > 0
    }

    mutating func evaluate(at now: ContinuousClock.Instant) -> (isBackedOff: Bool, deadline: ContinuousClock.Instant?) {
        guard targetSceneRevision > 0, let deadline = retryNotBefore else {
            return (false, nil)
        }
        if now < deadline {
            return (true, deadline)
        }
        retryNotBefore = nil
        return (false, nil)
    }

    mutating func reset() {
        targetSceneRevision = 0
        targetWasEffective = false
        droppedAttempts = 0
        retryNotBefore = nil
    }
}
