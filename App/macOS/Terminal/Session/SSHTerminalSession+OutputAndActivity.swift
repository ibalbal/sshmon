import AppKit
import Foundation
import SwiftTerm

extension SSHTerminalSession {
    // MARK: - Tab Activity Labels & Prompt Coordination

    var tabActivitySubtitle: String {
        TerminalTitleResolver.tabActivitySubtitle(
            status: status,
            hasStarted: hasStarted,
            activityState: tabActivityState,
            activeCommand: activeCommand,
            compactDirectoryLabel: compactDirectoryLabel
        )
    }

    var tabInlineContext: String? {
        switch status {
        case .idle, .connecting, .failed, .ended:
            return nil
        case .preview, .connected:
            if !activeCommand.isEmpty { return activeCommand }
            let dir = compactDirectoryLabel
            return (!dir.isEmpty && dir != "~") ? dir : nil
        }
    }

    func tabDisplayLabel(
        ordinal: Int = 1,
        sameServerCount: Int = 1,
        isWorkspaceServer: Bool = true,
        hasMultipleServersInBar: Bool = false
    ) -> (badge: String?, primary: String, serverPrefix: String?, isMonospaced: Bool) {
        let isConfirmedInteractiveCLI = tabState.enteredInteractiveCLISession
            || activityMachine.enteredInteractiveCLISession
            || !terminal.getTerminal().keyboardEnhancementFlags.isEmpty
            || oscTitleHint != .none
        return TerminalTitleResolver.tabDisplayLabel(
            status: status,
            hasStarted: hasStarted,
            instanceNumber: instanceNumber,
            tabServerTitle: tabServerTitle,
            activeCommand: activeCommand,
            foregroundMode: foregroundMode,
            inAlternateScreen: inAlternateScreen,
            isConfirmedInteractiveCLI: isConfirmedInteractiveCLI,
            compactDirectoryLabel: compactDirectoryLabel,
            ordinal: ordinal,
            sameServerCount: sameServerCount,
            isWorkspaceServer: isWorkspaceServer,
            hasMultipleServersInBar: hasMultipleServersInBar
        )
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
    }

    func cancelActivityTimers() {
        busyTitleLeaseToken = UUID(); busyTitleLeaseTask?.cancel(); busyTitleLeaseTask = nil
        progressTimeoutToken = UUID(); progressTimeoutTask?.cancel(); progressTimeoutTask = nil
        streamQuietToken = UUID(); streamQuietTask?.cancel(); streamQuietTask = nil
    }

    func triggerBell() {
        if !isPresented && !hasUnreadOutput { hasUnreadOutput = true }
        bellTask?.cancel()
        if !bellActive { bellActive = true }
        let token = UUID()
        bellToken = token
        bellTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.bellToken == token { self.bellTask = nil }
            }
            do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
            guard let self, !Task.isCancelled, self.bellToken == token else { return }
            self.bellActive = false
        }
    }

    func markRead() {
        if hasUnreadOutput { hasUnreadOutput = false }
        if hasCompletedUnreadTask { hasCompletedUnreadTask = false }
    }

    func reconcileActivityTransition(explicitIdleAfterBusy: Bool = false) {
        syncActivityMachineToTabState()
        let completedUnread = activityMachine.reconcileTransition(
            status: status,
            hasStarted: hasStarted,
            isPresented: isPresented,
            explicitIdleAfterBusy: explicitIdleAfterBusy
        )
        if completedUnread && !hasCompletedUnreadTask {
            hasCompletedUnreadTask = true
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
        if activityMachine.handleSynchronizedOutputChanged(active: active, isAlternateScreen: terminal.isAlternateScreen) {
            reconcileActivityTransition()
        }
    }

    func handleProgressReport(_ report: Terminal.ProgressReport) {
        progressTimeoutToken = UUID()
        progressTimeoutTask?.cancel()
        progressTimeoutTask = nil
        switch report.state {
        case .set, .indeterminate:
            oscProgressBusy = true
            activityMachine.sawExplicitBusySignalDuringRun = true
            let token = UUID()
            progressTimeoutToken = token
            progressTimeoutTask = Task { @MainActor [weak self] in
                defer {
                    if let self, self.progressTimeoutToken == token { self.progressTimeoutTask = nil }
                }
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                guard let self, !Task.isCancelled, self.progressTimeoutToken == token else { return }
                if self.oscProgressBusy {
                    self.oscProgressBusy = false
                    self.reconcileActivityTransition()
                }
            }
            reconcileActivityTransition()
        case .remove, .pause, .error:
            let wasBusy = oscProgressBusy
            if oscProgressBusy { oscProgressBusy = false }
            reconcileActivityTransition(explicitIdleAfterBusy: wasBusy && report.state == .remove)
        }
    }

    func handleAlternateScreenChanged(_ alternateScreen: Bool) {
        let hasKittyFlags = !terminal.getTerminal().keyboardEnhancementFlags.isEmpty
        guard activityMachine.handleAlternateScreenChanged(alternateScreen, hasKittyFlags: hasKittyFlags) else { return }
        if !alternateScreen {
            busyTitleLeaseToken = UUID(); busyTitleLeaseTask?.cancel(); busyTitleLeaseTask = nil
            if !activeCommand.isEmpty { activeCommand = "" }
            schedulePostCommandDirectorySync(cdTarget: nil, delayMilliseconds: 180)
        }
        reconcileActivityTransition()
    }

    func handleSemanticPromptOSC133(_ payload: String) {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let kind = trimmed.first else { return }
        let nowAlt = terminal.isAlternateScreen
        if inAlternateScreen != nowAlt { inAlternateScreen = nowAlt }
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

    func handleOutputActivity(byteCount: Int, alternateScreen: Bool) {
        if inAlternateScreen != alternateScreen {
            handleAlternateScreenChanged(alternateScreen)
        }
        if !isPresented && hasStarted && !hasUnreadOutput {
            hasUnreadOutput = true
        }
        let term = terminal.getTerminal()
        let burst = activityMachine.evaluateOutputBurst(
            byteCount: byteCount,
            alternateScreen: alternateScreen,
            hasKittyFlags: !term.keyboardEnhancementFlags.isEmpty,
            lastUserTypingAt: terminal.lastUserTypingAt
        )
        if burst.modeChangedBeforeEchoCheck || burst.streamingActivated {
            reconcileActivityTransition()
        } else {
            syncActivityMachineToTabState()
        }
        guard !burst.ignoredKeystrokeEcho, burst.shouldMonitorQuiet, streamQuietTask == nil else { return }

        let token = UUID()
        streamQuietToken = token
        streamQuietTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.streamQuietToken == token {
                    self.streamQuietTask = nil
                }
            }
            while let self, !Task.isCancelled, self.streamQuietToken == token {
                let quietDeadline = self.activityMachine.lastOutputActivityAt + self.activityMachine.quietWindowDuration
                let now = ContinuousClock.now
                if now >= quietDeadline { break }
                do { try await Task.sleep(for: quietDeadline - now) } catch { return }
            }
            guard let self, !Task.isCancelled, self.streamQuietToken == token else { return }
            if self.isStreamingOutput { self.isStreamingOutput = false }
            let nowAlt = self.terminal.isAlternateScreen
            if self.inAlternateScreen != nowAlt { self.inAlternateScreen = nowAlt }
            let currentTerm = self.terminal.getTerminal()
            let tuiModesOff = currentTerm.keyboardEnhancementFlags.isEmpty
                && !self.terminal.isCursorHidden
                && currentTerm.mouseMode == .off
                && self.oscTitleHint == .none
            if !nowAlt, tuiModesOff, self.looksLikeIdlePromptBeforeCursor() {
                let shouldResetToShell = (self.foregroundMode != .interactiveCLI)
                    || TerminalDirectoryTracker.looksLikeShellPromptReturnBeforeCursor(in: self.terminal)
                if shouldResetToShell {
                    self.foregroundMode = .shellPrompt
                    if !self.activeCommand.isEmpty { self.activeCommand = "" }
                    self.activityMachine.hasExplicitConversationTitle = false
                    self.activityMachine.enteredInteractiveCLISession = false
                    if self.shouldLiveSyncDirectory?() == true {
                        self.schedulePostCommandDirectorySync(cdTarget: nil, delayMilliseconds: 40)
                    }
                }
            }
            self.reconcileActivityTransition()
        }
    }

    func handleInterruptSent() {
        guard !terminal.isAlternateScreen else { return }
        if foregroundMode == .interactiveCLI {
            busyTitleLeaseToken = UUID(); busyTitleLeaseTask?.cancel(); busyTitleLeaseTask = nil
            activityMachine.handleInterruptInInteractiveCLI()
            reconcileActivityTransition()
        } else {
            resetToShellPrompt()
        }
    }

    func looksLikeIdlePromptBeforeCursor() -> Bool {
        TerminalDirectoryTracker.looksLikeIdlePromptBeforeCursor(in: terminal)
    }

    func recordSubmittedCommandLine(_ echoedRow: String) {
        let isInteractiveSession = (foregroundMode == .interactiveCLI && !terminal.isAlternateScreen)
            || (terminal.isAlternateScreen && (activityMachine.enteredInteractiveCLISession || oscTitleHint != .none))
        if isInteractiveSession {
            activityMachine.lastInteractiveSubmitAt = .now
            activityMachine.lastCommandSubmittedAt = .now
            activityMachine.lastExplicitIdleTitleAt = nil
            let parsed = Self.extractInteractiveCLIPromptTopic(fromEchoedRow: echoedRow)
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
                activityMachine.lastInteractiveSubmitAt = .now
            } else {
                activityMachine.enteredInteractiveCLISession = false
                foregroundMode = .batchCommand
            }
            reconcileActivityTransition()
        }
    }

    // MARK: - Viewport, Scrollback & Delegate Geometry

    func copyOutput() { terminal.copy(NSNull()) }
    func findInOutput() { terminal.findInOutput() }
    func returnToLatest() {
        terminal.returnToLatest()
        updateViewport(offset: 0, newOutput: false)
        terminal.window?.makeFirstResponder(terminal)
    }

    func updateViewport(offset: Int, newOutput: Bool) {
        if historyOffset != offset { historyOffset = offset }
        let pending = offset > 0 && (hasNewOutput || newOutput)
        if hasNewOutput != pending { hasNewOutput = pending }
    }

    func clearScreen() {
        returnToLatest()
        if terminal.isAlternateScreen {
            if status == .connected && terminal.acceptsShellInput {
                terminal.send(source: terminal, data: [0x0C][...])
            }
            return
        }
        if status == .connected && terminal.acceptsShellInput {
            terminal.feed(text: "\u{1b}[3J")
            terminal.send(source: terminal, data: [0x0C][...])
        } else {
            terminal.feed(text: "\u{1b}[3J\u{1b}[2J\u{1b}[H")
        }
    }

    func refreshDimensions() {
        columns = terminal.getTerminal().cols
        rows = terminal.getTerminal().rows
        if let companions = _splitContainer?.companions {
            for companion in companions {
                companion.columns = companion.terminal.getTerminal().cols
                companion.rows = companion.terminal.getTerminal().rows
            }
        }
    }

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {
        columns = newCols
        rows = newRows
    }
}
