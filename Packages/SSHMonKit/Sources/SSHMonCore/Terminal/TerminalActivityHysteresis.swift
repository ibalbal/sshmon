import Foundation

/// Reusable asymmetric hysteresis tracker preventing mid-frame / thinking-pause activity flapping
/// across both macOS and iOS Tier-3 viewport observers.
public struct TerminalActivityHysteresis: Equatable, Sendable {
    public static let trailingProbeSettleDuration: Duration = .milliseconds(250)
    public static let defaultIdleConfirmDwell: Duration = .milliseconds(1_200)
    public static let defaultQuietSettleDwell: Duration = .milliseconds(3_500)
    public static let defaultShellQuietSettleDwell: Duration = .milliseconds(1_200)

    public struct Update: Equatable, Sendable {
        public let signal: TerminalScreenActivitySignal
        public let state: TerminalViewportActivityState
        public let changed: Bool
        public let enteredWaitingApproval: Bool
        public let completedTurnAfterBusy: Bool
        public let nextSettleDeadline: ContinuousClock.Instant?
    }

    public let idleConfirmDwell: Duration
    public let quietSettleDwell: Duration

    public private(set) var signal: TerminalScreenActivitySignal = .none
    public private(set) var state: TerminalViewportActivityState = .idle
    public private(set) var detectedAgent: TerminalDetectedAgent?
    public private(set) var pendingSettleDeadline: ContinuousClock.Instant?
    public private(set) var lastProbeAt: ContinuousClock.Instant?

    private var pendingIdleSignal: TerminalScreenActivitySignal?
    private var pendingIdleSince: ContinuousClock.Instant?
    private var sawBusyInCurrentTurn = false

    public init(
        idleConfirmDwell: Duration = TerminalActivityHysteresis.defaultIdleConfirmDwell,
        quietSettleDwell: Duration = TerminalActivityHysteresis.defaultQuietSettleDwell
    ) {
        self.idleConfirmDwell = idleConfirmDwell
        self.quietSettleDwell = quietSettleDwell
    }

    public func shouldThrottle(now: ContinuousClock.Instant, minInterval: Duration) -> Bool {
        guard let lastProbeAt else { return false }
        return now - lastProbeAt < minInterval
    }

    /// Feeds a fresh analysis (or `nil` during an active DEC 2026 synchronized-output frame, which holds state).
    @discardableResult
    public mutating func ingest(
        _ analysis: TerminalViewportAnalysis?,
        now: ContinuousClock.Instant = .now
    ) -> Update {
        guard let analysis else {
            return Update(
                signal: signal,
                state: state,
                changed: false,
                enteredWaitingApproval: false,
                completedTurnAfterBusy: false,
                nextSettleDeadline: pendingSettleDeadline
            )
        }
        lastProbeAt = now
        if let agent = analysis.detectedAgent {
            detectedAgent = agent
        }

        let prevSignal = signal
        let prevState = state

        switch analysis.signal {
        case .aiWaitingApproval:
            clearPendingIdle()
            sawBusyInCurrentTurn = false
            signal = .aiWaitingApproval
            state = analysis.activity
            return Update(
                signal: signal,
                state: state,
                changed: prevSignal != signal || prevState != state,
                enteredWaitingApproval: !prevState.isWaitingApproval,
                completedTurnAfterBusy: false,
                nextSettleDeadline: nil
            )

        case .aiBusy:
            clearPendingIdle()
            sawBusyInCurrentTurn = true
            signal = .aiBusy
            state = analysis.activity
            return Update(
                signal: signal,
                state: state,
                changed: prevSignal != signal || prevState != state,
                enteredWaitingApproval: false,
                completedTurnAfterBusy: false,
                nextSettleDeadline: nil
            )

        case .shellPromptReturn:
            clearPendingIdle()
            let completed = sawBusyInCurrentTurn
            sawBusyInCurrentTurn = false
            detectedAgent = nil
            signal = .shellPromptReturn
            state = .idle
            return Update(
                signal: signal,
                state: state,
                changed: prevSignal != signal || prevState != state,
                enteredWaitingApproval: false,
                completedTurnAfterBusy: completed,
                nextSettleDeadline: nil
            )

        case .aiIdlePrompt, .none:
            if signal == .aiBusy || state != .idle {
                if signal == .aiWaitingApproval && analysis.signal == .aiIdlePrompt {
                    clearPendingIdle()
                    sawBusyInCurrentTurn = false
                    signal = .aiIdlePrompt
                    state = .idle
                    return Update(
                        signal: signal,
                        state: state,
                        changed: true,
                        enteredWaitingApproval: false,
                        completedTurnAfterBusy: false,
                        nextSettleDeadline: nil
                    )
                }
                let since = pendingIdleSince ?? now
                pendingIdleSince = since
                pendingIdleSignal = (pendingIdleSignal == .aiIdlePrompt && analysis.signal == .none)
                    ? .aiIdlePrompt
                    : analysis.signal
                let effectiveDwell: Duration = (signal == .aiWaitingApproval || pendingIdleSignal == .aiIdlePrompt)
                    ? idleConfirmDwell
                    : quietSettleDwell
                let deadline = since + effectiveDwell
                pendingSettleDeadline = deadline
                if now >= deadline {
                    return commitPendingIdle()
                }
                return Update(
                    signal: signal,
                    state: state,
                    changed: false,
                    enteredWaitingApproval: false,
                    completedTurnAfterBusy: false,
                    nextSettleDeadline: deadline
                )
            }

            clearPendingIdle()
            signal = analysis.signal
            state = .idle
            return Update(
                signal: signal,
                state: state,
                changed: prevSignal != signal || prevState != state,
                enteredWaitingApproval: false,
                completedTurnAfterBusy: false,
                nextSettleDeadline: nil
            )
        }
    }

    /// Commits a pending busy/approval -> idle transition once its hysteresis deadline has elapsed.
    @discardableResult
    public mutating func settleIfDue(now: ContinuousClock.Instant = .now) -> Update {
        guard let deadline = pendingSettleDeadline, now >= deadline else {
            return Update(
                signal: signal,
                state: state,
                changed: false,
                enteredWaitingApproval: false,
                completedTurnAfterBusy: false,
                nextSettleDeadline: pendingSettleDeadline
            )
        }
        return commitPendingIdle()
    }

    public mutating func reset() {
        clearPendingIdle()
        signal = .none
        state = .idle
        detectedAgent = nil
        lastProbeAt = nil
        sawBusyInCurrentTurn = false
    }

    private mutating func commitPendingIdle() -> Update {
        let target = pendingIdleSignal ?? .none
        let prevSignal = signal
        let prevState = state
        let completed = sawBusyInCurrentTurn
        clearPendingIdle()
        sawBusyInCurrentTurn = false
        signal = target
        state = .idle
        return Update(
            signal: signal,
            state: state,
            changed: prevSignal != signal || prevState != state,
            enteredWaitingApproval: false,
            completedTurnAfterBusy: completed,
            nextSettleDeadline: nil
        )
    }

    private mutating func clearPendingIdle() {
        pendingIdleSignal = nil
        pendingIdleSince = nil
        pendingSettleDeadline = nil
    }
}
