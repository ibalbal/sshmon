import Foundation
import SSHMonCore
import SSHMonSSHMac

extension WorkbenchBotStore {
    // MARK: - 5-Engine CLI Discovery Cache

    func resolveEffectiveEngine(for bot: WorkbenchBot) -> String {
        let preferred = WorkbenchBot.normalizedEngine(bot.activeEngine)
        if preferred != "auto" { return preferred }
        let order = globalDefaults.fallbackOrder
        if let discovered = discoveryByNode[bot.primaryNodeID], !discovered.isEmpty {
            let installed = Set(discovered.filter(\.isInstalled).map(\.engine))
            if let first = order.first(where: { installed.contains($0) }) { return first }
        }
        if !isDemo && bot.primaryNodeID == WorkbenchNodeItem.localMacNodeID {
            let enriched = LocalAgentDiscovery.enrichedPATH()
            for eng in order {
                if let desc = AgentCLICatalog.descriptor(for: eng),
                   LocalAgentDiscovery.resolveBinary(desc.binaryName, basePATH: enriched) != nil {
                    return eng
                }
            }
        }
        let globalDefault = WorkbenchBot.normalizedEngine(globalDefaults.defaultEngine)
        return globalDefault != "auto" ? globalDefault : (order.first ?? "claude")
    }

    func refreshDiscovery(for nodeID: UUID, force: Bool = false) async {
        if !force, let cached = discoveryByNode[nodeID], !cached.isEmpty { return }
        guard !probingNodeIDs.contains(nodeID) else { return }
        if isDemo {
            discoveryByNode[nodeID] = Self.makeDemoDiscovery(for: nodeID)
            return
        }
        probingNodeIDs.insert(nodeID)
        defer { probingNodeIDs.remove(nodeID) }

        if nodeID == WorkbenchNodeItem.localMacNodeID {
            discoveryByNode[nodeID] = await LocalAgentDiscovery.detectAll(nodeID: "local")
            return
        }
        guard let probeExec = onRunRemoteProbe else { return }
        if let detected = try? await RemoteAgentDiscovery.probe(nodeID: nodeID.uuidString, execute: { cmd in
            try await probeExec(nodeID, cmd)
        }) {
            discoveryByNode[nodeID] = detected
        }
    }

    static func makeDemoDiscovery(for nodeID: UUID) -> [DetectedAgentCLI] {
        let nowMs = WorkbenchBot.nowUnixMs()
        let isLocal = nodeID == WorkbenchNodeItem.localMacNodeID
        let idStr = isLocal ? "local" : nodeID.uuidString
        return AgentCLICatalog.all.map { desc in
            let (installed, version): (Bool, String?) = switch desc.engine {
            case "claude": (true, "2.1.337")
            case "codex": (true, "0.169.0")
            case "gemini": (isLocal, isLocal ? "0.68.0" : nil)
            case "agy": (isLocal, isLocal ? "1.5.25" : nil)
            default: (false, nil)
            }
            return DetectedAgentCLI.from(
                descriptor: desc, nodeID: idStr, isInstalled: installed,
                binaryPath: installed ? "/opt/homebrew/bin/\(desc.binaryName)" : nil,
                version: version, hasConfigDir: installed,
                configPath: installed ? "/Users/demo/\(desc.relativeConfigDir)" : nil,
                probedAtUnixMs: nowMs
            )
        }
    }

    // MARK: - Structured Hybrid Conversation Execution (NEVER pastes prose into bare zsh!)

    @discardableResult
    func dispatchInstruction(
        _ rawInstruction: String,
        for botID: UUID,
        preferredNodeID: UUID? = nil,
        directory: String? = nil,
        now: Date = Date()
    ) -> WorkbenchBot? {
        sendConversationMessage(rawInstruction, for: botID, directoryOverride: directory, now: now)
    }

    @discardableResult
    func sendConversationMessage(
        _ rawMessage: String,
        for botID: UUID,
        directoryOverride: String? = nil,
        now: Date = Date()
    ) -> WorkbenchBot? {
        let text = rawMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let idx = bots.firstIndex(where: { $0.id == botID }) else { return nil }
        cancelActiveTurn(for: botID, silent: true)

        let nowMs = WorkbenchBot.nowUnixMs(now)
        var bot = bots[idx]
        if let dir = directoryOverride?.trimmingCharacters(in: .whitespacesAndNewlines), !dir.isEmpty {
            bot.workingDirectory = dir
        }
        if bot.goal.isEmpty {
            bot.goal = text
            if bot.name.hasPrefix("Bot ") || bot.name == "新 Bot" || bot.name.isEmpty {
                bot.name = WorkbenchBot.deriveName(fromGoal: text)
            }
        }
        let concreteEngine = resolveEffectiveEngine(for: bot)
        let primaryNode = bot.primaryNodeID
        let linkedSession = bot.terminalLinks.first(where: \.isPrimary)?.sessionID ?? bot.activeSessionID

        bot.currentStep = WorkbenchBot.deriveName(fromGoal: text, maxCharacters: 34)
        bot.status = .working
        bot.hasUnreadCompletion = false
        bot.resumeTask = nil
        bot.updatedAtUnixMs = nowMs
        for sIdx in bot.steps.indices where bot.steps[sIdx].status == .running {
            bot.steps[sIdx].status = .completed
            bot.steps[sIdx].updatedAtUnixMs = nowMs
        }
        bot.steps.append(WorkbenchBotStep(
            title: bot.currentStep, nodeID: primaryNode, status: .running,
            detail: text == bot.currentStep ? nil : text, updatedAtUnixMs: nowMs
        ))

        let assistantID = UUID()
        bot.appendMessage(WorkbenchBotMessage(
            role: .user, text: text, nodeID: primaryNode, engine: concreteEngine,
            status: .completed, createdAtUnixMs: nowMs, updatedAtUnixMs: nowMs
        ))
        bot.appendMessage(WorkbenchBotMessage(
            id: assistantID, role: .assistant, text: "", nodeID: primaryNode,
            sessionID: linkedSession, engine: concreteEngine, status: .running,
            isStreaming: true, createdAtUnixMs: nowMs + 1, updatedAtUnixMs: nowMs + 1
        ))
        bots[idx] = bot
        persistBestEffort(now: now)

        let runID = UUID()
        activeRunIDs[botID] = runID
        activeRunBotIDs.insert(botID)
        let snapshot = bot
        activeRunTasks[botID] = Task { @MainActor [weak self] in
            await self?.executeTurnStream(
                bot: snapshot, prompt: text, concreteEngine: concreteEngine,
                assistantMessageID: assistantID, linkedSessionID: linkedSession, runID: runID
            )
        }
        return bot
    }

    func cancelActiveTurn(for botID: UUID, silent: Bool = false) {
        guard let runID = activeRunIDs.removeValue(forKey: botID) else {
            activeRunBotIDs.remove(botID)
            activeRunTasks.removeValue(forKey: botID)?.cancel()
            return
        }
        cancelledRunIDs.insert(runID)
        activeRunBotIDs.remove(botID)
        activeRunTasks.removeValue(forKey: botID)?.cancel()

        if !silent, let idx = bots.firstIndex(where: { $0.id == botID }) {
            let nowMs = WorkbenchBot.nowUnixMs()
            for mIdx in bots[idx].messages.indices where bots[idx].messages[mIdx].isStreaming {
                bots[idx].messages[mIdx].isStreaming = false
                if bots[idx].messages[mIdx].role == .assistant {
                    let cur = bots[idx].messages[mIdx].text.trimmingCharacters(in: .whitespacesAndNewlines)
                    bots[idx].messages[mIdx].text = cur.isEmpty ? "已停止当前轮次。" : "\(cur)\n\n（已手动停止）"
                }
                bots[idx].messages[mIdx].status = .paused
                bots[idx].messages[mIdx].updatedAtUnixMs = nowMs
            }
            if bots[idx].status == .working {
                bots[idx].status = .idle
                bots[idx].currentStep = "已停止"
            }
            bots[idx].updatedAtUnixMs = nowMs
            persistBestEffort()
        }
        Task { [cliRunner] in await cliRunner.cancel(runID: runID) }
    }

    private func executeTurnStream(
        bot: WorkbenchBot,
        prompt: String,
        concreteEngine: String,
        assistantMessageID: UUID,
        linkedSessionID: TerminalTabID?,
        runID: UUID
    ) async {
        defer {
            if activeRunIDs[bot.id] == runID {
                activeRunIDs.removeValue(forKey: bot.id)
                activeRunTasks.removeValue(forKey: bot.id)
                activeRunBotIDs.remove(bot.id)
            }
            cancelledRunIDs.remove(runID)
        }

        if let custom = onCustomTurnStream?(bot, concreteEngine, prompt, runID) {
            await consumeStream(custom, botID: bot.id, assistantMessageID: assistantMessageID,
                                engine: concreteEngine, nodeID: bot.primaryNodeID,
                                linkedSessionID: linkedSessionID, runID: runID)
            return
        }
        if isDemo {
            let demo = makeDemoTurnStream(engine: concreteEngine, prompt: prompt, cwd: bot.workingDirectory)
            await consumeStream(demo, botID: bot.id, assistantMessageID: assistantMessageID,
                                engine: concreteEngine, nodeID: bot.primaryNodeID,
                                linkedSessionID: linkedSessionID, runID: runID)
            return
        }

        let effective = bot.effectivePolicy(defaults: globalDefaults)
        let invocation = BotCLIInvocationBuilder.buildTurnInvocation(
            engine: concreteEngine, prompt: prompt, workingDirectory: bot.workingDirectory,
            resumeSessionRef: bot.primaryCLISessionRef, approvalMode: effective.approvalMode
        )

        if bot.primaryNodeID == WorkbenchNodeItem.localMacNodeID {
            let enriched = LocalAgentDiscovery.enrichedPATH()
            let cachedBin = discoveryByNode[bot.primaryNodeID]?
                .first(where: { $0.engine == concreteEngine && $0.isInstalled })?.binaryPath
            let binName = AgentCLICatalog.descriptor(for: concreteEngine)?.binaryName ?? concreteEngine
            guard let binaryPath = cachedBin ?? LocalAgentDiscovery.resolveBinary(binName, basePATH: enriched) else {
                let alts = availableLocalAlternatives(excluding: concreteEngine, enrichedPATH: enriched)
                let altLine = alts.isEmpty
                    ? "请先在本机安装 Claude、Codex、Gemini、Antigravity (agy) 或 OpenCode CLI 后重试。"
                    : "本机已检测到可用引擎：\(alts.map { WorkbenchBot.engineDisplayName($0) }.joined(separator: "、"))，可在下方直接切换。"
                var tools: [String: UUID] = [:]
                applyStreamEvent(
                    .failed(message: "未在 This Mac 检测到 \(WorkbenchBot.engineDisplayName(concreteEngine)) CLI（\(binName)）。\(altLine)", exitCode: nil),
                    botID: bot.id, assistantMessageID: assistantMessageID, activeToolMessageIDs: &tools,
                    engine: concreteEngine, nodeID: bot.primaryNodeID, linkedSessionID: linkedSessionID, runID: runID
                )
                return
            }
            let expanded = BotCLIRunner.expandWorkingDirectory(bot.workingDirectory).path
            let hookEnv = await onFetchBrokerEnv?(bot.id, expanded) ?? [:]
            guard !Task.isCancelled && !cancelledRunIDs.contains(runID) else { return }
            let stream = await cliRunner.runLocalTurn(
                runID: runID, binaryPath: binaryPath, invocation: invocation,
                workingDirectory: bot.workingDirectory, enrichedPATH: enriched, extraEnvironment: hookEnv
            )
            await consumeStream(stream, botID: bot.id, assistantMessageID: assistantMessageID,
                                engine: concreteEngine, nodeID: bot.primaryNodeID,
                                linkedSessionID: linkedSessionID, runID: runID)
            return
        }

        guard let remoteExec = onRunRemoteShell else {
            var tools: [String: UUID] = [:]
            applyStreamEvent(
                .failed(message: "远端节点尚未连接或不可用，请点击「打开远端终端」建立 SSH 会话后重试。", exitCode: nil),
                botID: bot.id, assistantMessageID: assistantMessageID, activeToolMessageIDs: &tools,
                engine: concreteEngine, nodeID: bot.primaryNodeID, linkedSessionID: linkedSessionID, runID: runID
            )
            return
        }
        let targetNode = bot.primaryNodeID
        let remoteBin = discoveryByNode[targetNode]?
            .first(where: { $0.engine == concreteEngine && $0.isInstalled })?.binaryPath
        let stream = await cliRunner.runRemoteTurn(
            runID: runID, invocation: invocation, workingDirectory: bot.workingDirectory, resolvedBinary: remoteBin
        ) { cmd in
            try await remoteExec(targetNode, cmd)
        }
        await consumeStream(stream, botID: bot.id, assistantMessageID: assistantMessageID,
                            engine: concreteEngine, nodeID: targetNode,
                            linkedSessionID: linkedSessionID, runID: runID)
    }

    private func consumeStream(
        _ stream: AsyncStream<BotCLIStreamEvent>,
        botID: UUID,
        assistantMessageID: UUID,
        engine: String,
        nodeID: UUID,
        linkedSessionID: TerminalTabID?,
        runID: UUID
    ) async {
        var activeTools: [String: UUID] = [:]
        var sawTerminal = false
        for await event in stream {
            if cancelledRunIDs.contains(runID) { break }
            if case .completed = event { sawTerminal = true }
            if case .failed = event { sawTerminal = true }
            applyStreamEvent(
                event, botID: botID, assistantMessageID: assistantMessageID,
                activeToolMessageIDs: &activeTools, engine: engine,
                nodeID: nodeID, linkedSessionID: linkedSessionID, runID: runID
            )
        }
        if !sawTerminal && !cancelledRunIDs.contains(runID) {
            applyStreamEvent(
                .completed(summary: nil, exitCode: 0, cliSessionRef: nil),
                botID: botID, assistantMessageID: assistantMessageID,
                activeToolMessageIDs: &activeTools, engine: engine,
                nodeID: nodeID, linkedSessionID: linkedSessionID, runID: runID
            )
        }
    }

    func applyStreamEvent(
        _ event: BotCLIStreamEvent,
        botID: UUID,
        assistantMessageID: UUID,
        activeToolMessageIDs: inout [String: UUID],
        engine: String,
        nodeID: UUID,
        linkedSessionID: TerminalTabID?,
        runID: UUID,
        now: Date = Date()
    ) {
        guard let idx = bots.firstIndex(where: { $0.id == botID }) else { return }
        let nowMs = WorkbenchBot.nowUnixMs(now)
        var bot = bots[idx]
        var shouldPersist = false

        switch event {
        case .sessionStarted(let ref):
            bot.primaryCLISessionRef = ref
            shouldPersist = true

        case .assistantDelta(let delta):
            bot.updateMessage(id: assistantMessageID) {
                $0.text += delta; $0.isStreaming = true; $0.status = .running; $0.updatedAtUnixMs = nowMs
            }

        case .assistantMessage(let text):
            bot.updateMessage(id: assistantMessageID) { $0.text = text; $0.updatedAtUnixMs = nowMs }

        case .progressStep(let title):
            let clean = WorkbenchBot.deriveName(fromGoal: title, maxCharacters: 42)
            bot.currentStep = clean
            if bot.steps.last?.title != clean {
                for sIdx in bot.steps.indices where bot.steps[sIdx].status == .running {
                    bot.steps[sIdx].status = .completed; bot.steps[sIdx].updatedAtUnixMs = nowMs
                }
                bot.steps.append(WorkbenchBotStep(title: clean, nodeID: nodeID, status: .running, updatedAtUnixMs: nowMs))
            }

        case .toolStarted(let name, let summary, let command):
            let title = summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? name : summary
            let card = WorkbenchBotMessage(
                role: .subtask, title: title, nodeID: nodeID, sessionID: linkedSessionID,
                engine: engine, status: .running, toolName: name, command: command,
                isStreaming: true, createdAtUnixMs: nowMs, updatedAtUnixMs: nowMs
            )
            activeToolMessageIDs[name] = card.id
            bot.currentStep = WorkbenchBot.deriveName(fromGoal: title, maxCharacters: 34)
            bot.appendMessage(card)
            shouldPersist = true

        case .toolFinished(let name, let exitCode, let excerpt, let isError):
            let status: WorkbenchBotStepStatus = isError ? .failed : .completed
            if let existingID = activeToolMessageIDs.removeValue(forKey: name) {
                bot.updateMessage(id: existingID) {
                    $0.status = status; $0.exitCode = exitCode
                    if let excerpt { $0.outputExcerpt = excerpt }
                    $0.isStreaming = false; $0.updatedAtUnixMs = nowMs
                }
            } else {
                bot.appendMessage(WorkbenchBotMessage(
                    role: .subtask, title: name, nodeID: nodeID, sessionID: linkedSessionID,
                    engine: engine, status: status, toolName: name, exitCode: exitCode,
                    outputExcerpt: excerpt, isStreaming: false, createdAtUnixMs: nowMs, updatedAtUnixMs: nowMs
                ))
            }
            shouldPersist = true

        case .quotaLimitHit(let hitEngine, let resetAtMs, let message):
            bots[idx] = bot
            pauseBotForQuota(
                botID: botID, engine: hitEngine, resetAtUnixMs: resetAtMs,
                message: message, healthyEngines: onHealthyEngines?(hitEngine) ?? [], now: now
            )
            return

        case .completed(let summary, _, let ref):
            if let ref, !ref.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                bot.primaryCLISessionRef = ref
            }
            bot.updateMessage(id: assistantMessageID) {
                if $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let summary, !summary.isEmpty {
                    $0.text = summary
                }
                $0.isStreaming = false; $0.status = .completed; $0.updatedAtUnixMs = nowMs
            }
            for (_, toolID) in activeToolMessageIDs {
                bot.updateMessage(id: toolID) {
                    $0.isStreaming = false
                    if $0.status == .running { $0.status = .completed }
                    $0.updatedAtUnixMs = nowMs
                }
            }
            activeToolMessageIDs.removeAll()
            for sIdx in bot.steps.indices where bot.steps[sIdx].status == .running {
                bot.steps[sIdx].status = .completed; bot.steps[sIdx].updatedAtUnixMs = nowMs
            }
            if bot.status != .pausedQuota {
                bot.status = .completed
                let viewing = onIsViewingConversation?(botID) ?? false
                bot.hasUnreadCompletion = !viewing
                if !viewing { unreadConversationCounts[botID, default: 0] += 1 }
                if let summary, !summary.isEmpty {
                    bot.currentStep = WorkbenchBot.deriveName(fromGoal: summary, maxCharacters: 34)
                }
            }
            shouldPersist = true

        case .failed(let message, let exitCode):
            let wasCancelled = cancelledRunIDs.contains(runID)
            bot.updateMessage(id: assistantMessageID) {
                $0.isStreaming = false; $0.exitCode = exitCode
                let cur = $0.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if wasCancelled {
                    $0.status = .paused
                    $0.text = cur.isEmpty ? "已停止当前轮次。" : "\(cur)\n\n（已手动停止）"
                } else {
                    $0.status = .failed
                    $0.text = cur.isEmpty ? message : "\(cur)\n\n\(message)"
                }
                $0.updatedAtUnixMs = nowMs
            }
            for sIdx in bot.steps.indices where bot.steps[sIdx].status == .running {
                bot.steps[sIdx].status = wasCancelled ? .paused : .failed
                bot.steps[sIdx].updatedAtUnixMs = nowMs
            }
            if bot.status != .pausedQuota {
                bot.status = wasCancelled ? .idle : .failed
                bot.currentStep = wasCancelled ? "已停止" : WorkbenchBot.deriveName(fromGoal: message, maxCharacters: 34)
            }
            shouldPersist = true
        }

        bot.updatedAtUnixMs = nowMs
        bots[idx] = bot
        if shouldPersist { persistBestEffort(now: now) }
    }

    private func availableLocalAlternatives(excluding engine: String, enrichedPATH: String) -> [String] {
        if let cached = discoveryByNode[WorkbenchNodeItem.localMacNodeID], !cached.isEmpty {
            return cached.filter { $0.isInstalled && $0.engine != engine }.map(\.engine)
        }
        return GlobalAutonomyDefaults.concreteEngines.filter { candidate in
            guard candidate != engine, let desc = AgentCLICatalog.descriptor(for: candidate) else { return false }
            return LocalAgentDiscovery.resolveBinary(desc.binaryName, basePATH: enrichedPATH) != nil
        }
    }
}
