// Sources: macOS SSHTerminalSession+OutputAndActivity, +ActivityMonitor, +TitleAndDirectory,
// TerminalScreenActivityProbe and iOS MobileTerminalSessionController+BridgeAndPreview.
import Foundation

extension ActivityDetector {
    public mutating func handle(
        _ signal: TerminalSignal, screen: any TerminalScreenReader, now: ContinuousClock.Instant
    ) -> TerminalActivity? {
        gate.observe(signal)
        let previous = lastObservedActivityState
        var explicitIdleAfterBusy = false
        switch signal {
        case .link(let link):
            switch link {
            case .attached(resumed: false), .shellReplaced:
                let gate = self.gate
                self = Self()
                self.gate = gate
                lastOutputActivityAt = now
                burstWindowStartAt = now
                status = .connected
            case .attached(resumed: true), .reconnected:
                status = .connected
            case .reconnecting, .daemonRestarting:
                status = .connecting
            case .ended:
                status = .ended
            }
        case .alternateScreen(let active):
            changeScreen(active, screen: screen, now: now)
        case .synchronizedOutput(let active):
            _ = handleSynchronizedOutputChanged(active: active, isAlternateScreen: inAlternateScreen)
        case .semanticMark(let mark):
            guard !inAlternateScreen else { return nil }
            switch mark {
            case .commandExecuted:
                if foregroundMode == .shellPrompt { foregroundMode = .batchCommand }
            case .promptStart, .commandStart, .commandFinished:
                resetToShellPrompt()
            }
        case .title(let raw):
            receiveTitle(raw, screen: screen, now: now)
        case .workingDirectory:
            if foregroundMode == .interactiveCLI {
                checkShellNotification(screen, now: now)
            } else if !inAlternateScreen {
                resetToShellPrompt()
            }
        case .userInput(let input):
            switch input {
            case .typing, .eof:
                lastUserTypingAt = now
            case .enter:
                guard gate.canRead else { return nil }
                submit(screen, now: now)
            case .interrupt:
                if foregroundMode == .interactiveCLI || altScreenAICLIActive {
                    handleInterruptInInteractiveCLI(now: now)
                } else if !inAlternateScreen {
                    resetToShellPrompt()
                }
            }
        case .outputBatch(let count):
            guard count > 0 else { return nil }
            changeScreen(screen.isAlternateScreen, screen: screen, now: now)
            _ = evaluateOutputBurst(
                byteCount: count, alternateScreen: inAlternateScreen,
                hasKittyFlags: screen.hasKittyKeyboardFlags, lastUserTypingAt: lastUserTypingAt, now: now
            )
        case .probeTick:
            guard status == .connected, gate.canRead else { return nil }
            changeScreen(screen.isAlternateScreen, screen: screen, now: now)
            probe(screen, now: now)
        case .progress(let progressState, _):
            switch progressState {
            case .set, .indeterminate:
                _ = applyProgressReport(busy: true, isExplicitRemove: false, now: now)
            case .remove:
                explicitIdleAfterBusy = applyProgressReport(busy: false, isExplicitRemove: true, now: now)
            case .pause, .error:
                _ = applyProgressReport(busy: false, isExplicitRemove: false, now: now)
            }
        case .bell:
            return nil
        }
        // Only the activity field crosses the parser boundary. Presentation and
        // delivery of notifications stay in the platform layer.
        _ = reconcileTransition(
            status: status,
            hasStarted: status != .idle,
            now: now,
            explicitIdleAfterBusy: explicitIdleAfterBusy
        )
        return previous == lastObservedActivityState ? nil : lastObservedActivityState
    }

    private mutating func changeScreen(
        _ active: Bool, screen: any TerminalScreenReader, now: ContinuousClock.Instant
    ) {
        if handleAlternateScreenChanged(
            active, hasKittyFlags: screen.hasKittyKeyboardFlags, isMultiplexerCommand: isMultiplexer, now: now
        ), !active {
            isMultiplexer = false
        }
    }

    private mutating func submit(_ screen: any TerminalScreenReader, now: ContinuousClock.Instant) {
        let interactive = foregroundMode == .interactiveCLI
            || (inAlternateScreen && (enteredInteractiveCLISession || altScreenAICLIActive || oscTitleHint != .none))
        let row = TitleResolver.submittedRow(screen, interactive: interactive)
        if interactive {
            let reset = TitleResolver.extractInteractiveCLIPromptTopic(fromEchoedRow: row).isSessionReset
            let startsTurn = !reset && TitleResolver.interactivePromptStartsTurn(
                fromEchoedRow: row, isWaitingApproval: screenSignal == .aiWaitingApproval
            )
            recordInteractivePromptSubmitted(startsTurn: startsTurn, now: now)
        } else if !inAlternateScreen {
            guard let summary = TitleResolver.extractCommandSummary(fromEchoedRow: row) else {
                resetToShellPrompt()
                return
            }
            let command = TitleResolver.extractCommandAfterPrompt(fromEchoedRow: row) ?? summary
            isMultiplexer = TitleResolver.isMultiplexerCommand(command)
            lastCommandSubmittedAt = now
            enteredInteractiveCLISession = TitleResolver.isInteractiveCLICommand(command)
            foregroundMode = enteredInteractiveCLISession ? .interactiveCLI : .batchCommand
        }
    }

    private mutating func receiveTitle(
        _ raw: String, screen: any TerminalScreenReader, now: ContinuousClock.Instant
    ) {
        guard let parsed = TitleResolver.parseTitle(raw, screen: screen) else { return }
        guard let command = parsed.command else {
            guard !inAlternateScreen else { return }
            if parsed.directory != nil {
                checkShellNotification(screen, now: now)
            } else if !screen.hasKittyKeyboardFlags {
                resetToShellPrompt()
            }
            return
        }
        let hint = TitleResolver.classifyAIOSCTitle(command)
        if hint != .none {
            applyOSCTitleHint(hint, inAlternateScreen: inAlternateScreen, now: now)
        } else if enteredInteractiveCLISession || foregroundMode == .interactiveCLI
                    || TitleResolver.isKnownAICLITitle(command)
                    || TitleResolver.isInteractiveCLICommand(TitleResolver.stripLeadingCLISpinnerPrefix(command)) {
            enteredInteractiveCLISession = true
            if inAlternateScreen {
                altScreenAllowsAICLI = true
            } else {
                foregroundMode = .interactiveCLI
            }
        }
    }

    private mutating func checkShellNotification(
        _ screen: any TerminalScreenReader, now: ContinuousClock.Instant
    ) {
        guard !screen.hasKittyKeyboardFlags else { return }
        if let submitted = lastCommandSubmittedAt, now - submitted < .milliseconds(450) { return }
        if foregroundMode == .interactiveCLI {
            guard !screen.isCursorHidden, !screen.isMouseModeActive, gate.canRead else { return }
            let hasAIHint = oscTitleHint != .none || screenSignal == .aiBusy
                || screenSignal == .aiIdlePrompt || screenSignal == .aiWaitingApproval
            if hasAIHint && !(DirectoryTracker.looksLikeIdlePromptBeforeCursor(in: screen)
                && DirectoryTracker.looksLikeShellPromptReturnBeforeCursor(in: screen)) { return }
        }
        resetToShellPrompt()
    }

    private mutating func probe(_ screen: any TerminalScreenReader, now: ContinuousClock.Instant) {
        let frame = Self.snapshot(screen)
        guard let analysis = TerminalScreenActivityProbe.analyze(frame) else { return }
        // Do not latch a stale spinner in the viewport tracker while an explicit
        // idle title or Ctrl-C still suppresses the final paint.
        if analysis.signal == .aiBusy, let idleAt = lastExplicitIdleTitleAt,
           now - idleAt < Self.postExplicitIdleScreenBusyGraceDuration { return }

        let update = viewport.ingest(analysis, now: now)
        _ = applyScreenSignal(update.signal, now: now)
        if frame.looksLikeIdleShellPromptAtCursor,
           screenSignal == .shellPromptReturn || (screenSignal == .none && foregroundMode != .interactiveCLI) {
            resetToShellPrompt()
            return
        }
        if let deadline = titleLeaseDeadline, now >= deadline {
            if shouldKeepBusyLeaseAlive(now: now, leaseDuration: .seconds(15)) {
                titleLeaseDeadline = now + .seconds(15)
            } else {
                oscTitleHint = .none
                titleLeaseDeadline = nil
            }
        }
        settleAfterQuietWindow(now: now)
    }

    static func snapshot(_ screen: any TerminalScreenReader) -> TerminalScreenSnapshot {
        let lines = screen.visibleLines
        var collected: [(row: Int, text: String)] = []
        for row in lines.indices.reversed() {
            guard !lines[row].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            collected.append((row, lines[row]))
            if collected.count == TerminalScreenActivityProbe.maxInspectedNonEmptyRows { break }
        }
        collected.reverse()
        let looksIdle = !screen.isAlternateScreen && !screen.hasKittyKeyboardFlags
            && !screen.isCursorHidden && !screen.isMouseModeActive
            && DirectoryTracker.looksLikeIdlePromptBeforeCursor(in: screen)
        return TerminalScreenSnapshot(
            bottomLines: collected.map(\.text),
            cursorLineIndex: collected.firstIndex { $0.row == screen.cursorRow },
            cursorColumn: max(0, screen.cursorColumn),
            isCursorHidden: screen.isCursorHidden,
            isAlternateScreen: screen.isAlternateScreen,
            hasKittyKeyboardFlags: screen.hasKittyKeyboardFlags,
            isMouseModeActive: screen.isMouseModeActive,
            looksLikeIdleShellPromptAtCursor: looksIdle,
            looksLikeShellPromptReturnAtCursor: looksIdle
                && DirectoryTracker.looksLikeShellPromptReturnBeforeCursor(in: screen)
        )
    }
}
