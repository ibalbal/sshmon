import AppKit
import Foundation
import ObjectiveC
import SwiftTerm

private nonisolated(unsafe) var trailingScreenProbeControllerKey: UInt8 = 0

/// Single coalesced trailing-edge screen probe scheduled when `tuiModesOffInInteractiveCLI`
/// throttles a chunk inside the 100ms probe window, guaranteeing prompt-return detection
/// completes in <= 100-120ms even while `streamQuietTask` is mid-dwell (Phase 2 = 3.5s)
/// without bumping `lastOutputActivityAt` on ignored keystroke echoes.
@MainActor
private final class TrailingScreenProbeController {
    private weak var session: SSHTerminalSession?
    private nonisolated(unsafe) var pendingWorkItem: DispatchWorkItem?

    init(session: SSHTerminalSession) {
        self.session = session
    }

    deinit {
        pendingWorkItem?.cancel()
    }

    func cancel() {
        pendingWorkItem?.cancel()
        pendingWorkItem = nil
    }

    func scheduleIfNeeded(afterNs delayNs: UInt64) {
        guard pendingWorkItem == nil else { return }
        let deadline = DispatchTime(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds &+ max(1_000_000, delayNs))
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.handleTimerFired()
            }
        }
        pendingWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: deadline, execute: item)
    }

    private func handleTimerFired() {
        pendingWorkItem = nil
        guard let session,
              !session.terminal.isAlternateScreen,
              session.foregroundMode == .interactiveCLI else {
            return
        }
        let probe = session.refreshScreenActivitySignal(force: true)
        if probe.changed || probe.explicitIdleAfterBusy {
            session.reconcileActivityTransition(explicitIdleAfterBusy: probe.explicitIdleAfterBusy)
        }
        _ = session.resetToShellIfPromptReturnedOnScreen()
    }
}

extension SSHTerminalSession {
    private var trailingScreenProbeController: TrailingScreenProbeController {
        if let existing = objc_getAssociatedObject(terminal, &trailingScreenProbeControllerKey) as? TrailingScreenProbeController {
            return existing
        }
        let created = TrailingScreenProbeController(session: self)
        objc_setAssociatedObject(terminal, &trailingScreenProbeControllerKey, created, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return created
    }

    private func cancelTrailingScreenProbe() {
        (objc_getAssociatedObject(terminal, &trailingScreenProbeControllerKey) as? TrailingScreenProbeController)?.cancel()
    }

    // MARK: - Activity State Machine & Prompt Coordination

    func publishResolvedActivityState() {
        let resolved = activityMachine.resolveActivityState(status: status, hasStarted: hasStarted)
        if tabState.activityState != resolved {
            tabState.activityState = resolved
            TerminalApprovalRegistry.shared.sync(session: self)
            onActivityStateChanged?()
        } else if resolved == .waitingApproval {
            TerminalApprovalRegistry.shared.sync(session: self)
        }
    }

    func syncActivityMachineToTabState() {
        if tabState.foregroundMode != activityMachine.foregroundMode {
            tabState.foregroundMode = activityMachine.foregroundMode
        }
        if tabState.oscTitleHint != activityMachine.oscTitleHint {
            tabState.oscTitleHint = activityMachine.oscTitleHint
        }
        if tabState.oscProgressBusy != activityMachine.oscProgressBusy {
            tabState.oscProgressBusy = activityMachine.oscProgressBusy
        }
        if tabState.isStreamingOutput != activityMachine.isStreamingOutput {
            tabState.isStreamingOutput = activityMachine.isStreamingOutput
        }
        if tabState.inAlternateScreen != activityMachine.inAlternateScreen {
            tabState.inAlternateScreen = activityMachine.inAlternateScreen
        }
        if tabState.enteredInteractiveCLISession != activityMachine.enteredInteractiveCLISession {
            tabState.enteredInteractiveCLISession = activityMachine.enteredInteractiveCLISession
        }
        publishResolvedActivityState()
    }

    func cancelActivityTimers() {
        busyTitleLeaseToken = UUID(); busyTitleLeaseTask?.cancel(); busyTitleLeaseTask = nil
        progressTimeoutToken = UUID(); progressTimeoutTask?.cancel(); progressTimeoutTask = nil
        streamQuietToken = UUID(); streamQuietTask?.cancel(); streamQuietTask = nil
        cancelTrailingScreenProbe()
        lastScreenProbeAt = nil
    }

    func reconcileActivityTransition(explicitIdleAfterBusy: Bool = false) {
        syncActivityMachineToTabState()
        let completedUnread = activityMachine.reconcileTransition(
            status: status,
            hasStarted: hasStarted,
            isPresented: isPresented,
            isAppFocused: isCurrentlyFocusedByUser,
            explicitIdleAfterBusy: explicitIdleAfterBusy
        )
        if completedUnread && !hasCompletedUnreadTask {
            hasCompletedUnreadTask = true
        }
        switch activityMachine.lastNotificationTrigger {
        case .none:
            break
        case .enteredWaitingApproval:
            requestUserAttentionIfUnfocused()
            let detail = activeCommand.isEmpty
                ? "AI 终端正在等待执行授权确认，点击前往处理。"
                : "「\(activeCommand)」正在等待拍板确认，点击前往处理。"
            emitTerminalNotification(kind: .waitingApproval, title: "AI 待拍板确认", body: detail)
        case .completedBackgroundTurn:
            let detail = activeCommand.isEmpty
                ? "后台命令已执行完成。"
                : "「\(activeCommand)」已执行完毕。"
            emitTerminalNotification(kind: .taskCompleted, title: "后台任务已完成", body: detail)
        }
    }

    func resetToShellPrompt() {
        cancelActivityTimers()
        activityMachine.resetToShellPrompt()
        syncActivityMachineToTabState()
        if !activeCommand.isEmpty { activeCommand = "" }
        reconcileActivityTransition()
    }

    func handleSynchronizedOutputChanged(active: Bool) {
        var changed = activityMachine.handleSynchronizedOutputChanged(
            active: active,
            isAlternateScreen: terminal.isAlternateScreen
        )
        var explicitIdleAfterBusy = false
        if !active {
            let probe = refreshScreenActivitySignal(force: false, minInterval: .milliseconds(100))
            if probe.changed { changed = true }
            if probe.explicitIdleAfterBusy { explicitIdleAfterBusy = true }
            if activityMachine.needsQuietMonitoring {
                ensureStreamQuietMonitorRunning()
            }
        }
        if changed || explicitIdleAfterBusy {
            reconcileActivityTransition(explicitIdleAfterBusy: explicitIdleAfterBusy)
        }
    }

    func handleProgressReport(_ report: Terminal.ProgressReport) {
        progressTimeoutToken = UUID()
        progressTimeoutTask?.cancel()
        progressTimeoutTask = nil
        switch report.state {
        case .set, .indeterminate:
            activityMachine.applyProgressReport(busy: true, isExplicitRemove: false)
            let token = UUID()
            progressTimeoutToken = token
            progressTimeoutTask = Task { @MainActor [weak self] in
                defer {
                    if let self, self.progressTimeoutToken == token { self.progressTimeoutTask = nil }
                }
                while let self, !Task.isCancelled, self.progressTimeoutToken == token {
                    do { try await Task.sleep(for: .seconds(15)) } catch { return }
                    guard !Task.isCancelled, self.progressTimeoutToken == token else { return }
                    guard self.oscProgressBusy else { return }
                    let probe = self.refreshScreenActivitySignal(force: true)
                    if probe.explicitIdleAfterBusy || self.activityMachine.screenSignal == .aiWaitingApproval {
                        self.reconcileActivityTransition(explicitIdleAfterBusy: probe.explicitIdleAfterBusy)
                        return
                    }
                    if self.activityMachine.shouldKeepBusyLeaseAlive(leaseDuration: .seconds(15)) {
                        continue
                    }
                    self.oscProgressBusy = false
                    self.reconcileActivityTransition()
                    return
                }
            }
            reconcileActivityTransition()
        case .remove, .pause, .error:
            let explicitIdle = activityMachine.applyProgressReport(
                busy: false,
                isExplicitRemove: report.state == .remove
            )
            reconcileActivityTransition(explicitIdleAfterBusy: explicitIdle)
        }
    }

    func handleAlternateScreenChanged(_ alternateScreen: Bool) {
        let hasKittyFlags = !terminal.getTerminal().keyboardEnhancementFlags.isEmpty
        let isMultiplexer = TerminalTitleResolver.isMultiplexerCommand(activeCommand)
        guard activityMachine.handleAlternateScreenChanged(
            alternateScreen,
            hasKittyFlags: hasKittyFlags,
            isMultiplexerCommand: isMultiplexer
        ) else { return }
        cancelTrailingScreenProbe()
        lastScreenProbeAt = nil
        refreshStickyCommandBanner()
        if !alternateScreen {
            busyTitleLeaseToken = UUID(); busyTitleLeaseTask?.cancel(); busyTitleLeaseTask = nil
            progressTimeoutToken = UUID(); progressTimeoutTask?.cancel(); progressTimeoutTask = nil
            if !activeCommand.isEmpty { activeCommand = "" }
            schedulePostCommandDirectorySync(cdTarget: nil, delayMilliseconds: 180)
        }
        reconcileActivityTransition()
    }

    func handleSemanticPromptOSC133(_ payload: String) {
        hasReceivedNativeOSC133 = true
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let kind = trimmed.first else { return }
        if kind == "A" || kind == "B" { shellPromptObservedInOutput?() }
        let nowAlt = terminal.isAlternateScreen
        if inAlternateScreen != nowAlt { inAlternateScreen = nowAlt }
        refreshStickyCommandBanner()
        guard !nowAlt else { return }
        switch kind {
        case "A", "a", "B", "b", "D", "d":
            resetToShellPrompt()
            if (kind == "A" || kind == "a" || kind == "D" || kind == "d"),
               shouldLiveSyncDirectory?() == true {
                schedulePostCommandDirectorySync(cdTarget: nil, delayMilliseconds: 60)
            }
        case "C", "c":
            if foregroundMode == .shellPrompt {
                foregroundMode = .batchCommand
                reconcileActivityTransition()
            }
        default:
            break
        }
    }

    func receiveAttachedOutput(_ bytes: Data, generation: UUID) {
        guard generation == connectionDriver.generation, !bytes.isEmpty else { return }
        var readiness: ShellReadiness?
        if let startup = pendingShellStartup, startup.generation == generation, startup.readiness == nil {
            readiness = .firstOutput
            shellPromptObservedInOutput = { readiness = .nativePrompt }
        }

        // OSC 133 arrives from the parser synchronously. Complete startup after the
        // chunk, since an A marker can precede the visible prompt in that chunk.
        terminal.receiveInProcessOutput(Array(bytes))
        shellPromptObservedInOutput = nil
        guard let readiness, pendingShellStartup?.generation == generation else { return }
        pendingShellStartup?.readiness = readiness
        completeShellStartupIfReady()
    }

    func handleOutputActivity(byteCount: Int, alternateScreen: Bool) {
        if inAlternateScreen != alternateScreen {
            handleAlternateScreenChanged(alternateScreen)
        }
        if !isPresented && hasStarted && !hasUnreadOutput {
            hasUnreadOutput = true
        }
        let now = ContinuousClock.now
        let term = terminal.getTerminal()
        let tuiModesOffInInteractiveCLI = !alternateScreen
            && foregroundMode == .interactiveCLI
            && term.keyboardEnhancementFlags.isEmpty
            && !terminal.isCursorHidden
            && term.mouseMode == .off
            && activityMachine.screenSignal != .shellPromptReturn
        let probeInterval: Duration = tuiModesOffInInteractiveCLI ? .milliseconds(100) : .milliseconds(150)
        let remainingThrottleNs: UInt64?
        if tuiModesOffInInteractiveCLI, let last = lastScreenProbeAt, now - last < probeInterval {
            let remaining = probeInterval - (now - last)
            let comps = remaining.components
            remainingThrottleNs = max(
                UInt64(1_000_000),
                UInt64(max(0, comps.seconds)) * 1_000_000_000
                    + UInt64(max(0, comps.attoseconds) / 1_000_000_000)
            )
        } else {
            remainingThrottleNs = nil
        }
        let screenUpdate = refreshScreenActivitySignal(
            force: false,
            minInterval: probeInterval,
            now: now
        )
        if let delayNs = remainingThrottleNs {
            trailingScreenProbeController.scheduleIfNeeded(afterNs: delayNs)
        } else {
            cancelTrailingScreenProbe()
        }
        let burst = activityMachine.evaluateOutputBurst(
            byteCount: byteCount,
            alternateScreen: alternateScreen,
            hasKittyFlags: !term.keyboardEnhancementFlags.isEmpty,
            lastUserTypingAt: terminal.lastUserTypingAt,
            now: now
        )
        if screenUpdate.changed || screenUpdate.explicitIdleAfterBusy
            || burst.modeChangedBeforeEchoCheck || burst.streamingActivated {
            reconcileActivityTransition(explicitIdleAfterBusy: screenUpdate.explicitIdleAfterBusy)
        } else {
            syncActivityMachineToTabState()
        }
        let recentlySubmittedCommand = activityMachine.lastCommandSubmittedAt.map {
            now - $0 <= .seconds(2)
        } ?? false
        let mustMonitorEvenIfEcho = activityMachine.isStreamingOutput
            || activityMachine.hasPendingInteractiveSubmit
            || activityMachine.screenSignal == .shellPromptReturn
            || screenUpdate.changed
            || recentlySubmittedCommand
        if burst.ignoredKeystrokeEcho {
            guard mustMonitorEvenIfEcho else { return }
            if screenUpdate.changed || activityMachine.screenSignal == .shellPromptReturn {
                activityMachine.lastOutputActivityAt = now
            }
            ensureStreamQuietMonitorRunning()
            return
        }
        guard burst.shouldMonitorQuiet || activityMachine.needsQuietMonitoring else {
            return
        }
        ensureStreamQuietMonitorRunning()
    }

    func handleInterruptSent() {
        let isAlt = terminal.isAlternateScreen
        let isInteractiveAI = (foregroundMode == .interactiveCLI && !isAlt)
            || (isAlt && activityMachine.altScreenAICLIActive)
        if isInteractiveAI {
            busyTitleLeaseToken = UUID(); busyTitleLeaseTask?.cancel(); busyTitleLeaseTask = nil
            progressTimeoutToken = UUID(); progressTimeoutTask?.cancel(); progressTimeoutTask = nil
            activityMachine.handleInterruptInInteractiveCLI()
            reconcileActivityTransition()
            return
        }
        guard !isAlt else { return }
        resetToShellPrompt()
    }

    func looksLikeIdlePromptBeforeCursor() -> Bool {
        TerminalDirectoryTracker.looksLikeIdlePromptBeforeCursor(in: terminal)
    }

    func recordSubmittedCommandLine(_ echoedRow: String) {
        let isInteractiveSession = (foregroundMode == .interactiveCLI && !terminal.isAlternateScreen)
            || (terminal.isAlternateScreen && (activityMachine.enteredInteractiveCLISession || activityMachine.altScreenAICLIActive || oscTitleHint != .none))
        if isInteractiveSession {
            let parsed = Self.extractInteractiveCLIPromptTopic(fromEchoedRow: echoedRow)
            let startsTurn = !parsed.isSessionReset && TerminalTitleResolver.interactivePromptStartsTurn(
                fromEchoedRow: echoedRow,
                isWaitingApproval: activityMachine.screenSignal == .aiWaitingApproval
            )
            activityMachine.recordInteractivePromptSubmitted(startsTurn: startsTurn)
            if parsed.isSessionReset {
                activityMachine.enteredInteractiveCLISession = true
                activityMachine.hasExplicitConversationTitle = false
                if !activeCommand.isEmpty { activeCommand = "" }
            } else if !activityMachine.hasExplicitConversationTitle, let topic = parsed.topic {
                let shouldAdoptTopic = activeCommand.isEmpty
                    || Self.isGenericInteractiveCLITitle(activeCommand)
                    || (activeCommand.count <= 4 && topic.count > activeCommand.count)
                if shouldAdoptTopic && activeCommand != topic {
                    activeCommand = topic
                }
            }
            reconcileActivityTransition()
            if startsTurn { ensureStreamQuietMonitorRunning() }
            return
        }

        let cdTarget = Self.extractCDTarget(fromEchoedRow: echoedRow)
        if isDemo {
            if let cdTarget { onHeuristicDirectoryChanged?(cdTarget) }
        } else if status == .connected {
            schedulePostCommandDirectorySync(cdTarget: cdTarget, delayMilliseconds: 170)
        }

        guard let extracted = Self.extractCommandSummary(fromEchoedRow: echoedRow) else {
            if !terminal.isAlternateScreen {
                activityMachine.hasExplicitConversationTitle = false
                activityMachine.enteredInteractiveCLISession = false
                if !activeCommand.isEmpty { activeCommand = "" }
                if foregroundMode != .shellPrompt { foregroundMode = .shellPrompt }
                reconcileActivityTransition()
            }
            return
        }
        activityMachine.lastCommandSubmittedAt = .now
        activityMachine.hasExplicitConversationTitle = false
        if activeCommand != extracted { activeCommand = extracted }
        if !terminal.isAlternateScreen {
            let rawCmd = Self.extractCommandAfterPrompt(fromEchoedRow: echoedRow) ?? extracted
            if Self.isInteractiveCLICommand(rawCmd) {
                activityMachine.enteredInteractiveCLISession = true
                foregroundMode = .interactiveCLI
            } else {
                activityMachine.enteredInteractiveCLISession = false
                foregroundMode = .batchCommand
            }
            reconcileActivityTransition()
        }
    }
}
