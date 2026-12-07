import Foundation
import SSHMonCore
import SwiftTerm

extension SSHTerminalSession {
    // MARK: - Live Viewport Activity Probing & Asymmetric Quiet Monitor

    @discardableResult
    func refreshScreenActivitySignal(
        force: Bool,
        minInterval: Duration = .milliseconds(150),
        now: ContinuousClock.Instant = .now
    ) -> (changed: Bool, explicitIdleAfterBusy: Bool) {
        if !force, let last = lastScreenProbeAt, now - last < minInterval {
            return (false, false)
        }
        guard let signal = TerminalScreenActivityProbe.probe(terminal: terminal) else {
            return (false, false)
        }
        lastScreenProbeAt = now
        return activityMachine.applyScreenSignal(signal, now: now)
    }

    func ensureStreamQuietMonitorRunning() {
        guard streamQuietTask == nil else { return }
        let token = UUID()
        streamQuietToken = token
        streamQuietTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.streamQuietToken == token {
                    self.streamQuietTask = nil
                }
            }
            while let self, !Task.isCancelled, self.streamQuietToken == token {
                // Phase 1: Trailing-edge settle probe so a final throttled packet
                // (e.g. approval dialog or idle composer) is classified promptly.
                let probeDeadline = self.activityMachine.lastOutputActivityAt
                    + TerminalActivityStateMachine.trailingProbeSettleDuration
                let nowBeforeProbe = ContinuousClock.now
                if nowBeforeProbe < probeDeadline {
                    do { try await Task.sleep(for: probeDeadline - nowBeforeProbe) } catch { return }
                    guard !Task.isCancelled, self.streamQuietToken == token else { return }
                    if ContinuousClock.now < self.activityMachine.lastOutputActivityAt
                        + TerminalActivityStateMachine.trailingProbeSettleDuration {
                        continue
                    }
                }

                let probeUpdate = self.refreshScreenActivitySignal(force: true)
                if probeUpdate.changed || probeUpdate.explicitIdleAfterBusy {
                    self.reconcileActivityTransition(explicitIdleAfterBusy: probeUpdate.explicitIdleAfterBusy)
                }
                if self.resetToShellIfPromptReturnedOnScreen() {
                    return
                }
                if self.activityMachine.screenSignal == .aiWaitingApproval {
                    return
                }
                // Live screen confirms active AI execution (`esc to interrupt` / spinner):
                // stay `.runningCommand` cleanly with zero idle polling until new output arrives.
                if self.activityMachine.screenSignal == .aiBusy {
                    return
                }
                guard self.activityMachine.isStreamingOutput || self.activityMachine.hasPendingInteractiveSubmit else {
                    return
                }

                // Phase 2: Asymmetric hysteresis dwell before leaving `.runningCommand`.
                let quietDeadline = self.activityMachine.quietMonitorDeadline
                let nowBeforeSettle = ContinuousClock.now
                if nowBeforeSettle < quietDeadline {
                    do { try await Task.sleep(for: quietDeadline - nowBeforeSettle) } catch { return }
                    guard !Task.isCancelled, self.streamQuietToken == token else { return }
                    if ContinuousClock.now < self.activityMachine.quietMonitorDeadline {
                        continue
                    }
                }

                let finalProbe = self.refreshScreenActivitySignal(force: true)
                if self.activityMachine.screenSignal == .aiBusy {
                    if finalProbe.changed { self.reconcileActivityTransition() }
                    return
                }
                self.activityMachine.settleAfterQuietWindow(now: ContinuousClock.now)
                if !self.resetToShellIfPromptReturnedOnScreen() {
                    self.reconcileActivityTransition(explicitIdleAfterBusy: finalProbe.explicitIdleAfterBusy)
                }
                return
            }
        }
    }

    @discardableResult
    func resetToShellIfPromptReturnedOnScreen() -> Bool {
        let nowAlt = terminal.isAlternateScreen
        if inAlternateScreen != nowAlt { inAlternateScreen = nowAlt }
        guard !nowAlt else { return false }
        let currentTerm = terminal.getTerminal()
        let tuiModesOff = currentTerm.keyboardEnhancementFlags.isEmpty
            && !terminal.isCursorHidden
            && currentTerm.mouseMode == .off
        guard tuiModesOff else { return false }
        let signal = activityMachine.screenSignal
        guard signal != .aiBusy && signal != .aiWaitingApproval && signal != .aiIdlePrompt else {
            return false
        }
        guard looksLikeIdlePromptBeforeCursor() else { return false }
        let shouldResetToShell = (foregroundMode != .interactiveCLI)
            || signal == .shellPromptReturn
            || TerminalDirectoryTracker.looksLikeShellPromptReturnBeforeCursor(in: terminal)
        guard shouldResetToShell else { return false }
        if foregroundMode == .shellPrompt
            && activeCommand.isEmpty
            && !isStreamingOutput
            && !activityMachine.hasPendingInteractiveSubmit {
            return false
        }
        activityMachine.resetToShellPrompt()
        if !activeCommand.isEmpty { activeCommand = "" }
        if shouldLiveSyncDirectory?() == true {
            schedulePostCommandDirectorySync(cdTarget: nil, delayMilliseconds: 40)
        }
        reconcileActivityTransition()
        return true
    }
}
