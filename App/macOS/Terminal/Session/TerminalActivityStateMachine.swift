import Foundation
import SSHMonCore

/// Pure value-type state machine modeling foreground shell/CLI/TUI activity with
/// multi-signal fusion (OSC 133, OSC 9;4, OSC 0/1/2 titles, live viewport probe, output bursts)
/// and asymmetric hysteresis so AI CLI thinking/tool pauses never flap between running and idle.
struct TerminalActivityStateMachine: Equatable, Sendable {
    enum BackgroundNotificationTrigger: Equatable, Sendable {
        case none
        case enteredWaitingApproval
        case completedBackgroundTurn
    }

    // MARK: - Asymmetric Hysteresis & Echo Tuning

    static let postExplicitIdleGraceDuration: Duration = .milliseconds(650)
    static let postExplicitIdleScreenBusyGraceDuration: Duration = .milliseconds(300)
    static let trailingProbeSettleDuration: Duration = TerminalActivityHysteresis.trailingProbeSettleDuration
    static let interactiveIdleConfirmDwell: Duration = TerminalActivityHysteresis.defaultIdleConfirmDwell
    static let interactiveQuietSettleDwell: Duration = TerminalActivityHysteresis.defaultQuietSettleDwell
    static let shellQuietSettleDwell: Duration = TerminalActivityHysteresis.defaultShellQuietSettleDwell
    static let standardTypingEchoWindow: Duration = .milliseconds(420)
    static let interactiveTypingEchoWindow: Duration = .milliseconds(750)
    static let interactiveIdleComposerEchoWindow: Duration = .milliseconds(1_200)
    static let unreadCompletionMinimumRunDuration: Duration = .milliseconds(800)

    // MARK: - Signal State

    var foregroundMode: SSHTerminalSession.ForegroundContextMode = .shellPrompt
    var oscTitleHint: SSHTerminalSession.OSCTitleActivityHint = .none
    var oscProgressBusy = false
    var screenSignal: TerminalScreenActivitySignal = .none
    var isStreamingOutput = false
    var hasPendingInteractiveSubmit = false
    var inAlternateScreen = false
    var altScreenAllowsAICLI = false
    var altScreenAICLIActive = false
    var hasExplicitConversationTitle = false
    var enteredInteractiveCLISession = false

    // MARK: - Timing & Transition State

    var lastOutputActivityAt: ContinuousClock.Instant = .now
    var burstWindowStartAt: ContinuousClock.Instant = .now
    var burstAccumulatedBytes: Int = 0
    var lastCommandSubmittedAt: ContinuousClock.Instant?
    var lastInteractiveSubmitAt: ContinuousClock.Instant?
    var lastExplicitIdleTitleAt: ContinuousClock.Instant?
    var lastAlternateScreenExitAt: ContinuousClock.Instant?
    var lastObservedActivityState: SSHTerminalSession.TabActivityState = .unstarted
    var runningCommandStartedAt: ContinuousClock.Instant?
    var sawExplicitBusySignalDuringRun = false
    var lastNotificationTrigger: BackgroundNotificationTrigger = .none

    // MARK: - Single-Source-of-Truth State Resolution

    func resolveActivityState(
        status: SSHTerminalSession.Status,
        hasStarted: Bool
    ) -> SSHTerminalSession.TabActivityState {
        switch status {
        case .idle:
            return .unstarted
        case .connecting, .daemonRestarting:
            return .connecting
        case .failed:
            return .abnormal
        case .ended:
            return hasStarted ? .abnormal : .unstarted
        case .preview, .connected:
            if inAlternateScreen || foregroundMode == .alternateScreen {
                return altScreenAICLIActive ? resolveInteractiveActivityState() : .interactiveTUI
            }
            switch foregroundMode {
            case .alternateScreen:
                return altScreenAICLIActive ? resolveInteractiveActivityState() : .interactiveTUI
            case .interactiveCLI:
                return resolveInteractiveActivityState()
            case .batchCommand:
                return .runningCommand
            case .shellPrompt:
                return (oscProgressBusy || isStreamingOutput) ? .runningCommand : .idlePrompt
            }
        }
    }

    private func resolveInteractiveActivityState() -> SSHTerminalSession.TabActivityState {
        if screenSignal == .aiWaitingApproval {
            return .waitingApproval
        }
        if oscProgressBusy
            || screenSignal == .aiBusy
            || oscTitleHint == .busy
            || hasPendingInteractiveSubmit
            || isStreamingOutput {
            return .runningCommand
        }
        return .interactiveIdle
    }

    var isInteractiveSessionContext: Bool {
        foregroundMode == .interactiveCLI
            || altScreenAICLIActive
            || enteredInteractiveCLISession
            || oscTitleHint != .none
    }

    var needsQuietMonitoring: Bool {
        isStreamingOutput
            || hasPendingInteractiveSubmit
            || screenSignal == .aiBusy
            || foregroundMode == .batchCommand
            || foregroundMode == .interactiveCLI
            || altScreenAICLIActive
    }

    var quietWindowDuration: Duration {
        switch foregroundMode {
        case .interactiveCLI:
            return (screenSignal == .aiIdlePrompt)
                ? Self.interactiveIdleConfirmDwell
                : Self.interactiveQuietSettleDwell
        case .alternateScreen:
            guard altScreenAICLIActive else { return Self.shellQuietSettleDwell }
            return (screenSignal == .aiIdlePrompt)
                ? Self.interactiveIdleConfirmDwell
                : Self.interactiveQuietSettleDwell
        case .batchCommand, .shellPrompt:
            return Self.shellQuietSettleDwell
        }
    }

    var quietMonitorDeadline: ContinuousClock.Instant {
        lastOutputActivityAt + quietWindowDuration
    }

    /// Reconciles transition between previous and current `TabActivityState`.
    /// Returns `true` when a background command/turn completed or entered `.waitingApproval`
    /// so `hasCompletedUnreadTask` should be flagged, and updates `lastNotificationTrigger`.
    mutating func reconcileTransition(
        status: SSHTerminalSession.Status,
        hasStarted: Bool,
        isPresented: Bool,
        isAppFocused: Bool = false,
        now: ContinuousClock.Instant = .now,
        explicitIdleAfterBusy: Bool = false
    ) -> Bool {
        let current = resolveActivityState(status: status, hasStarted: hasStarted)
        let previous = lastObservedActivityState
        var shouldMarkUnreadCompletion = false
        lastNotificationTrigger = .none

        if current == .runningCommand {
            if previous != .runningCommand {
                runningCommandStartedAt = now
            }
            if oscTitleHint == .busy || oscProgressBusy || screenSignal == .aiBusy {
                sawExplicitBusySignalDuringRun = true
            }
        } else if current == .waitingApproval {
            if previous != .waitingApproval {
                if !isPresented {
                    shouldMarkUnreadCompletion = true
                }
                if !isPresented || !isAppFocused {
                    lastNotificationTrigger = .enteredWaitingApproval
                }
            }
            runningCommandStartedAt = nil
            sawExplicitBusySignalDuringRun = false
        } else {
            if previous == .runningCommand,
               (current == .interactiveIdle || current == .idlePrompt) {
                let ranLongEnough: Bool = {
                    guard let startedAt = runningCommandStartedAt else { return false }
                    return now - startedAt >= Self.unreadCompletionMinimumRunDuration
                }()
                let completedAfterExplicitBusy = explicitIdleAfterBusy
                    || (sawExplicitBusySignalDuringRun
                        && (oscTitleHint == .idle
                            || screenSignal == .aiWaitingApproval
                            || screenSignal == .aiIdlePrompt))
                if ranLongEnough || completedAfterExplicitBusy {
                    if !isPresented {
                        shouldMarkUnreadCompletion = true
                    }
                    if !isPresented || !isAppFocused {
                        lastNotificationTrigger = .completedBackgroundTurn
                    }
                }
            }
            runningCommandStartedAt = nil
            sawExplicitBusySignalDuringRun = false
        }
        lastObservedActivityState = current
        return shouldMarkUnreadCompletion
    }

    // MARK: - Lifecycle & Mode Transitions

    mutating func resetForLifecycle() {
        hasExplicitConversationTitle = false
        enteredInteractiveCLISession = false
        isStreamingOutput = false
        hasPendingInteractiveSubmit = false
        inAlternateScreen = false
        altScreenAllowsAICLI = false
        altScreenAICLIActive = false
        foregroundMode = .shellPrompt
        oscTitleHint = .none
        oscProgressBusy = false
        screenSignal = .none
        lastCommandSubmittedAt = nil
        lastInteractiveSubmitAt = nil
        lastExplicitIdleTitleAt = nil
        lastAlternateScreenExitAt = nil
        runningCommandStartedAt = nil
        sawExplicitBusySignalDuringRun = false
        lastNotificationTrigger = .none
    }

    mutating func resetToShellPrompt() {
        lastCommandSubmittedAt = nil
        lastInteractiveSubmitAt = nil
        lastExplicitIdleTitleAt = nil
        hasExplicitConversationTitle = false
        enteredInteractiveCLISession = false
        altScreenAllowsAICLI = false
        altScreenAICLIActive = false
        oscTitleHint = .none
        oscProgressBusy = false
        screenSignal = .none
        foregroundMode = .shellPrompt
        isStreamingOutput = false
        hasPendingInteractiveSubmit = false
        lastNotificationTrigger = .none
    }

    mutating func handleSynchronizedOutputChanged(active: Bool, isAlternateScreen: Bool) -> Bool {
        guard active, !isAlternateScreen else { return false }
        if foregroundMode == .batchCommand || foregroundMode == .shellPrompt {
            foregroundMode = .interactiveCLI
            return true
        }
        return false
    }

    mutating func handleAlternateScreenChanged(
        _ alternateScreen: Bool,
        hasKittyFlags: Bool,
        isMultiplexerCommand: Bool = false,
        now: ContinuousClock.Instant = .now
    ) -> Bool {
        guard inAlternateScreen != alternateScreen else { return false }
        inAlternateScreen = alternateScreen
        if alternateScreen {
            let allowAI = enteredInteractiveCLISession || isMultiplexerCommand
            foregroundMode = .alternateScreen
            altScreenAllowsAICLI = allowAI
            altScreenAICLIActive = false
            oscTitleHint = .none
            oscProgressBusy = false
            screenSignal = .none
            isStreamingOutput = false
            hasPendingInteractiveSubmit = false
        } else {
            lastAlternateScreenExitAt = now
            lastCommandSubmittedAt = nil
            lastInteractiveSubmitAt = nil
            lastExplicitIdleTitleAt = nil
            oscTitleHint = .none
            oscProgressBusy = false
            screenSignal = .none
            altScreenAllowsAICLI = false
            altScreenAICLIActive = false
            hasExplicitConversationTitle = false
            enteredInteractiveCLISession = hasKittyFlags
            isStreamingOutput = false
            hasPendingInteractiveSubmit = false
            foregroundMode = hasKittyFlags ? .interactiveCLI : .shellPrompt
        }
        return true
    }

    mutating func handleInterruptInInteractiveCLI(now: ContinuousClock.Instant = .now) {
        if oscTitleHint == .busy { oscTitleHint = .idle }
        oscProgressBusy = false
        isStreamingOutput = false
        hasPendingInteractiveSubmit = false
        lastExplicitIdleTitleAt = now
        if screenSignal == .aiBusy {
            screenSignal = .none
        }
    }
}
