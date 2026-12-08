import Foundation
import SSHMonCore
import SSHMonSSHMac

extension WorkbenchBotStore {
    // MARK: - Per-Bot Policy Overrides (Syncs to netd when online; safe offline fallback)

    /// Updates this Bot's `ApprovalMode` override (`nil` inherits global default `.balanced`).
    /// Note: setting `.autonomous` ("本 Bot 放手跑") NEVER weakens hardcoded Tier C confirmations.
    func updateApprovalMode(_ mode: ApprovalMode?, for botID: UUID, now: Date = Date()) {
        guard let idx = bots.firstIndex(where: { $0.id == botID }) else { return }
        let nowMs = WorkbenchBot.nowUnixMs(now)
        bots[idx].policy.approvalMode = mode
        bots[idx].policy.updatedAtUnixMs = nowMs
        bots[idx].updatedAtUnixMs = nowMs
        let policy = bots[idx].policy
        persistBestEffort(now: now)
        syncPolicyToDaemon(policy)
    }

    /// Updates this Bot's quota-exhaustion strategy (`nil` inherits global default `.sameEngineResume`)
    /// and optional preferred engine (`nil` keeps current override; pass `""` or `"inherit"` to clear).
    func updateQuotaStrategy(
        _ strategy: QuotaExhaustedStrategy?,
        preferredEngine: String? = nil,
        for botID: UUID,
        now: Date = Date()
    ) {
        guard let idx = bots.firstIndex(where: { $0.id == botID }) else { return }
        let nowMs = WorkbenchBot.nowUnixMs(now)
        bots[idx].policy.quotaStrategy = strategy
        if let preferredEngine {
            let trimmed = preferredEngine.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if trimmed.isEmpty || trimmed == "inherit" {
                bots[idx].policy.preferredEngine = nil
            } else {
                let normalized = WorkbenchBot.normalizedEngine(trimmed)
                bots[idx].policy.preferredEngine = normalized
                if normalized != "auto" {
                    bots[idx].activeEngine = normalized
                }
            }
        }
        bots[idx].policy.updatedAtUnixMs = nowMs
        bots[idx].updatedAtUnixMs = nowMs
        let policy = bots[idx].policy
        persistBestEffort(now: now)
        syncPolicyToDaemon(policy)
    }

    func updateActiveEngine(_ engine: String, for botID: UUID, now: Date = Date()) {
        guard let idx = bots.firstIndex(where: { $0.id == botID }) else { return }
        let normalized = WorkbenchBot.normalizedEngine(engine)
        bots[idx].activeEngine = normalized
        bots[idx].updatedAtUnixMs = WorkbenchBot.nowUnixMs(now)
        persistBestEffort(now: now)
    }

    func syncPolicyOverrideIfNeeded(_ policy: SessionAutonomyPolicy) {
        syncPolicyToDaemon(policy)
    }

    private func syncPolicyToDaemon(_ policy: SessionAutonomyPolicy) {
        guard !isDemo, let ipcClient else { return }
        let isAllNil = policy.approvalMode == nil
            && policy.quotaStrategy == nil
            && policy.preferredEngine == nil
            && policy.targetFailoverEngine == nil
        Task { @MainActor [weak self] in
            guard self != nil else { return }
            if isAllNil {
                _ = try? await ipcClient.deleteSessionAutonomyPolicy(sessionId: policy.sessionId, timeout: 3)
            } else {
                _ = try? await ipcClient.updateSessionAutonomyPolicy(policy, timeout: 3)
            }
        }
    }

    // MARK: - Quota Exhaustion Routing & Persistent Auto-Resume

    /// Routes a detected rate-limit / quota exhaustion for `sessionID` using the owning Bot's
    /// resolved policy (`same_engine_resume`, `failover_chain`, or `manual`).
    /// Updates state immediately with a safe offline fallback and persists via `auto-resume-daemon` IPC.
    @discardableResult
    func handleQuotaExhausted(
        sessionID: UUID,
        snapshot: AgentQuotaSnapshot,
        healthyEngines: [String],
        now: Date = Date()
    ) -> WorkbenchBot? {
        guard let idx = bots.firstIndex(where: { !$0.status.isArchived && $0.sessionIDs.contains(sessionID) }) else {
            return nil
        }
        let nowMs = WorkbenchBot.nowUnixMs(now)
        var bot = bots[idx]
        let effective = bot.effectivePolicy(defaults: globalDefaults)
        let exhaustedEngine = snapshot.agentKind == .none
            ? (bot.activeEngine == "auto" ? "claude" : bot.activeEngine)
            : snapshot.agentKind.rawValue
        let reason: QuotaExhaustedReason = {
            switch snapshot.exhaustedReason {
            case "weekly_limit": return .weeklyLimit
            case "rate_limit": return .rateLimit
            default: return .fiveHourLimit
            }
        }()
        let resetAtMs = snapshot.earliestExhaustedResetAtUnixMs
            ?? snapshot.rateLimitResetAtUnixMs
            ?? (nowMs + Int64(effective.fallbackBackoffSec) * 1000)

        if effective.quotaStrategy == .failoverChain,
           let nextEngine = pickNextHealthyEngine(
               excluding: exhaustedEngine,
               order: effective.fallbackOrder,
               preferredTarget: effective.targetFailoverEngine,
               healthy: healthyEngines
           ) {
            bot.activeEngine = nextEngine
            bot.status = .working
            bot.resumeTask = nil
            bot.currentStep = "已切至 \(WorkbenchBot.engineDisplayName(nextEngine)) 继续"
            bot.steps.append(WorkbenchBotStep(
                title: bot.currentStep,
                nodeID: bot.targetNodeIDs.first,
                status: .running,
                detail: "\(WorkbenchBot.engineDisplayName(exhaustedEngine)) 额度耗尽，自动接力",
                updatedAtUnixMs: nowMs
            ))
            bot.updatedAtUnixMs = nowMs
            bots[idx] = bot
            persistBestEffort(now: now)
            reportExhaustionToDaemon(
                bot: bot,
                engine: exhaustedEngine,
                reason: reason,
                resetAtMs: resetAtMs,
                healthyEngines: healthyEngines
            )
            return bot
        }

        let taskStatus: TaskResumeStatus = effective.quotaStrategy == .manual ? .pausedManual : .queued
        let scheduledResumeAtMs: Int64 = effective.quotaStrategy == .manual ? 0 : resetAtMs
        let resumeTask = ScheduledResumeTask(
            id: "resume-\(bot.id.uuidString.lowercased().prefix(8))-\(nowMs)",
            sessionId: bot.id.uuidString.lowercased(),
            nodeId: bot.primaryNodeID.uuidString.lowercased(),
            engine: exhaustedEngine,
            taskGoal: bot.goal,
            currentStep: bot.currentStep,
            reason: reason,
            status: taskStatus,
            resumeAtUnixMs: scheduledResumeAtMs,
            createdAtUnixMs: nowMs,
            updatedAtUnixMs: nowMs,
            attemptCount: 0,
            maxAttempts: effective.maxAutoRetries
        )
        bot.status = .pausedQuota
        bot.resumeTask = resumeTask
        bot.appendMessage(WorkbenchBotMessage(
            role: .quota,
            title: "\(WorkbenchBot.engineDisplayName(exhaustedEngine)) 额度已耗尽",
            text: effective.quotaStrategy == .manual
                ? "已按当前 Bot 策略暂停，等待你手动重试或切换引擎继续。"
                : "已排入自动续跑队列，额度重置后会自动恢复；你也可以立即重试或切换引擎继续。",
            nodeID: bot.primaryNodeID,
            sessionID: sessionID,
            engine: exhaustedEngine,
            status: .paused,
            createdAtUnixMs: nowMs,
            updatedAtUnixMs: nowMs
        ))
        bot.updatedAtUnixMs = nowMs
        for sIdx in bot.steps.indices where bot.steps[sIdx].status == .running {
            bot.steps[sIdx].status = .paused
            bot.steps[sIdx].updatedAtUnixMs = nowMs
        }
        bots[idx] = bot
        persistBestEffort(now: now)
        reportExhaustionToDaemon(
            bot: bot,
            engine: exhaustedEngine,
            reason: reason,
            resetAtMs: scheduledResumeAtMs,
            healthyEngines: healthyEngines
        )
        return bot
    }

    /// Routes a `.quotaLimitHit` event emitted directly by `BotCLIRunner` during a conversation turn.
    func pauseBotForQuota(
        botID: UUID,
        engine: String,
        resetAtUnixMs: Int64?,
        message: String,
        healthyEngines: [String],
        now: Date = Date()
    ) {
        guard let idx = bots.firstIndex(where: { $0.id == botID }) else { return }
        let nowMs = WorkbenchBot.nowUnixMs(now)
        var bot = bots[idx]
        let effective = bot.effectivePolicy(defaults: globalDefaults)
        let concrete = BotCLIInvocationBuilder.resolveConcreteEngine(engine)
        let resetAtMs = resetAtUnixMs ?? (nowMs + Int64(effective.fallbackBackoffSec) * 1000)

        for mIdx in bot.messages.indices where bot.messages[mIdx].isStreaming {
            bot.messages[mIdx].isStreaming = false
            bot.messages[mIdx].status = .paused
            bot.messages[mIdx].updatedAtUnixMs = nowMs
        }

        if effective.quotaStrategy == .failoverChain,
           let nextEngine = pickNextHealthyEngine(
               excluding: concrete,
               order: effective.fallbackOrder,
               preferredTarget: effective.targetFailoverEngine,
               healthy: healthyEngines
           ) {
            bot.activeEngine = nextEngine
            bot.status = .working
            bot.resumeTask = nil
            bot.currentStep = "已切至 \(WorkbenchBot.engineDisplayName(nextEngine)) 继续"
            bot.appendMessage(WorkbenchBotMessage(
                role: .quota,
                title: "\(WorkbenchBot.engineDisplayName(concrete)) 额度耗尽，已自动切换至 \(WorkbenchBot.engineDisplayName(nextEngine))",
                text: message,
                nodeID: bot.primaryNodeID,
                engine: nextEngine,
                status: .completed,
                createdAtUnixMs: nowMs,
                updatedAtUnixMs: nowMs
            ))
            bot.updatedAtUnixMs = nowMs
            bots[idx] = bot
            persistBestEffort(now: now)
            return
        }

        let taskStatus: TaskResumeStatus = effective.quotaStrategy == .manual ? .pausedManual : .queued
        let scheduledResumeAtMs: Int64 = effective.quotaStrategy == .manual ? 0 : resetAtMs
        bot.status = .pausedQuota
        bot.resumeTask = ScheduledResumeTask(
            id: "resume-\(bot.id.uuidString.lowercased().prefix(8))-\(nowMs)",
            sessionId: bot.id.uuidString.lowercased(),
            nodeId: bot.primaryNodeID.uuidString.lowercased(),
            engine: concrete,
            taskGoal: bot.goal,
            currentStep: bot.currentStep,
            reason: .rateLimit,
            status: taskStatus,
            resumeAtUnixMs: scheduledResumeAtMs,
            createdAtUnixMs: nowMs,
            updatedAtUnixMs: nowMs,
            attemptCount: 0,
            maxAttempts: effective.maxAutoRetries
        )
        bot.appendMessage(WorkbenchBotMessage(
            role: .quota,
            title: "\(WorkbenchBot.engineDisplayName(concrete)) 额度已耗尽",
            text: message.isEmpty ? "等待额度重置后自动续跑。" : message,
            nodeID: bot.primaryNodeID,
            engine: concrete,
            status: .paused,
            createdAtUnixMs: nowMs,
            updatedAtUnixMs: nowMs
        ))
        for sIdx in bot.steps.indices where bot.steps[sIdx].status == .running {
            bot.steps[sIdx].status = .paused
            bot.steps[sIdx].updatedAtUnixMs = nowMs
        }
        bot.updatedAtUnixMs = nowMs
        bots[idx] = bot
        persistBestEffort(now: now)
        reportExhaustionToDaemon(
            bot: bot,
            engine: concrete,
            reason: .rateLimit,
            resetAtMs: scheduledResumeAtMs,
            healthyEngines: healthyEngines
        )
    }

    func retryBotNow(_ botID: UUID, now: Date = Date()) {
        guard let idx = bots.firstIndex(where: { $0.id == botID }) else { return }
        let taskID = bots[idx].resumeTask?.id
        let nowMs = WorkbenchBot.nowUnixMs(now)
        bots[idx].status = .working
        bots[idx].resumeTask = nil
        if bots[idx].currentStep.isEmpty {
            bots[idx].currentStep = "正在重试执行"
        }
        bots[idx].updatedAtUnixMs = nowMs
        persistBestEffort(now: now)
        if !isDemo, let taskID, let ipcClient {
            Task { @MainActor in
                _ = try? await ipcClient.triggerResumeTaskNow(id: taskID, timeout: 4)
            }
        }
    }

    func switchBotEngineNow(_ botID: UUID, to targetEngine: String, now: Date = Date()) {
        let normalized = WorkbenchBot.normalizedEngine(targetEngine)
        guard normalized != "auto", let idx = bots.firstIndex(where: { $0.id == botID }) else { return }
        let taskID = bots[idx].resumeTask?.id
        let nowMs = WorkbenchBot.nowUnixMs(now)
        bots[idx].activeEngine = normalized
        bots[idx].status = .working
        bots[idx].resumeTask = nil
        bots[idx].currentStep = "已切至 \(WorkbenchBot.engineDisplayName(normalized)) 继续"
        bots[idx].steps.append(WorkbenchBotStep(
            title: bots[idx].currentStep,
            nodeID: bots[idx].targetNodeIDs.first,
            status: .running,
            updatedAtUnixMs: nowMs
        ))
        bots[idx].updatedAtUnixMs = nowMs
        persistBestEffort(now: now)
        if !isDemo, let taskID, let ipcClient {
            Task { @MainActor in
                _ = try? await ipcClient.switchResumeTaskEngineNow(id: taskID, targetEngine: normalized, timeout: 4)
            }
        }
    }

    func cancelResumeTask(_ botID: UUID, now: Date = Date()) {
        guard let idx = bots.firstIndex(where: { $0.id == botID }) else { return }
        let taskID = bots[idx].resumeTask?.id
        bots[idx].resumeTask = nil
        if bots[idx].status == .pausedQuota {
            bots[idx].status = .idle
        }
        bots[idx].updatedAtUnixMs = WorkbenchBot.nowUnixMs(now)
        persistBestEffort(now: now)
        if !isDemo, let taskID, let ipcClient {
            Task { @MainActor in
                _ = try? await ipcClient.cancelResumeTask(id: taskID, timeout: 4)
            }
        }
    }

    /// Returns the preferred alternate concrete engine to offer in quick-switch buttons.
    func suggestedAlternateEngine(for bot: WorkbenchBot, healthyEngines: [String]) -> String {
        let effective = bot.effectivePolicy(defaults: globalDefaults)
        let current = bot.activeEngine == "auto" ? "claude" : bot.activeEngine
        return pickNextHealthyEngine(
            excluding: current,
            order: effective.fallbackOrder,
            preferredTarget: effective.targetFailoverEngine,
            healthy: healthyEngines
        ) ?? effective.fallbackOrder.first(where: { $0 != current }) ?? "codex"
    }

    private func pickNextHealthyEngine(
        excluding current: String,
        order: [String],
        preferredTarget: String?,
        healthy: [String]
    ) -> String? {
        let healthySet = Set(healthy.map { $0.lowercased() })
        if let target = preferredTarget?.lowercased(), target != current,
           healthySet.isEmpty || healthySet.contains(target) {
            return target
        }
        for candidate in order where candidate != current {
            if healthySet.contains(candidate) {
                return candidate
            }
        }
        return nil
    }

    private func reportExhaustionToDaemon(
        bot: WorkbenchBot,
        engine: String,
        reason: QuotaExhaustedReason,
        resetAtMs: Int64,
        healthyEngines: [String]
    ) {
        guard !isDemo, let ipcClient else { return }
        let req = QuotaExhaustedReportRequest(
            sessionId: bot.id.uuidString.lowercased(),
            nodeId: bot.targetNodeIDs.first?.uuidString.lowercased(),
            engine: engine,
            taskGoal: bot.goal,
            currentStep: bot.currentStep,
            reason: reason,
            resetAtUnixMs: resetAtMs,
            earliestResetAtUnixMs: resetAtMs,
            healthyEngines: healthyEngines
        )
        let botID = bot.id
        Task { @MainActor [weak self] in
            guard let self,
                  let response = try? await ipcClient.recordQuotaExhausted(req, timeout: 4),
                  let idx = self.bots.firstIndex(where: { $0.id == botID }) else { return }
            if self.bots[idx].status == .pausedQuota {
                self.bots[idx].resumeTask = response.task
                self.persistBestEffort()
            }
        }
    }
}
