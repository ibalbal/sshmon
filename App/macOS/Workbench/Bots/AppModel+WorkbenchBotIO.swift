import AppKit
import Foundation
import SSHMonCore
import SSHMonSSHMac

extension AppModel {
    // MARK: - Child Metal PTY Spawning, OSC 133 Auto-Sync, Viewport Capture & Remote SSH Exec

    @discardableResult
    func spawnOwnedBotSession(
        on nodeID: UUID,
        directory: String? = nil,
        engine: String? = nil,
        command: String? = nil
    ) -> UUID? {
        installDefaultWorkbenchHooksIfNeeded()
        let trimmedDir = directory?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedDir = (trimmedDir?.isEmpty == false) ? trimmedDir! : "~"
        let trimmedCmd = command?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasCmd = (trimmedCmd?.isEmpty == false)
        let request = WorkbenchLaunchRequest(
            nodeID: nodeID,
            directory: resolvedDir,
            preset: hasCmd ? .custom : .loginShell,
            customCommand: trimmedCmd ?? ""
        )
        let shared = workbenchState
        if nodeID == WorkbenchNodeItem.localMacNodeID {
            if let spawnedID = shared.onSpawnLocalPTYSession?(request) {
                if let pty = shared.localPTYSessions[spawnedID] {
                    attachBotCommandSyncHook(toLocal: pty)
                }
                return spawnedID
            }
            guard isDemo else { return nil }
            let agentKind = engine.flatMap { WorkbenchAgentKind(rawValue: $0.lowercased()) }
            let item = WorkbenchSessionItem(
                id: UUID(), nodeID: WorkbenchNodeItem.localMacNodeID,
                title: agentKind?.shortName ?? "zsh", directory: resolvedDir,
                statusText: "演示模式（本地子终端预览）",
                isConnected: true, isDetached: false, hasUnreadOutput: false,
                launchCommand: trimmedCmd, agentKind: agentKind,
                turnState: .idle, pendingApproval: nil,
                isDemoPreview: true
            )
            shared.localSessions.append(item)
            shared.localPTYRevision &+= 1
            return item.id
        }
        guard states[nodeID] != nil, let created = createAdditionalTerminalSession(for: nodeID) else {
            return nil
        }
        if resolvedDir != "~" { created.queueInitialDirectory(resolvedDir) }
        if let cmd = trimmedCmd, !cmd.isEmpty, !isDemo {
            created.sendShellCommand(cmd, execute: true)
        }
        attachBotCommandSyncHook(toRemote: created)
        if isDemo { created.showPreview() }
        notifyWorkspaceSessionsChanged()
        return created.id
    }

    func attachBotCommandSyncHook(toLocal session: LocalPTYSession) {
        let existing = session.onCommandFinished
        let sessionID = session.id
        var lastSyncedBlockID: UInt64 = 0
        session.onCommandFinished = { [weak self, weak session] completion in
            existing?(completion)
            guard let self, let session, let core = session.core,
                  !core.state.modes.alternateScreen,
                  completion.blockID != lastSyncedBlockID else { return }
            lastSyncedBlockID = completion.blockID
            Task { @MainActor [weak self, weak core] in
                guard let self, let core else { return }
                await self.syncCompletedBlockFromCore(core, completion: completion, sessionID: sessionID)
            }
        }
    }

    func attachBotCommandSyncHook(toRemote session: SSHTerminalSession) {
        let pane = session.splitContainer.displaySession
        let existing = pane.onCommandFinished
        let sessionID = session.id
        var lastSyncedBlockID: UInt64 = 0
        pane.onCommandFinished = { [weak self, weak pane] completion in
            existing?(completion)
            guard let self, let pane, let core = pane.core,
                  !core.state.modes.alternateScreen,
                  completion.blockID != lastSyncedBlockID else { return }
            lastSyncedBlockID = completion.blockID
            Task { @MainActor [weak self, weak core] in
                guard let self, let core else { return }
                await self.syncCompletedBlockFromCore(core, completion: completion, sessionID: sessionID)
            }
        }
    }

    private func syncCompletedBlockFromCore(
        _ core: TerminalSessionCore,
        completion: TerminalCommandCompletion,
        sessionID: UUID
    ) async {
        let rawOutput: String
        do {
            rawOutput = try await core.commandOutput(
                blockID: completion.blockID,
                revision: completion.revision,
                includeCommand: false
            )
        } catch {
            return
        }
        let cmd = (completion.command ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let out = rawOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cmd.isEmpty || !out.isEmpty else { return }
        workbenchBotStore.syncTerminalCommandCompletion(
            sessionID: sessionID,
            command: cmd.isEmpty ? "终端命令" : cmd,
            exitCode: completion.exitCode,
            excerpt: out.isEmpty ? nil : out
        )
    }

    func captureSanitizedTerminalExcerpt(for sessionID: UUID) async -> WorkbenchBotStore.TerminalExcerptCapture? {
        let resolvedCore: TerminalSessionCore?
        let activeCmd: String?
        if let pty = localPTYSession(for: sessionID) {
            resolvedCore = pty.core
            activeCmd = pty.launchCommand
        } else if let remote = session(byTabID: sessionID) {
            let pane = remote.splitContainer.displaySession
            resolvedCore = pane.core
            let cmd = pane.activeCommand.trimmingCharacters(in: .whitespacesAndNewlines)
            activeCmd = cmd.isEmpty ? nil : cmd
        } else {
            if isDemo, let local = workbenchState.localSessions.first(where: { $0.id == sessionID }) {
                return (local.launchCommand ?? "git status -sb", 0, "## main...origin/main\n（演示子终端输出快照）")
            }
            return nil
        }
        guard let core = resolvedCore else { return nil }
        if !core.state.modes.alternateScreen {
            let semantic = await core.semanticSnapshot()
            if let lastBlock = semantic.blocks.last(where: { $0.phase == .finished }) {
                do {
                    let extracted = try await core.commandOutput(
                        blockID: lastBlock.id,
                        revision: semantic.revision,
                        includeCommand: false
                    ).trimmingCharacters(in: .whitespacesAndNewlines)
                    if let redacted = BotSecretRedactor.redactExcerpt(extracted), !redacted.isEmpty {
                        let cmd = lastBlock.commandText?.trimmingCharacters(in: .whitespacesAndNewlines)
                        return ((cmd?.isEmpty == false) ? cmd : activeCmd, lastBlock.exitCode, redacted)
                    }
                } catch {
                    // Fall through to viewport text snapshot if semantic revision advanced mid-read.
                }
            }
        }
        let bottom = max(0, core.state.scroll.bottomLine)
        let startRow = max(0, bottom - 36)
        let screen = await core.screenText(
            range: TerminalTextRange(startRow: startRow, startCol: 0, endRow: Int.max, endCol: Int.max)
        )
        let lines = screen
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { String($0) }
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let tail = lines.suffix(36).joined(separator: "\n")
        guard let redacted = BotSecretRedactor.redactExcerpt(tail), !redacted.isEmpty else {
            return activeCmd.map { ($0, nil, "（终端当前无新增文本输出）") }
        }
        return (activeCmd, nil, redacted)
    }

    /// Non-interactive remote SSH execution backed by the connection service (graceful error if offline/auth needed).
    func executeBotRemoteShell(
        on nodeID: UUID,
        script: String,
        timeout: TimeInterval
    ) async throws -> (stdout: String, stderr: String, exitCode: Int32) {
        guard let hostState = states[nodeID] else {
            throw SSHError.localPreparationFailed("未找到目标远端节点，请检查节点配置。")
        }
        guard let connectionService else {
            throw AirTTYConnError(code: .daemonUnavailable, message: "连接服务不可用。", stage: .channel)
        }
        guard timeout.isFinite, timeout > 0, timeout <= Double(AirTTYConnectionWireConstants.execMaxTimeoutSeconds) else {
            throw SSHError.invalidConfiguration("采集脚本或任务时限无效。")
        }
        let configuration = hostState.server.sshConfiguration(
            useSavedCredentials: hostState.useSavedCredentials,
            allowsAuthenticationInteraction: false,
            jumpHost: jumpChannel(for: hostState.server)
        )
        let server = hostState.server
        let directPeerID = server.isPeerSelfHost ? server.peerNodeID : nil
        let target = try configuration.connectionTarget(peerNodeID: directPeerID)
        let source = configuration.credentialSource(
            target: target, registry: credentialBindingRegistry, peerNodeID: directPeerID
        )
        let result = try await connectionService.exec(
            target, command: script, timeoutSeconds: Int(timeout.rounded(.up)), interactive: true,
            credentialSource: source, requestContext: .init(source: .background)
        )
        return (result.standardOutput, result.standardError, result.exitCode)
    }

    @discardableResult
    func deliverInstruction(_ rawText: String, toSessionID sessionID: UUID) async -> Bool {
        let safe = DiffAgentNoteFormatter.sanitizeForTerminal(rawText, allowNewlines: false)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !safe.isEmpty else { return false }
        if let pty = localPTYSession(for: sessionID), pty.isRunning, pty.isConnected, !pty.isDemo,
           pty.terminal.acceptsShellInput,
           let driver = pty.core,
           let writeTarget = driver.writeTarget {
            let result = await WorkbenchReviewPaste.deliver(safe, to: driver, target: writeTarget)
            if case .written = result { return true }
            return false
        }
        if let remote = session(byTabID: sessionID) {
            let target = remote.splitContainer.displaySession
            guard target.status == .connected,
                  !target.isDemo,
                  target.terminal.acceptsShellInput,
                  let driver = target.core,
                  let writeTarget = driver.writeTarget else { return false }
            let result = await WorkbenchReviewPaste.deliver(safe, to: driver, target: writeTarget)
            if case .written = result { return true }
            return false
        }
        return false
    }
}
