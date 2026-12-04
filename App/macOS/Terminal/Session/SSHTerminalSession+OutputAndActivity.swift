import AppKit
import Foundation
import SwiftTerm

extension SSHTerminalSession {
    // MARK: - Tab Activity Labels & Prompt Coordination

    var tabActivitySubtitle: String {
        TerminalTitleResolver.tabActivitySubtitle(
            status: tabState.status,
            hasStarted: canvasState.hasStarted,
            activityState: tabActivityState,
            activeCommand: tabState.activeCommand,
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
            status: tabState.status,
            hasStarted: canvasState.hasStarted,
            instanceNumber: instanceNumber,
            tabServerTitle: tabServerTitle,
            activeCommand: tabState.activeCommand,
            foregroundMode: tabState.foregroundMode,
            inAlternateScreen: tabState.inAlternateScreen,
            isConfirmedInteractiveCLI: isConfirmedInteractiveCLI,
            compactDirectoryLabel: compactDirectoryLabel,
            ordinal: ordinal,
            sameServerCount: sameServerCount,
            isWorkspaceServer: isWorkspaceServer,
            hasMultipleServersInBar: hasMultipleServersInBar
        )
    }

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
        lastScreenProbeAt = nil
    }

    var isCurrentlyFocusedByUser: Bool {
        let appActive = isAppActiveOverrideForTesting ?? NSApp.isActive
        let keyWin = terminal.window?.isKeyWindow ?? false
        return appActive && isPresented && keyWin
    }

    func requestUserAttentionIfUnfocused() {
        guard !isCurrentlyFocusedByUser else { return }
        if let onRequestUserAttentionForTesting {
            onRequestUserAttentionForTesting(.informationalRequest)
        } else {
            _ = NSApp.requestUserAttention(.informationalRequest)
        }
    }

    func emitTerminalNotification(kind: TerminalNotificationPayload.Kind, title: String, body: String) {
        let rootTabID = owningSplitContainer?.primarySessionID ?? id
        let payload = TerminalNotificationPayload(
            kind: kind,
            hostID: server.id,
            tabID: rootTabID,
            paneID: id,
            hostName: server.displayName,
            title: title,
            body: body
        )
        onTerminalNotification?(payload)
    }

    func handleOSC777Notification(title: String, body: String) {
        let cleanTitle = cleanLabel(title).trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanBody = cleanLabel(body).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty || !cleanBody.isEmpty else { return }
        if !isPresented && !hasUnreadOutput {
            hasUnreadOutput = true
        }
        requestUserAttentionIfUnfocused()
        emitTerminalNotification(
            kind: .osc777,
            title: cleanTitle.isEmpty ? "终端通知" : cleanTitle,
            body: cleanBody.isEmpty ? cleanLabel(server.displayName) : cleanBody
        )
    }

    func triggerBell() {
        if !isPresented && !hasUnreadOutput { hasUnreadOutput = true }
        if visualBellEnabled {
            terminal.triggerVisualBellFlash(duration: SSHShellView.visualBellDurationSeconds)
        }
        requestUserAttentionIfUnfocused()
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
        let screenUpdate = refreshScreenActivitySignal(
            force: tuiModesOffInInteractiveCLI,
            now: now
        )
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

    // MARK: - Viewport, Scrollback & Delegate Geometry

    func copyOutput() { terminal.copy(NSNull()) }
    func findInOutput() { terminal.findInOutput() }
    func returnToLatest() {
        terminal.returnToLatest()
        updateViewport(offset: 0, newOutput: false)
        terminal.requestFocusWhenAttached()
    }

    func updateViewport(offset: Int, newOutput: Bool) {
        if historyOffset != offset { historyOffset = offset }
        let pending = offset > 0 && (hasNewOutput || newOutput)
        if hasNewOutput != pending { hasNewOutput = pending }
        refreshStickyCommandBanner()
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
        refreshStickyCommandBanner()
    }

    func refreshDimensions() {
        columns = terminal.getTerminal().cols
        rows = terminal.getTerminal().rows
        if !terminal.geometrySuspended {
            terminal.syncPtyWindowSizeIfNeeded()
        }
        if let companions = _splitContainer?.companions {
            for companion in companions {
                companion.columns = companion.terminal.getTerminal().cols
                companion.rows = companion.terminal.getTerminal().rows
                if !companion.terminal.geometrySuspended {
                    companion.terminal.syncPtyWindowSizeIfNeeded()
                }
            }
        }
    }

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {
        columns = newCols
        rows = newRows
    }
}
