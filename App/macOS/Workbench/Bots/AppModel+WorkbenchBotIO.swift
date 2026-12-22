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
                    attachBotCommandSyncHook(to: pty.terminal, sessionID: spawnedID)
                }
                return spawnedID
            }
            let agentKind = engine.flatMap { WorkbenchAgentKind(rawValue: $0.lowercased()) }
            let item = WorkbenchSessionItem(
                id: UUID(), nodeID: WorkbenchNodeItem.localMacNodeID,
                title: agentKind?.shortName ?? "zsh", directory: resolvedDir,
                statusText: isDemo ? "演示模式（本地子终端预览）" : "本地终端已就绪",
                isConnected: true, isDetached: false, hasUnreadOutput: false,
                isLocalScaffold: true, launchCommand: trimmedCmd, agentKind: agentKind,
                turnState: .idle, pendingApproval: nil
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
        attachBotCommandSyncHook(to: created.splitContainer.displaySession.terminal, sessionID: created.id)
        if isDemo { created.showPreview() }
        notifyWorkspaceSessionsChanged()
        return created.id
    }

    func attachBotCommandSyncHook(to terminal: SSHShellView, sessionID: UUID) {
        let existing = terminal.semanticCommandStateChangedHandler
        var lastSyncedBlockID: UInt64 = 0
        terminal.semanticCommandStateChangedHandler = { [weak self, weak terminal] in
            existing?()
            guard let self, let terminal, !terminal.isAlternateScreen else { return }
            let term = terminal.getTerminal()
            guard let block = term.semanticCommandBlocks.last(where: { $0.phase == .finished }),
                  block.id != lastSyncedBlockID else { return }
            lastSyncedBlockID = block.id
            let cmd = (block.commandText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let out = term.extractCommandOutput(for: block, includeCommand: false)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cmd.isEmpty || !out.isEmpty else { return }
            self.workbenchBotStore.syncTerminalCommandCompletion(
                sessionID: sessionID,
                command: cmd.isEmpty ? "终端命令" : cmd,
                exitCode: block.exitCode,
                excerpt: out.isEmpty ? nil : out
            )
        }
    }

    func captureSanitizedTerminalExcerpt(for sessionID: UUID) -> WorkbenchBotStore.TerminalExcerptCapture? {
        let shellView: SSHShellView?
        let activeCmd: String?
        if let pty = localPTYSession(for: sessionID) {
            shellView = pty.terminal
            activeCmd = pty.launchCommand
        } else if let remote = session(byTabID: sessionID) {
            let pane = remote.splitContainer.displaySession
            shellView = pane.terminal
            let cmd = pane.activeCommand.trimmingCharacters(in: .whitespacesAndNewlines)
            activeCmd = cmd.isEmpty ? nil : cmd
        } else {
            if isDemo, let local = workbenchState.localSessions.first(where: { $0.id == sessionID }) {
                return (local.launchCommand ?? "git status -sb", 0, "## main...origin/main\n（演示子终端输出快照）")
            }
            return nil
        }
        guard let shellView else { return nil }
        let term = shellView.getTerminal()
        if !shellView.isAlternateScreen,
           let lastBlock = term.semanticCommandBlocks.last(where: { $0.phase == .finished }) {
            let extracted = term.extractCommandOutput(for: lastBlock, includeCommand: false)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let redacted = BotSecretRedactor.redactExcerpt(extracted), !redacted.isEmpty {
                let cmd = lastBlock.commandText?.trimmingCharacters(in: .whitespacesAndNewlines)
                return ((cmd?.isEmpty == false) ? cmd : activeCmd, lastBlock.exitCode, redacted)
            }
        }
        let rows = max(0, term.rows)
        var lines: [String] = []
        lines.reserveCapacity(min(rows, 36))
        for row in 0..<rows {
            if let line = term.getLine(row: row) {
                let text = line.translateToString(trimRight: true)
                if !text.trimmingCharacters(in: .whitespaces).isEmpty { lines.append(text) }
            }
        }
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
           pty.terminal.acceptsShellInput {
            return await WorkbenchReviewPaste.deliver(safe, to: pty.terminal)
        }
        if let remote = session(byTabID: sessionID) {
            let target = remote.splitContainer.displaySession
            guard target.status == .connected, !target.isDemo, target.terminal.acceptsShellInput else { return false }
            return await WorkbenchReviewPaste.deliver(safe, to: target.terminal)
        }
        return false
    }
}
