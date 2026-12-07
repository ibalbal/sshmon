import Foundation
import Observation

/// Pure `@Observable` coordinator for the macOS `Autopilot Lite` goal bar, compact plan card,
/// bounded self-heal retry state, Race 2-4 fan-out, and unified acceptance summary card.
@MainActor
@Observable
final class AutopilotWorkbenchStore {
    var goalDraft = ""
    var mode: AutopilotLaunchMode = .plan
    var targetSelection: AutopilotTargetSelection = .auto
    var defaultAgent: WorkbenchAgentKind = .claude
    var autoStartSimple = true
    var autoStartMulti = false
    var maxRetries = 3
    var phase: AutopilotRunPhase = .idle
    var planDraft: AutopilotPlanDraft?
    var isEditingPlan = false
    var acceptanceReport: AutopilotAcceptanceReport?
    var raceSlots: [RaceSlotConfig]
    var raceBroadcastEnabled = true
    var retryBudgetUsed = 0
    var retryBudgetExhausted = false
    var activeRunID: String?
    var isMergingOrOpeningPR = false
    var lastError: String?
    var statusNotice: String?

    @ObservationIgnored var planProvider: (@MainActor (_ goal: String, _ target: AutopilotTargetSelection, _ maxRetries: Int) async throws -> AutopilotPlanDraft)?
    @ObservationIgnored var startRunHandler: (@MainActor (_ approvedPlan: AutopilotPlanDraft) async throws -> String?)?
    @ObservationIgnored var cancelRunHandler: (@MainActor (_ runID: String?) async -> Void)?
    @ObservationIgnored var openDiffHandler: (@MainActor (_ report: AutopilotAcceptanceReport) -> Void)?
    @ObservationIgnored var drillTerminalHandler: (@MainActor (_ sessionID: UUID?, _ report: AutopilotAcceptanceReport?) -> Void)?
    @ObservationIgnored var mergeOrPRHandler: (@MainActor (_ report: AutopilotAcceptanceReport) async throws -> Void)?
    @ObservationIgnored var launchRaceHandler: (@MainActor (_ config: RaceFanoutConfig) async throws -> Void)?

    @ObservationIgnored private var generation: UInt64 = 0

    init(
        defaultAgent: WorkbenchAgentKind = .claude,
        maxRetries: Int = 3,
        initialNodes: [WorkbenchNodeItem] = []
    ) {
        self.defaultAgent = defaultAgent
        self.maxRetries = Self.clampedRetries(maxRetries)
        self.raceSlots = RaceFanoutConfig.defaultPresets(count: 2, nodes: initialNodes)
    }

    var trimmedGoal: String {
        goalDraft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Lightweight heuristic used by `AutopilotGoalBarView` to display the simple auto-run indicator.
    var looksSimpleGoal: Bool {
        Self.splitHeuristicClauses(trimmedGoal).count <= 1
    }

    var canSubmit: Bool {
        !trimmedGoal.isEmpty && phase != .planning
    }

    func updateMaxRetries(_ value: Int) {
        let clamped = Self.clampedRetries(value)
        maxRetries = clamped
        guard var draft = planDraft else { return }
        draft.maxRetries = clamped
        draft.approvedDigest = nil
        for index in draft.subtasks.indices {
            draft.subtasks[index].maxRetries = clamped
        }
        planDraft = draft
    }

    func updateAutoStartMulti(_ enabled: Bool) {
        autoStartMulti = enabled
        guard var draft = planDraft else { return }
        draft.autoStartMulti = enabled
        draft.approvedDigest = nil
        planDraft = draft
    }

    func setRaceSlotCount(_ count: Int, nodes: [WorkbenchNodeItem] = []) {
        let targetCount = min(max(count, RaceFanoutConfig.minSlots), RaceFanoutConfig.maxSlots)
        let presets = RaceFanoutConfig.defaultPresets(count: targetCount, nodes: nodes)
        if raceSlots.count > targetCount {
            raceSlots = Array(raceSlots.prefix(targetCount))
        } else if raceSlots.count < targetCount {
            raceSlots.append(contentsOf: presets.dropFirst(raceSlots.count))
        }
    }

    func updateRaceSlot(id: UUID, node: WorkbenchNodeItem? = nil, agentKind: WorkbenchAgentKind? = nil) {
        guard let idx = raceSlots.firstIndex(where: { $0.id == id }) else { return }
        if let node {
            raceSlots[idx].nodeID = node.id
            raceSlots[idx].nodeLabel = node.name
            raceSlots[idx].nodeTier = node.tier
        }
        if let agentKind, RaceSlotConfig.supportedAgents.contains(agentKind) {
            raceSlots[idx].agentKind = agentKind
        }
    }

    /// Submits `goalDraft` according to the active launch mode (`plan`, `run`, or `race`).
    func submitGoal(nodes: [WorkbenchNodeItem] = []) async {
        lastError = nil
        statusNotice = nil
        if mode == .race {
            _ = await launchRace()
            return
        }
        guard let draft = await generatePlan(nodes: nodes) else { return }
        let shouldAutoStart = mode == .run
            || (draft.isSimple && autoStartSimple)
            || (!draft.isSimple && (autoStartMulti || draft.autoStartMulti))
        if shouldAutoStart {
            _ = await approveAndStart()
        }
    }

    /// Generates an `AutopilotPlanDraft` via `planProvider` (when injected) or local heuristic preview.
    @discardableResult
    func generatePlan(for rawGoal: String? = nil, nodes: [WorkbenchNodeItem] = []) async -> AutopilotPlanDraft? {
        if let rawGoal {
            goalDraft = rawGoal
        }
        let goal = trimmedGoal
        guard !goal.isEmpty else {
            lastError = "请输入一句话目标后再规划。"
            return nil
        }

        generation &+= 1
        let activeGeneration = generation
        lastError = nil
        statusNotice = nil
        acceptanceReport = nil
        isEditingPlan = false
        retryBudgetUsed = 0
        retryBudgetExhausted = false
        phase = .planning

        do {
            let built: AutopilotPlanDraft
            if let planProvider {
                var provided = try await planProvider(goal, targetSelection, maxRetries)
                provided.maxRetries = Self.clampedRetries(provided.maxRetries)
                built = provided
            } else {
                built = buildHeuristicPlan(goal: goal, target: targetSelection, nodes: nodes)
            }
            guard generation == activeGeneration, !Task.isCancelled else { return nil }
            planDraft = built
            phase = .awaitingApproval
            return built
        } catch is CancellationError {
            return nil
        } catch {
            guard generation == activeGeneration else { return nil }
            lastError = error.localizedDescription
            phase = .failed(error.localizedDescription)
            return nil
        }
    }

    func updateSubtaskTitle(id: String, title: String) {
        guard var draft = planDraft,
              let idx = draft.subtasks.firstIndex(where: { $0.id == id }) else { return }
        draft.subtasks[idx].title = title
        draft.approvedDigest = nil
        planDraft = draft
    }

    func updateSubtaskAgent(id: String, agent: WorkbenchAgentKind) {
        guard var draft = planDraft,
              let idx = draft.subtasks.firstIndex(where: { $0.id == id }) else { return }
        draft.subtasks[idx].agentKind = agent
        draft.approvedDigest = nil
        planDraft = draft
    }

    func removeSubtask(id: String) {
        guard var draft = planDraft, draft.subtasks.count > 1 else { return }
        draft.subtasks.removeAll { $0.id == id }
        for index in draft.subtasks.indices {
            draft.subtasks[index].dependsOn.removeAll { $0 == id }
        }
        draft.approvedDigest = nil
        planDraft = draft
    }

    /// Computes & seals `approvedDigest` on `planDraft`, transitions to `.running`, and invokes `startRunHandler`.
    @discardableResult
    func approveAndStart() async -> Bool {
        guard var draft = planDraft else {
            lastError = "当前没有可启动的执行计划。"
            return false
        }
        guard !draft.subtasks.isEmpty else {
            lastError = "执行计划至少需要 1 个子任务。"
            return false
        }

        generation &+= 1
        let activeGeneration = generation
        lastError = nil
        isEditingPlan = false
        retryBudgetUsed = 0
        retryBudgetExhausted = false

        let digest = draft.computeDigest()
        draft.approvedDigest = digest
        let firstWave = draft.subtasks.map(\.waveIndex).min() ?? 1
        for index in draft.subtasks.indices {
            draft.subtasks[index].retryCount = 0
            draft.subtasks[index].status = draft.subtasks[index].waveIndex == firstWave ? .running : .pending
        }
        planDraft = draft
        phase = .running

        guard let startRunHandler else {
            activeRunID = "local-\(draft.id.uuidString.prefix(8).lowercased())"
            statusNotice = "已批准计划（本地预览模式）。"
            return true
        }

        do {
            let returnedRunID = try await startRunHandler(draft)
            guard generation == activeGeneration else { return false }
            activeRunID = returnedRunID ?? "run-\(draft.id.uuidString.prefix(8).lowercased())"
            statusNotice = "Autopilot 已启动（自愈上限 \(draft.maxRetries) 次）。"
            return true
        } catch is CancellationError {
            return false
        } catch {
            guard generation == activeGeneration else { return false }
            lastError = error.localizedDescription
            phase = .failed(error.localizedDescription)
            return false
        }
    }

    /// Records a bounded self-heal retry for a subtask. Returns `false` and escalates once the cap is reached.
    @discardableResult
    func recordRetry(forSubtaskID id: String) -> Bool {
        guard var draft = planDraft,
              let idx = draft.subtasks.firstIndex(where: { $0.id == id }) else { return false }
        let subtaskCap = min(draft.subtasks[idx].maxRetries, draft.maxRetries)
        if draft.subtasks[idx].retryCount >= subtaskCap || retryBudgetUsed >= draft.maxRetries {
            retryBudgetExhausted = true
            draft.subtasks[idx].status = .failed
            planDraft = draft
            let message = "子任务「\(draft.subtasks[idx].title)」已耗尽 \(draft.maxRetries) 次自愈重试上限，需人工介入。"
            lastError = message
            phase = .failed(message)
            return false
        }
        draft.subtasks[idx].retryCount += 1
        draft.subtasks[idx].status = .retrying
        retryBudgetUsed += 1
        planDraft = draft
        return true
    }

    /// Displays the unified acceptance report after running defensive secret redaction.
    func presentAcceptanceReport(_ report: AutopilotAcceptanceReport) {
        acceptanceReport = report.redacted()
        isEditingPlan = false
        lastError = nil
        phase = .completed
    }

    func cancelRun() async {
        generation &+= 1
        let runID = activeRunID
        activeRunID = nil
        isEditingPlan = false
        if var draft = planDraft {
            for index in draft.subtasks.indices {
                let status = draft.subtasks[index].status
                if status == .pending || status == .running || status == .retrying || status == .waitingApproval {
                    draft.subtasks[index].status = .cancelled
                }
            }
            planDraft = draft
        }
        phase = .cancelled
        statusNotice = "已取消当前 Autopilot 运行。"
        if let cancelRunHandler {
            await cancelRunHandler(runID)
        }
    }

    func reset() {
        generation &+= 1
        goalDraft = ""
        planDraft = nil
        isEditingPlan = false
        acceptanceReport = nil
        retryBudgetUsed = 0
        retryBudgetExhausted = false
        activeRunID = nil
        isMergingOrOpeningPR = false
        lastError = nil
        statusNotice = nil
        phase = .idle
    }

    /// Validates a 2-4 pane Race fan-out configuration and invokes `launchRaceHandler` if valid.
    @discardableResult
    func launchRace(config overrideConfig: RaceFanoutConfig? = nil) async -> Bool {
        let config = overrideConfig ?? RaceFanoutConfig(
            goal: goalDraft,
            slots: raceSlots,
            broadcastInputEnabled: raceBroadcastEnabled
        )
        do {
            try config.validate()
        } catch {
            lastError = error.localizedDescription
            return false
        }

        lastError = nil
        statusNotice = nil
        let sanitized = RaceFanoutConfig(
            goal: config.normalizedGoal,
            slots: config.slots,
            broadcastInputEnabled: config.broadcastInputEnabled
        )
        guard let launchRaceHandler else {
            statusNotice = "已就绪 \(sanitized.slots.count) 窗格同题竞赛。"
            return true
        }
        do {
            try await launchRaceHandler(sanitized)
            statusNotice = "已启动 \(sanitized.slots.count) 窗格同题竞赛。"
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    func openDiff() {
        guard let acceptanceReport else { return }
        openDiffHandler?(acceptanceReport)
    }

    func drillTerminal(sessionID: UUID? = nil) {
        let targetSessionID = sessionID ?? acceptanceReport?.primarySessionID
        drillTerminalHandler?(targetSessionID, acceptanceReport)
    }

    @discardableResult
    func mergeOrCreatePR() async -> Bool {
        guard let acceptanceReport, !isMergingOrOpeningPR else { return false }
        isMergingOrOpeningPR = true
        defer { isMergingOrOpeningPR = false }
        lastError = nil
        do {
            try await mergeOrPRHandler?(acceptanceReport)
            statusNotice = "已触发合并 / 开 PR 流程。"
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    // MARK: - Heuristic Planner

    private func buildHeuristicPlan(goal: String, target: AutopilotTargetSelection, nodes: [WorkbenchNodeItem]) -> AutopilotPlanDraft {
        let clauses = Self.splitHeuristicClauses(goal)
        let primary = resolvedPrimaryNode(for: target, nodes: nodes)
        let isAuto = target == .auto
        let agent = RaceSlotConfig.supportedAgents.contains(defaultAgent) ? defaultAgent : .claude

        if clauses.count <= 1 {
            let item = AutopilotSubtaskItem(
                id: "st-1", title: goal, waveIndex: 1, isParallel: false,
                targetNodeLabel: primary.name, targetNodeTier: primary.tier, agentKind: agent, maxRetries: maxRetries
            )
            return AutopilotPlanDraft(
                goal: goal, subtasks: [item], targetNodeLabel: primary.name,
                targetNodeTier: isAuto ? nil : primary.tier, isAutoNode: isAuto,
                autoStartMulti: autoStartMulti, maxRetries: maxRetries
            )
        }

        let online = isAuto ? nodes.filter(\.isOnline).map { ($0.name, $0.tier) } : [(primary.name, primary.tier)]
        let pool = online.isEmpty ? [("This Mac", WorkbenchNodeTier.local)] : online
        let wave1Clauses = Array(clauses.prefix(3))
        var subtasks = wave1Clauses.enumerated().map { idx, clause in
            let slot = pool[idx % pool.count]
            return AutopilotSubtaskItem(
                id: "st-\(idx + 1)", title: clause, waveIndex: 1, isParallel: wave1Clauses.count > 1,
                targetNodeLabel: slot.0, targetNodeTier: slot.1, agentKind: agent, maxRetries: maxRetries
            )
        }
        let followUpTitle = clauses.count > 3
            ? clauses.dropFirst(3).joined(separator: "；")
            : "汇总上游摘要并运行验证测试"
        subtasks.append(AutopilotSubtaskItem(
            id: "st-\(subtasks.count + 1)", title: followUpTitle, waveIndex: 2, isParallel: false,
            dependsOn: subtasks.map(\.id), targetNodeLabel: primary.name, targetNodeTier: primary.tier,
            agentKind: agent, maxRetries: maxRetries
        ))
        return AutopilotPlanDraft(
            goal: goal, subtasks: subtasks,
            targetNodeLabel: isAuto ? "auto (\(primary.name))" : primary.name,
            targetNodeTier: isAuto ? nil : primary.tier, isAutoNode: isAuto,
            autoStartMulti: autoStartMulti, maxRetries: maxRetries
        )
    }

    private func resolvedPrimaryNode(for target: AutopilotTargetSelection, nodes: [WorkbenchNodeItem]) -> (name: String, tier: WorkbenchNodeTier) {
        if case let .node(_, name, tier) = target { return (name, tier) }
        if let preferred = nodes.first(where: { $0.isOnline && $0.isLocal }) ?? nodes.first(where: \.isOnline) {
            return (preferred.name, preferred.tier)
        }
        return ("This Mac", .local)
    }

    static func splitHeuristicClauses(_ rawGoal: String) -> [String] {
        let trimmed = rawGoal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let separators = [
            "\n", "；", ";", "->", "→", " + ", "，然后", ", then ", " and then ",
            "并且", "同时", "然后", "接着", "以及", " and "
        ]
        var normalized = trimmed
        for token in separators {
            normalized = normalized.replacingOccurrences(of: token, with: "\u{001F}", options: [.caseInsensitive])
        }
        let trimSet = CharacterSet.whitespacesAndNewlines.union(.init(charactersIn: "，,。.") )
        let parts = normalized.split(separator: "\u{001F}")
            .map { $0.trimmingCharacters(in: trimSet) }
            .filter { $0.count >= 2 }
        return parts.isEmpty ? [trimmed] : parts
    }

    private static func clampedRetries(_ value: Int) -> Int {
        min(max(value, AutopilotPlanDraft.retryRange.lowerBound), AutopilotPlanDraft.retryRange.upperBound)
    }
}
