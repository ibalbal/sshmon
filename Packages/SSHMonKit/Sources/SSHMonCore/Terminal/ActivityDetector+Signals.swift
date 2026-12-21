// Source: macOS TerminalActivityStateMachine+Signals.swift.
import Foundation

extension ActivityDetector {
    // MARK: - Protocol, Screen Probe & Output Burst Signal Fusion

    @discardableResult
    mutating func applyOSCTitleHint(
        _ hint: OSCTitleActivityHint,
        inAlternateScreen nowAlt: Bool,
        now: ContinuousClock.Instant = .now
    ) -> Bool {
        switch hint {
        case .idle:
            viewport.reset()
            titleLeaseDeadline = nil
            let hadBusySignal = (oscTitleHint == .busy)
                || oscProgressBusy
                || screenSignal == .aiBusy
                || sawExplicitBusySignalDuringRun
            isStreamingOutput = false
            hasPendingInteractiveSubmit = false
            if screenSignal == .aiBusy { screenSignal = .none }
            enteredInteractiveCLISession = true
            if nowAlt {
                inAlternateScreen = true
                foregroundMode = .alternateScreen
                altScreenAllowsAICLI = true
                altScreenAICLIActive = true
            } else {
                foregroundMode = .interactiveCLI
            }
            oscTitleHint = .idle
            lastExplicitIdleTitleAt = now
            return hadBusySignal

        case .busy:
            titleLeaseDeadline = now + .seconds(15)
            enteredInteractiveCLISession = true
            lastExplicitIdleTitleAt = nil
            if screenSignal == .aiWaitingApproval {
                screenSignal = .none
                viewport.reset()
            }
            if nowAlt {
                inAlternateScreen = true
                foregroundMode = .alternateScreen
                altScreenAllowsAICLI = true
                altScreenAICLIActive = true
            } else {
                foregroundMode = .interactiveCLI
            }
            oscTitleHint = .busy
            sawExplicitBusySignalDuringRun = true
            return false

        case .none:
            return false
        }
    }

    @discardableResult
    mutating func applyProgressReport(
        busy: Bool,
        isExplicitRemove: Bool,
        now: ContinuousClock.Instant = .now
    ) -> Bool {
        if busy {
            oscProgressBusy = true
            lastExplicitIdleTitleAt = nil
            sawExplicitBusySignalDuringRun = true
            if oscTitleHint == .idle { oscTitleHint = .none }
            if inAlternateScreen {
                altScreenAllowsAICLI = true
                altScreenAICLIActive = true
            }
            return false
        }
        let wasBusy = oscProgressBusy
        oscProgressBusy = false
        if isExplicitRemove && screenSignal != .aiBusy && oscTitleHint != .busy {
            isStreamingOutput = false
            hasPendingInteractiveSubmit = false
            burstAccumulatedBytes = 0
            burstWindowStartAt = now
        }
        return wasBusy && isExplicitRemove
    }

    mutating func applyScreenSignal(
        _ signal: TerminalScreenActivitySignal,
        now: ContinuousClock.Instant = .now
    ) -> (changed: Bool, explicitIdleAfterBusy: Bool) {
        if inAlternateScreen || foregroundMode == .alternateScreen {
            let canTrackAltAI = altScreenAllowsAICLI || altScreenAICLIActive || enteredInteractiveCLISession
            if !canTrackAltAI {
                let changed = (screenSignal != .none)
                screenSignal = .none
                return (changed, false)
            }
        }

        let previousSignal = screenSignal
        let previousMode = foregroundMode
        let previousAltActive = altScreenAICLIActive
        let previousHint = oscTitleHint
        let previousStreaming = isStreamingOutput
        let previousPending = hasPendingInteractiveSubmit

        switch signal {
        case .aiBusy:
            if let idleAt = lastExplicitIdleTitleAt,
               now - idleAt < Self.postExplicitIdleScreenBusyGraceDuration {
                return (false, false)
            }
            screenSignal = .aiBusy
            enteredInteractiveCLISession = true
            sawExplicitBusySignalDuringRun = true
            if inAlternateScreen || foregroundMode == .alternateScreen {
                altScreenAllowsAICLI = true
                altScreenAICLIActive = true
            } else if foregroundMode != .interactiveCLI {
                foregroundMode = .interactiveCLI
            }
            if oscTitleHint == .idle { oscTitleHint = .none }
            let changed = (screenSignal != previousSignal)
                || (foregroundMode != previousMode)
                || (altScreenAICLIActive != previousAltActive)
                || (oscTitleHint != previousHint)
            return (changed, false)

        case .aiWaitingApproval:
            let wasBusy = (oscTitleHint == .busy)
                || oscProgressBusy
                || (previousSignal == .aiBusy)
                || hasPendingInteractiveSubmit
                || isStreamingOutput
                || sawExplicitBusySignalDuringRun
            titleLeaseDeadline = nil
            screenSignal = .aiWaitingApproval
            enteredInteractiveCLISession = true
            if inAlternateScreen || foregroundMode == .alternateScreen {
                altScreenAllowsAICLI = true
                altScreenAICLIActive = true
            } else if foregroundMode != .interactiveCLI {
                foregroundMode = .interactiveCLI
            }
            isStreamingOutput = false
            hasPendingInteractiveSubmit = false
            if oscTitleHint == .busy { oscTitleHint = .idle }
            oscProgressBusy = false
            let changed = (screenSignal != previousSignal)
                || (foregroundMode != previousMode)
                || (altScreenAICLIActive != previousAltActive)
                || (oscTitleHint != previousHint)
                || (isStreamingOutput != previousStreaming)
                || (hasPendingInteractiveSubmit != previousPending)
            return (changed, wasBusy)

        case .aiIdlePrompt:
            screenSignal = .aiIdlePrompt
            enteredInteractiveCLISession = true
            if inAlternateScreen || foregroundMode == .alternateScreen {
                altScreenAICLIActive = true
            } else if foregroundMode == .shellPrompt {
                foregroundMode = .interactiveCLI
            } else if foregroundMode == .batchCommand {
                let justSubmitted = lastCommandSubmittedAt.map { now - $0 < .milliseconds(250) } ?? false
                if !justSubmitted { foregroundMode = .interactiveCLI }
            }
            let changed = (screenSignal != previousSignal)
                || (foregroundMode != previousMode)
                || (altScreenAICLIActive != previousAltActive)
            return (changed, false)

        case .shellPromptReturn:
            screenSignal = .shellPromptReturn
            return (screenSignal != previousSignal, false)

        case .none:
            screenSignal = .none
            return (screenSignal != previousSignal, false)
        }
    }

    mutating func recordInteractivePromptSubmitted(
        startsTurn: Bool,
        now: ContinuousClock.Instant = .now
    ) {
        lastInteractiveSubmitAt = now
        lastCommandSubmittedAt = now
        lastExplicitIdleTitleAt = nil
        guard startsTurn else { return }
        viewport.reset()
        hasPendingInteractiveSubmit = true
        lastOutputActivityAt = now
        if oscTitleHint == .idle { oscTitleHint = .none }
        if screenSignal == .aiWaitingApproval || screenSignal == .aiIdlePrompt {
            screenSignal = .none
        }
        if inAlternateScreen && (altScreenAllowsAICLI || enteredInteractiveCLISession) {
            altScreenAICLIActive = true
        }
    }

    func shouldKeepBusyLeaseAlive(
        now: ContinuousClock.Instant = .now,
        leaseDuration: Duration
    ) -> Bool {
        if screenSignal == .aiBusy { return true }
        if screenSignal == .aiWaitingApproval
            || screenSignal == .aiIdlePrompt
            || screenSignal == .shellPromptReturn {
            return false
        }
        return now - lastOutputActivityAt < leaseDuration
    }

    /// Settles transient streaming/submit flags after the asymmetric quiet window has elapsed.
    /// Never settles while explicit live-screen busy cues remain visible.
    @discardableResult
    mutating func settleAfterQuietWindow(now: ContinuousClock.Instant = .now) -> Bool {
        guard now >= quietMonitorDeadline, screenSignal != .aiBusy else { return false }
        var changed = false
        if isStreamingOutput {
            isStreamingOutput = false
            changed = true
        }
        if hasPendingInteractiveSubmit {
            hasPendingInteractiveSubmit = false
            changed = true
        }
        return changed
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

        let isInteractiveContext = (foregroundMode == .interactiveCLI && !alternateScreen)
            || (alternateScreen && altScreenAICLIActive)
        let justSubmitted = lastInteractiveSubmitAt.map { now - $0 <= .milliseconds(600) } ?? false
        let isExplicitlyBusy = (oscTitleHint == .busy || oscProgressBusy || screenSignal == .aiBusy)

        if let typedAt = lastUserTypingAt, !isExplicitlyBusy {
            let echoWindow: Duration
            let echoByteCap: Int
            if isInteractiveContext && !justSubmitted {
                if screenSignal == .aiIdlePrompt {
                    echoWindow = Self.interactiveIdleComposerEchoWindow
                    echoByteCap = 16_384
                } else {
                    echoWindow = Self.interactiveTypingEchoWindow
                    echoByteCap = 6_144
                }
            } else {
                echoWindow = Self.standardTypingEchoWindow
                echoByteCap = 2_048
            }
            if now - typedAt <= echoWindow && byteCount < echoByteCap {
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
        if alternateScreen && !altScreenAICLIActive {
            shouldMarkStreaming = false
        } else if isInteractiveContext {
            let withinExplicitIdleGrace = lastExplicitIdleTitleAt.map {
                now - $0 < Self.postExplicitIdleGraceDuration
            } ?? false
            if withinExplicitIdleGrace || screenSignal == .aiWaitingApproval {
                shouldMarkStreaming = false
            } else if screenSignal == .aiBusy {
                shouldMarkStreaming = true
            } else if screenSignal == .aiIdlePrompt && !hasPendingInteractiveSubmit {
                shouldMarkStreaming = burstAccumulatedBytes >= 2_048
            } else {
                let submittedRecently = lastInteractiveSubmitAt.map { now - $0 <= .seconds(2) } ?? false
                shouldMarkStreaming = burstAccumulatedBytes >= 512 || (submittedRecently && burstAccumulatedBytes >= 64)
            }
        } else {
            switch foregroundMode {
            case .alternateScreen:
                shouldMarkStreaming = false
            case .batchCommand:
                shouldMarkStreaming = true
            case .interactiveCLI:
                shouldMarkStreaming = burstAccumulatedBytes >= 512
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
        return (false, modeChangedBeforeEchoCheck, streamingActivated, needsQuietMonitoring)
    }
}
