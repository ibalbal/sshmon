import Foundation

/// Pure value-type state machine modeling foreground shell/CLI/TUI activity, output bursts, and background completion transitions.
struct TerminalActivityStateMachine: Equatable, Sendable {
    var foregroundMode: SSHTerminalSession.ForegroundContextMode = .shellPrompt
    var oscTitleHint: SSHTerminalSession.OSCTitleActivityHint = .none
    var oscProgressBusy = false
    var isStreamingOutput = false
    var inAlternateScreen = false
    var hasExplicitConversationTitle = false
    var enteredInteractiveCLISession = false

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

    func resolveActivityState(status: SSHTerminalSession.Status, hasStarted: Bool) -> SSHTerminalSession.TabActivityState {
        switch status {
        case .idle:
            return .unstarted
        case .connecting:
            return .connecting
        case .failed:
            return .abnormal
        case .ended:
            return hasStarted ? .abnormal : .unstarted
        case .preview, .connected:
            if inAlternateScreen || foregroundMode == .alternateScreen {
                return .interactiveTUI
            }
            switch foregroundMode {
            case .alternateScreen:
                return .interactiveTUI
            case .interactiveCLI:
                if oscTitleHint == .busy || oscProgressBusy || isStreamingOutput {
                    return .runningCommand
                }
                return .interactiveIdle
            case .batchCommand:
                return .runningCommand
            case .shellPrompt:
                if oscProgressBusy || isStreamingOutput {
                    return .runningCommand
                }
                return .idlePrompt
            }
        }
    }

    /// Reconciles transition between previous and current `TabActivityState`.
    /// Returns `true` when a background command/turn completed and `hasCompletedUnreadTask` should be flagged.
    mutating func reconcileTransition(
        status: SSHTerminalSession.Status,
        hasStarted: Bool,
        isPresented: Bool,
        now: ContinuousClock.Instant = .now,
        explicitIdleAfterBusy: Bool = false
    ) -> Bool {
        let current = resolveActivityState(status: status, hasStarted: hasStarted)
        var shouldMarkUnreadCompletion = false
        if current == .runningCommand {
            if lastObservedActivityState != .runningCommand {
                runningCommandStartedAt = now
            }
            if oscTitleHint == .busy || oscProgressBusy {
                sawExplicitBusySignalDuringRun = true
            }
        } else {
            if lastObservedActivityState == .runningCommand,
               (current == .interactiveIdle || current == .idlePrompt) {
                let ranLongEnough: Bool = {
                    guard let startedAt = runningCommandStartedAt else { return false }
                    return now - startedAt >= .milliseconds(800)
                }()
                let completedAfterExplicitBusy = explicitIdleAfterBusy || (sawExplicitBusySignalDuringRun && oscTitleHint == .idle)
                if !isPresented && (ranLongEnough || completedAfterExplicitBusy) {
                    shouldMarkUnreadCompletion = true
                }
            }
            runningCommandStartedAt = nil
            sawExplicitBusySignalDuringRun = false
        }
        lastObservedActivityState = current
        return shouldMarkUnreadCompletion
    }

    mutating func resetForLifecycle() {
        hasExplicitConversationTitle = false
        enteredInteractiveCLISession = false
        isStreamingOutput = false
        inAlternateScreen = false
        foregroundMode = .shellPrompt
        oscTitleHint = .none
        oscProgressBusy = false
        lastCommandSubmittedAt = nil
        lastInteractiveSubmitAt = nil
        lastExplicitIdleTitleAt = nil
        lastAlternateScreenExitAt = nil
        runningCommandStartedAt = nil
        sawExplicitBusySignalDuringRun = false
    }

    mutating func resetToShellPrompt() {
        lastCommandSubmittedAt = nil
        hasExplicitConversationTitle = false
        enteredInteractiveCLISession = false
        oscTitleHint = .none
        oscProgressBusy = false
        foregroundMode = .shellPrompt
        isStreamingOutput = false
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
        now: ContinuousClock.Instant = .now
    ) -> Bool {
        guard inAlternateScreen != alternateScreen else { return false }
        inAlternateScreen = alternateScreen
        if alternateScreen {
            foregroundMode = .alternateScreen
            isStreamingOutput = false
        } else {
            lastAlternateScreenExitAt = now
            lastCommandSubmittedAt = nil
            oscTitleHint = .none
            hasExplicitConversationTitle = false
            enteredInteractiveCLISession = hasKittyFlags
            isStreamingOutput = false
            foregroundMode = hasKittyFlags ? .interactiveCLI : .shellPrompt
        }
        return true
    }

    mutating func evaluateOutputBurst(
        byteCount: Int,
        alternateScreen: Bool,
        hasKittyFlags: Bool,
        lastUserTypingAt: ContinuousClock.Instant?,
        now: ContinuousClock.Instant = .now
    ) -> (ignoredKeystrokeEcho: Bool, modeChangedBeforeEchoCheck: Bool, streamingActivated: Bool, shouldMonitorQuiet: Bool) {
        var modeChangedBeforeEchoCheck = false
        if !alternateScreen && hasKittyFlags {
            enteredInteractiveCLISession = true
            if foregroundMode != .interactiveCLI {
                foregroundMode = .interactiveCLI
                modeChangedBeforeEchoCheck = true
            }
        }

        if let typedAt = lastUserTypingAt,
           now - typedAt <= .milliseconds(420) {
            let justSubmitted = lastInteractiveSubmitAt.map { now - $0 <= .milliseconds(600) } ?? false
            let echoByteCap = (foregroundMode == .interactiveCLI && !justSubmitted) ? 6_144 : 2_048
            if byteCount < echoByteCap {
                return (true, modeChangedBeforeEchoCheck, false, false)
            }
        }

        if now - burstWindowStartAt > .milliseconds(220) {
            burstWindowStartAt = now
            burstAccumulatedBytes = byteCount
        } else {
            burstAccumulatedBytes += byteCount
        }
        lastOutputActivityAt = now

        let shouldMarkStreaming: Bool
        if alternateScreen {
            shouldMarkStreaming = false
        } else {
            switch foregroundMode {
            case .alternateScreen:
                shouldMarkStreaming = false
            case .batchCommand:
                shouldMarkStreaming = true
            case .interactiveCLI:
                let justSetExplicitIdle = lastExplicitIdleTitleAt.map { now - $0 < .milliseconds(25) } ?? false
                if justSetExplicitIdle {
                    shouldMarkStreaming = false
                } else {
                    let submittedRecently = lastInteractiveSubmitAt.map { now - $0 <= .seconds(2) } ?? false
                    shouldMarkStreaming = burstAccumulatedBytes >= 512 || (submittedRecently && burstAccumulatedBytes >= 64)
                }
            case .shellPrompt:
                let justExitedAlt = lastAlternateScreenExitAt.map { now - $0 < .milliseconds(80) } ?? false
                shouldMarkStreaming = !justExitedAlt && burstAccumulatedBytes >= 512
            }
        }

        var streamingActivated = false
        if shouldMarkStreaming && !isStreamingOutput {
            isStreamingOutput = true
            streamingActivated = true
        }
        let shouldMonitorQuiet = isStreamingOutput || foregroundMode == .batchCommand || foregroundMode == .interactiveCLI
        return (false, modeChangedBeforeEchoCheck, streamingActivated, shouldMonitorQuiet)
    }

    var quietWindowDuration: Duration {
        (foregroundMode == .interactiveCLI) ? .milliseconds(450) : .milliseconds(1_200)
    }

    mutating func handleInterruptInInteractiveCLI() {
        if oscTitleHint == .busy { oscTitleHint = .idle }
        oscProgressBusy = false
        isStreamingOutput = false
    }
}
