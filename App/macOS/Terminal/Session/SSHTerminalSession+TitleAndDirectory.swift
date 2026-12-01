import AppKit
import Foundation
import SwiftTerm
import SSHMonCore
import SSHMonSSHMac

extension SSHTerminalSession {
    // MARK: - OSC Title Resolution

    var compactDirectoryLabel: String {
        let oscDir = tabState.oscPromptDirectory.isEmpty ? directoryTracker.oscPromptDirectory : tabState.oscPromptDirectory
        let raw = !remoteDirectory.isEmpty ? remoteDirectory : oscDir
        guard !raw.isEmpty else { return "" }
        let effectiveUser = (isDemo && server.username.isEmpty) ? "deploy" : server.username
        return Self.shortenDirectory(raw, username: effectiveUser)
    }

    func setOSCPromptDirectory(_ next: String) {
        if directoryTracker.oscPromptDirectory != next {
            directoryTracker.oscPromptDirectory = next
        }
        if tabState.oscPromptDirectory != next {
            tabState.oscPromptDirectory = next
        }
    }

    func isCurrentDirectoryBasename(_ candidate: String) -> Bool {
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("/") else { return false }
        let lower = trimmed.lowercased()
        let paths = [fullRemoteDirectory, remoteDirectory, directoryTracker.oscPromptDirectory]
        for path in paths where !path.isEmpty && path != "~" && path != "/" {
            let base = (path as NSString).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
            if !base.isEmpty && base.lowercased() == lower {
                return true
            }
        }
        return false
    }

    func handleIconTitleOSC1(_ rawTitle: String) {
        let nowAlt = terminal.isAlternateScreen
        if inAlternateScreen != nowAlt {
            handleAlternateScreenChanged(nowAlt)
        }
        let cleaned = cleanLabel(SSHOutputSanitizer.clean(rawTitle)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        let body = TerminalTitleResolver.stripUserAtHostPrefix(cleaned)
        guard !body.isEmpty else { return }
        if TerminalTitleResolver.idleShellNames.contains(body.lowercased()) { return }
        let isWindowsTitlePath = body.range(of: #"^[A-Za-z]:[\\/]"#, options: .regularExpression) != nil
        if body.hasPrefix("~") || body.hasPrefix("/") || body.hasPrefix("..") || body.hasPrefix("…") || isWindowsTitlePath {
            return
        }
        if isCurrentDirectoryBasename(body) || TerminalTitleResolver.isRuntimeOrVersionNoise(body) {
            return
        }
        let aiHint = Self.classifyAIOSCTitle(body)
        if aiHint != .none {
            setTerminalTitle(source: terminal, title: body)
            return
        }
        let stripped = Self.stripLeadingCLISpinnerPrefix(body)
        guard !stripped.isEmpty else { return }
        if isCurrentDirectoryBasename(stripped) || TerminalTitleResolver.isRuntimeOrVersionNoise(stripped) {
            return
        }
        activityMachine.lastCommandSubmittedAt = .now
        let isInteractiveCLIContext = foregroundMode == .interactiveCLI
            || activityMachine.enteredInteractiveCLISession
            || Self.isInteractiveCLICommand(stripped)
            || TerminalTitleResolver.isKnownAICLITitle(body)
        if isInteractiveCLIContext {
            if nowAlt {
                activityMachine.altScreenAllowsAICLI = true
            } else if foregroundMode != .interactiveCLI {
                foregroundMode = .interactiveCLI
            }
            applyInteractiveCLITitleCandidate(stripped)
        } else {
            let compact = String(stripped.prefix(Self.maxActiveCommandLength))
            if activeCommand != compact { activeCommand = compact }
        }
        reconcileActivityTransition()
    }

    func applyInteractiveCLITitleCandidate(_ stripped: String) {
        let trimmed = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        activityMachine.enteredInteractiveCLISession = true
        if isCurrentDirectoryBasename(trimmed) || TerminalTitleResolver.isRuntimeOrVersionNoise(trimmed) {
            return
        }
        let compact = String(trimmed.prefix(Self.maxActiveCommandLength))
        if !Self.isGenericInteractiveCLITitle(trimmed) {
            activityMachine.hasExplicitConversationTitle = true
            if activeCommand != compact { activeCommand = compact }
        } else if !activityMachine.hasExplicitConversationTitle && (activeCommand.isEmpty || Self.isGenericInteractiveCLITitle(activeCommand)) {
            if activeCommand != compact { activeCommand = compact }
        }
    }

    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {
        let nowAlt = terminal.isAlternateScreen
        if inAlternateScreen != nowAlt {
            handleAlternateScreenChanged(nowAlt)
        }
        let cleaned = cleanLabel(SSHOutputSanitizer.clean(title)).trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty {
            let term = terminal.getTerminal()
            if !nowAlt && term.keyboardEnhancementFlags.isEmpty && !terminal.isCursorHidden && term.mouseMode == .off {
                resetToShellPrompt()
            }
            return
        }

        var body = TerminalTitleResolver.stripUserAtHostPrefix(cleaned)
        guard !body.isEmpty else { return }

        if TerminalTitleResolver.idleShellNames.contains(body.lowercased()) {
            if !nowAlt && terminal.getTerminal().keyboardEnhancementFlags.isEmpty {
                resetToShellPrompt()
            }
            return
        }

        var aiHint = Self.classifyAIOSCTitle(body)
        let isWindowsTitlePath = body.range(of: #"^[A-Za-z]:[\\/]"#, options: .regularExpression) != nil
        if aiHint == .none && (body.hasPrefix("~") || body.hasPrefix("/") || isWindowsTitlePath) {
            if let split = TerminalTitleResolver.splitCompositePathAndCommand(body), !split.cmdPart.isEmpty {
                let cmdLower = split.cmdPart.lowercased()
                let cmdIsPath = split.cmdPart.hasPrefix("~") || split.cmdPart.hasPrefix("/") || split.cmdPart.hasPrefix("..") || split.cmdPart.hasPrefix("…")
                let short = String(split.pathPart.prefix(64))
                setOSCPromptDirectory(short)
                if !TerminalTitleResolver.idleShellNames.contains(cmdLower) && !cmdIsPath {
                    if !nowAlt { publishVerifiedDirectory(split.pathPart) }
                    body = split.cmdPart
                    aiHint = Self.classifyAIOSCTitle(body)
                } else {
                    if !nowAlt {
                        publishVerifiedDirectory(split.pathPart)
                        resetToShellIfNotPreserved()
                    }
                    return
                }
            } else {
                let pathPart = body.trimmingCharacters(in: .whitespaces)
                if !pathPart.contains(" -") {
                    let short = String(pathPart.prefix(64))
                    setOSCPromptDirectory(short)
                    if !nowAlt {
                        publishVerifiedDirectory(pathPart)
                        resetToShellIfNotPreserved()
                    }
                    return
                }
            }
        }

        switch aiHint {
        case .idle:
            busyTitleLeaseToken = UUID(); busyTitleLeaseTask?.cancel(); busyTitleLeaseTask = nil
            streamQuietToken = UUID(); streamQuietTask?.cancel(); streamQuietTask = nil
            let hadBusySignal = activityMachine.applyOSCTitleHint(.idle, inAlternateScreen: nowAlt)
            applyInteractiveCLITitleCandidate(Self.stripLeadingCLISpinnerPrefix(body))
            reconcileActivityTransition(explicitIdleAfterBusy: hadBusySignal)
            return

        case .busy:
            activityMachine.applyOSCTitleHint(.busy, inAlternateScreen: nowAlt)
            busyTitleLeaseTask?.cancel()
            let token = UUID()
            busyTitleLeaseToken = token
            busyTitleLeaseTask = Task { @MainActor [weak self] in
                defer {
                    if let self, self.busyTitleLeaseToken == token { self.busyTitleLeaseTask = nil }
                }
                while let self, !Task.isCancelled, self.busyTitleLeaseToken == token {
                    do { try await Task.sleep(for: .milliseconds(Self.busyTitleLeaseDurationMilliseconds)) } catch { return }
                    guard !Task.isCancelled, self.busyTitleLeaseToken == token else { return }
                    guard self.oscTitleHint == .busy else { return }
                    let probe = self.refreshScreenActivitySignal(force: true)
                    if probe.explicitIdleAfterBusy || self.activityMachine.screenSignal == .aiWaitingApproval {
                        self.reconcileActivityTransition(explicitIdleAfterBusy: probe.explicitIdleAfterBusy)
                        return
                    }
                    if self.activityMachine.shouldKeepBusyLeaseAlive(
                        leaseDuration: .milliseconds(Self.busyTitleLeaseDurationMilliseconds)
                    ) {
                        continue
                    }
                    self.oscTitleHint = .none
                    self.reconcileActivityTransition()
                    return
                }
            }
            applyInteractiveCLITitleCandidate(Self.stripLeadingCLISpinnerPrefix(body))
            reconcileActivityTransition()
            return

        case .none:
            break
        }

        let rawBeforeStrip = body
        body = Self.stripLeadingCLISpinnerPrefix(body)
        guard !body.isEmpty else { return }

        let isInteractiveCLIContext = foregroundMode == .interactiveCLI
            || activityMachine.enteredInteractiveCLISession
            || Self.isInteractiveCLICommand(body)
            || TerminalTitleResolver.isKnownAICLITitle(rawBeforeStrip)

        if isInteractiveCLIContext {
            if nowAlt {
                activityMachine.altScreenAllowsAICLI = true
            } else if foregroundMode == .shellPrompt || foregroundMode == .batchCommand {
                foregroundMode = .interactiveCLI
            }
            applyInteractiveCLITitleCandidate(body)
        } else {
            if isCurrentDirectoryBasename(body) || TerminalTitleResolver.isRuntimeOrVersionNoise(body) {
                return
            }
            let compact = String(body.prefix(Self.maxActiveCommandLength))
            if activeCommand != compact { activeCommand = compact }
        }
        reconcileActivityTransition()
    }

    func shouldPreserveInteractiveCLIOnShellNotification() -> Bool {
        let term = terminal.getTerminal()
        let justSubmitted = activityMachine.lastCommandSubmittedAt.map { ContinuousClock.now - $0 < .milliseconds(450) } ?? false
        if justSubmitted || !term.keyboardEnhancementFlags.isEmpty {
            return true
        }
        guard foregroundMode == .interactiveCLI else { return false }
        if terminal.isCursorHidden || term.mouseMode != .off {
            return true
        }
        // If TUI modes are off and the cursor clearly returned to a shell prompt, allow resetting
        // even when a previous AI CLI left behind a stale `oscTitleHint == .idle`.
        if TerminalDirectoryTracker.looksLikeIdlePromptBeforeCursor(in: terminal)
            && TerminalDirectoryTracker.looksLikeShellPromptReturnBeforeCursor(in: terminal) {
            return false
        }
        return oscTitleHint != .none
            || activityMachine.screenSignal == .aiBusy
            || activityMachine.screenSignal == .aiIdlePrompt
            || activityMachine.screenSignal == .aiWaitingApproval
    }

    func resetToShellIfNotPreserved() {
        if !shouldPreserveInteractiveCLIOnShellNotification() {
            resetToShellPrompt()
        }
    }

    // MARK: - Directory Tracking & SFTP Sync

    func queueInitialDirectory(_ directory: String) {
        let cleaned = String(
            SSHOutputSanitizer.clean(directory)
                .unicodeScalars
                .filter { !CharacterSet.controlCharacters.contains($0) }
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        let cmd = Self.buildInitialDirectoryCommand(cleaned)
        if isDemo {
            let short = String(cleanLabel(cleaned).prefix(64))
            setOSCPromptDirectory(short)
            publishVerifiedDirectory(cleaned)
            if previewShown {
                let promptDir = compactDirectoryLabel.isEmpty ? short : compactDirectoryLabel
                terminal.feed(text: "\r\ndeploy\u{1b}[38;2;154;201;169m@\(cleanLabel(server.displayName))\u{1b}[0m:\u{1b}[38;2;139;172;196m\(promptDir)\u{1b}[0m$ ")
            }
            return
        }
        guard let cmd else {
            setOSCPromptDirectory("~")
            return
        }
        setOSCPromptDirectory(String(cleanLabel(cleaned).prefix(64)))
        if status == .connected && terminal.acceptsShellInput {
            let payload = "\(cmd)\r"
            terminal.send(source: terminal, data: Array(payload.utf8)[...])
            schedulePostCommandDirectorySync(cdTarget: cleaned, delayMilliseconds: 170)
            terminal.window?.makeFirstResponder(terminal)
        } else {
            queuedCommandAfterConnect = (cmd, true)
        }
    }

    func recordSyncedDirectoryFromSFTP(_ confirmedPath: String) {
        let cleaned = confirmedPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        let fullNext = String(cleaned.prefix(4_096))
        let displayNext = String(cleanLabel(cleaned).prefix(64))
        if remoteDirectory != displayNext { remoteDirectory = displayNext }
        if fullRemoteDirectory != fullNext {
            fullRemoteDirectory = fullNext
            directoryTracker.recordDirectorySequenceIncrement()
        }
    }

    func publishVerifiedDirectory(_ rawPath: String) {
        let cleaned = String(
            SSHOutputSanitizer.clean(rawPath)
                .unicodeScalars
                .filter { !CharacterSet.controlCharacters.contains($0) }
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        let fullNext = String(cleaned.prefix(4_096))
        let displayNext = String(cleanLabel(cleaned).prefix(64))
        if remoteDirectory != displayNext { remoteDirectory = displayNext }
        if fullRemoteDirectory != fullNext {
            fullRemoteDirectory = fullNext
            if !fullNext.isEmpty { lastConnectedDirectory = fullNext }
            directoryTracker.recordDirectorySequenceIncrement()
            let canDriveDirectorySync: Bool
            if let container = _splitContainer, container.hasSplits {
                canDriveDirectorySync = container.focusedSessionID == id || container.displaySession.id == id
            } else if let container = _splitContainer {
                canDriveDirectorySync = container.displaySession.id == id
            } else {
                canDriveDirectorySync = true
            }
            if !fullNext.isEmpty && canDriveDirectorySync { onRemoteDirectoryChanged?(fullNext) }
        }
    }

    func schedulePostCommandDirectorySync(cdTarget: String?, delayMilliseconds: Int) {
        let expectedGen = connectionDriver.generation
        directoryTracker.schedulePostCommandDirectorySync(
            cdTarget: cdTarget,
            delayMilliseconds: delayMilliseconds,
            session: self,
            isStillCurrentGeneration: { [weak self] in self?.connectionDriver.generation == expectedGen },
            activeConnectionProvider: { [weak self] in self?.connectionDriver.connection },
            onPublishVerified: { [weak self] path in self?.publishVerifiedDirectory(path) },
            onHeuristicFallback: { [weak self] target in self?.onHeuristicDirectoryChanged?(target) }
        )
    }

    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        let nowAlt = terminal.isAlternateScreen
        if inAlternateScreen != nowAlt { inAlternateScreen = nowAlt }
        if !nowAlt {
            if foregroundMode != .interactiveCLI || !shouldPreserveInteractiveCLIOnShellNotification() {
                resetToShellPrompt()
            }
        }
        if let directory, !directory.isEmpty {
            publishVerifiedDirectory(TerminalDirectoryTracker.parseOSC7Path(directory))
        } else {
            remoteDirectory = ""
            fullRemoteDirectory = ""
        }
    }

    func resolveCurrentRemoteDirectory() async -> String? {
        if let container = _splitContainer {
            let active = container.displaySession
            if active !== self {
                return await active.resolveCurrentRemoteDirectory()
            }
        }
        if isDemo {
            if !fullRemoteDirectory.isEmpty { return fullRemoteDirectory }
            if !directoryTracker.oscPromptDirectory.isEmpty { return directoryTracker.oscPromptDirectory }
            return "/srv/app"
        }
        if status == .connected, let activeConnection = connectionDriver.connection {
            if let probed = await activeConnection.probeInteractiveDirectory(), !probed.isEmpty {
                publishVerifiedDirectory(probed)
                return probed
            }
        }
        if !fullRemoteDirectory.isEmpty { return fullRemoteDirectory }
        if let promptPath = TerminalDirectoryTracker.extractCurrentCursorPromptDirectory(from: terminal) {
            publishVerifiedDirectory(promptPath)
            return promptPath
        }
        return !directoryTracker.oscPromptDirectory.isEmpty ? directoryTracker.oscPromptDirectory : nil
    }
}
