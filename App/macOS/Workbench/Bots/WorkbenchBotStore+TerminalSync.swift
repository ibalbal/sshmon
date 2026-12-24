import Foundation
import SSHMonCore
import SSHMonSSHMac

extension WorkbenchBotStore {
    // MARK: - Child CLI Terminal Creation & Sync Back to Main Conversation

    @discardableResult
    func openChildCLITerminal(
        for botID: UUID,
        nodeID: UUID,
        engine: String?,
        workingDirectory: String,
        initialPrompt: String? = nil,
        resumePrimaryRef: Bool = false,
        nodeName: String,
        now: Date = Date()
    ) -> TerminalTabID? {
        guard let idx = bots.firstIndex(where: { $0.id == botID }) else { return nil }
        let bot = bots[idx]
        let trimmedDir = workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedDir = trimmedDir.isEmpty ? (nodeID == bot.primaryNodeID ? bot.workingDirectory : "~") : trimmedDir
        let nowMs = WorkbenchBot.nowUnixMs(now)

        let concreteEngine: String?
        let launchCommand: String?
        let sessionRef: String?
        if let engine {
            let resolved = engine == "auto" ? resolveEffectiveEngine(for: bot) : WorkbenchBot.normalizedEngine(engine)
            let concrete = BotCLIInvocationBuilder.resolveConcreteEngine(resolved)
            concreteEngine = concrete
            let cachedBin = discoveryByNode[nodeID]?.first(where: { $0.engine == concrete && $0.isInstalled })?.binaryPath
            let isLocal = nodeID == WorkbenchNodeItem.localMacNodeID
            let enriched = (isLocal && !isDemo) ? LocalAgentDiscovery.enrichedPATH() : nil
            let localBin = (isLocal && !isDemo && cachedBin == nil)
                ? LocalAgentDiscovery.resolveBinary(concrete, basePATH: enriched)
                : cachedBin
            sessionRef = (resumePrimaryRef && nodeID == bot.primaryNodeID) ? bot.primaryCLISessionRef : nil
            let effective = bot.effectivePolicy(defaults: globalDefaults)
            launchCommand = BotCLIInvocationBuilder.buildInteractivePTYCommand(
                engine: concrete,
                workingDirectory: resolvedDir,
                resumeSessionRef: sessionRef,
                resolvedBinary: localBin,
                initialPrompt: initialPrompt,
                approvalMode: effective.approvalMode,
                enrichedPATHPrefix: enriched
            )
        } else {
            concreteEngine = nil
            launchCommand = nil
            sessionRef = nil
        }

        let spawnedID = onSpawnChildTerminal?(nodeID, resolvedDir, concreteEngine, launchCommand)
            ?? onEnsureSession?(nodeID, resolvedDir)
        guard let sid = spawnedID else { return nil }

        let isFirstPrimary = nodeID == bot.primaryNodeID && !bot.terminalLinks.contains(where: \.isPrimary)
        let cleanLabel = isFirstPrimary ? "主·\(nodeName)" : nodeName
        let link = WorkbenchBotTerminalLink(
            sessionID: sid,
            nodeID: nodeID,
            engine: concreteEngine ?? "auto",
            label: cleanLabel,
            isPrimary: isFirstPrimary,
            workingDirectory: resolvedDir,
            cliSessionRef: sessionRef,
            isInteractiveCLI: concreteEngine != nil,
            status: .running,
            lastSummary: initialPrompt,
            updatedAtUnixMs: nowMs
        )
        bots[idx].upsertTerminalLink(link)
        bots[idx].activeSessionID = sid

        let modeDesc = concreteEngine.map { WorkbenchBot.engineDisplayName($0) } ?? "Shell"
        let trimmedPrompt = initialPrompt?.trimmingCharacters(in: .whitespacesAndNewlines)
        let subtaskTitle = (trimmedPrompt?.isEmpty == false)
            ? trimmedPrompt!
            : "已启动交互式 \(modeDesc) 子终端"
        let cmdLine = (trimmedPrompt?.isEmpty == false)
            ? trimmedPrompt!
            : (concreteEngine.map { sessionRef != nil ? "\($0) --resume" : $0 } ?? "cd \(resolvedDir)")
        bots[idx].appendMessage(WorkbenchBotMessage(
            role: .subtask,
            title: subtaskTitle,
            nodeID: nodeID,
            sessionID: sid,
            engine: concreteEngine,
            status: .running,
            toolName: modeDesc,
            command: cmdLine,
            cliSessionRef: sessionRef,
            isManualTerminalSync: false,
            createdAtUnixMs: nowMs,
            updatedAtUnixMs: nowMs
        ))
        bots[idx].updatedAtUnixMs = nowMs
        persistBestEffort(now: now)
        return sid
    }

    /// Captures or ingests output from a child CLI terminal and posts a redacted `.subtask` card into `对话`.
    @discardableResult
    func syncManualTerminalOutput(
        botID: UUID,
        sessionID: TerminalTabID,
        command: String? = nil,
        exitCode: Int? = nil,
        excerpt: String? = nil,
        force: Bool = true,
        now: Date = Date()
    ) async -> WorkbenchBotMessage? {
        guard bots.contains(where: { $0.id == botID }) else { return nil }
        let captured = (excerpt == nil) ? await onCaptureTerminalExcerpt?(sessionID) : nil
        return recordTerminalOutput(
            botID: botID,
            sessionID: sessionID,
            command: command ?? captured?.command,
            exitCode: exitCode ?? captured?.exitCode,
            excerpt: excerpt ?? captured?.excerpt,
            force: force,
            now: now
        )
    }

    @discardableResult
    func recordTerminalOutput(
        botID: UUID,
        sessionID: TerminalTabID,
        command: String?,
        exitCode: Int?,
        excerpt: String?,
        force: Bool = true,
        now: Date = Date()
    ) -> WorkbenchBotMessage? {
        guard let idx = bots.firstIndex(where: { $0.id == botID }) else { return nil }
        let cleanExcerpt = BotSecretRedactor.redactExcerpt(excerpt)
        let cleanCommand = command.flatMap { BotSecretRedactor.redactExcerpt($0, maxCharacters: 400) }
        guard cleanExcerpt != nil || cleanCommand != nil else { return nil }

        let sig = "\(cleanCommand ?? "")|\(exitCode.map(String.init) ?? "")|\(cleanExcerpt ?? "")"
        if !force, lastSyncedSignatures[sessionID] == sig { return nil }
        lastSyncedSignatures[sessionID] = sig

        let nowMs = WorkbenchBot.nowUnixMs(now)
        let link = bots[idx].terminalLinks.first(where: { $0.sessionID == sessionID })
        let nodeID = link?.nodeID ?? bots[idx].primaryNodeID
        let engine = link?.isInteractiveCLI == true ? link?.engine : nil
        let status: WorkbenchBotStepStatus = (exitCode ?? 0) == 0 ? .completed : .failed
        let title = cleanCommand.map { WorkbenchBot.deriveName(fromGoal: $0, maxCharacters: 48) }
            ?? "终端输出摘要"

        let message = WorkbenchBotMessage(
            role: .subtask,
            title: title,
            nodeID: nodeID,
            sessionID: sessionID,
            engine: engine,
            status: status,
            toolName: link?.isInteractiveCLI == true
                ? WorkbenchBot.engineDisplayName(link?.engine ?? "auto")
                : "Shell",
            command: cleanCommand,
            exitCode: exitCode,
            outputExcerpt: cleanExcerpt,
            cliSessionRef: link?.cliSessionRef,
            isManualTerminalSync: true,
            isStreaming: false,
            createdAtUnixMs: nowMs,
            updatedAtUnixMs: nowMs
        )
        bots[idx].appendMessage(message)
        if let lIdx = bots[idx].terminalLinks.firstIndex(where: { $0.sessionID == sessionID }) {
            bots[idx].terminalLinks[lIdx].status = status
            bots[idx].terminalLinks[lIdx].lastSummary = cleanExcerpt ?? cleanCommand
            bots[idx].terminalLinks[lIdx].updatedAtUnixMs = nowMs
        }
        if !(onIsViewingConversation?(botID) ?? false) {
            unreadConversationCounts[botID, default: 0] += 1
        }
        bots[idx].updatedAtUnixMs = nowMs
        persistBestEffort(now: now)
        return bots[idx].messages.last
    }

    /// Auto-syncs a completed OSC 133 command inside a Bot-owned child terminal into main `对话`.
    func syncTerminalCommandCompletion(
        sessionID: TerminalTabID,
        command: String,
        exitCode: Int?,
        excerpt: String?,
        now: Date = Date()
    ) {
        guard let bot = bot(owningSession: sessionID) else { return }
        _ = recordTerminalOutput(
            botID: bot.id,
            sessionID: sessionID,
            command: command,
            exitCode: exitCode,
            excerpt: excerpt,
            force: false,
            now: now
        )
    }

    /// Bridges daemon `CanonicalAgentEvent` completion/error notifications from a child CLI PTY into `对话`.
    func syncBrokerEvent(_ event: CanonicalAgentEvent, sessionID: TerminalTabID, now: Date = Date()) {
        guard let idx = bots.firstIndex(where: {
            !$0.status.isArchived
                && ($0.sessionIDs.contains(sessionID) || $0.terminalLinks.contains(where: { $0.sessionID == sessionID }))
        }) else { return }
        let nowMs = WorkbenchBot.nowUnixMs(now)
        if let lIdx = bots[idx].terminalLinks.firstIndex(where: { $0.sessionID == sessionID }) {
            switch event.turnState {
            case .thinking, .toolRunning: bots[idx].terminalLinks[lIdx].status = .running
            case .waitingApproval, .waitingInput: bots[idx].terminalLinks[lIdx].status = .paused
            case .turnDone: bots[idx].terminalLinks[lIdx].status = .completed
            case .error: bots[idx].terminalLinks[lIdx].status = .failed
            case .none, .idle: break
            }
            bots[idx].terminalLinks[lIdx].updatedAtUnixMs = nowMs
        }
        guard event.turnState == .turnDone || event.turnState == .error else { return }
        let summary = event.summaryRedacted?.trimmingCharacters(in: .whitespacesAndNewlines)
        let toolLabel = event.approval?.toolName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (summary?.isEmpty == false) || (toolLabel?.isEmpty == false) else { return }
        _ = recordTerminalOutput(
            botID: bots[idx].id,
            sessionID: sessionID,
            command: toolLabel ?? event.kind.rawValue,
            exitCode: event.turnState == .error ? 1 : 0,
            excerpt: summary,
            force: false,
            now: now
        )
    }

    /// Deterministic streaming simulation used strictly in `--demo` mode (zero real subprocesses).
    func makeDemoTurnStream(engine: String, prompt: String, cwd: String) -> AsyncStream<BotCLIStreamEvent> {
        let displayEngine = WorkbenchBot.engineDisplayName(engine)
        let shortPrompt = WorkbenchBot.deriveName(fromGoal: prompt, maxCharacters: 36)
        return AsyncStream { continuation in
            let task = Task {
                continuation.yield(.sessionStarted(ref: "demo-\(engine)-\(UUID().uuidString.prefix(6).lowercased())"))
                continuation.yield(.progressStep(title: "正在 \(cwd) 分析任务…"))
                continuation.yield(.assistantDelta(text: "收到，已在演示模式下通过 \(displayEngine) 分析「\(shortPrompt)」。\n"))
                try? await Task.sleep(for: .milliseconds(160))
                guard !Task.isCancelled else { continuation.finish(); return }
                continuation.yield(.toolStarted(name: "Bash", summary: "检查工作区状态", command: "git status -sb"))
                try? await Task.sleep(for: .milliseconds(220))
                guard !Task.isCancelled else { continuation.finish(); return }
                continuation.yield(.toolFinished(
                    name: "Bash",
                    exitCode: 0,
                    excerpt: "## main...origin/main\n M api/handler.go\n（演示输出，未执行真实本地命令）",
                    isError: false
                ))
                continuation.yield(.assistantDelta(text: "工作区状态已核对完成。如需手动接管或发进一步指令，可点击上方「+ 开子 CLI」或卡片右侧「查看 CLI」/「分屏」。"))
                continuation.yield(.completed(summary: "已完成「\(shortPrompt)」演示分析", exitCode: 0, cliSessionRef: nil))
                continuation.finish()
            }
            continuation.onTermination = { @Sendable _ in task.cancel() }
        }
    }
}
