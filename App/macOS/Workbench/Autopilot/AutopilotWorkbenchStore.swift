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
    private(set) var isStartingRun = false
    private(set) var isLaunchingRace = false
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
    @ObservationIgnored private var inFlightPlanTask: Task<AutopilotPlanDraft, Error>?
    @ObservationIgnored private var inFlightStartTask: Task<String?, Error>?
    @ObservationIgnored private var inFlightRaceTask: Task<Void, Error>?
    @ObservationIgnored private var inFlightMergeTask: Task<Void, Error>?

    init(
        defaultAgent: WorkbenchAgentKind = .claude,
        maxRetries: Int = 3,
        initialNodes: [WorkbenchNodeItem] = []
    ) {
        self.defaultAgent = defaultAgent
        self.maxRetries = Self.clampedRetries(maxRetries)
        self.raceSlots = RaceFanoutConfig.defaultPresets(count: 2, nodes: initialNodes)
    }

    var trimmedGoal: String { goalDraft.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Lightweight heuristic used by `AutopilotGoalBarView` to display the simple auto-run indicator.
    var looksSimpleGoal: Bool { Self.splitHeuristicClauses(trimmedGoal).count <= 1 }

    var isPlanLocked: Bool { phase == .running || isStartingRun }

    var canSubmit: Bool {
        guard !trimmedGoal.isEmpty, phase != .planning, !isStartingRun, !isLaunchingRace else { return false }
        return mode == .race || phase != .running
    }

    func updateMaxRetries(_ value: Int) {
        guard !isPlanLocked else { return }
        let clamped = Self.clampedRetries(value)
        maxRetries = clamped
        guard var draft = planDraft else { return }
        draft.maxRetries = clamped
        draft.approvedDigest = nil
        for index in draft.subtasks.indices { draft.subtasks[index].maxRetries = clamped }
        planDraft = draft
    }

    func updateAutoStartMulti(_ enabled: Bool) {
        guard !isPlanLocked else { return }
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
        guard canSubmit else { return }
        lastError = nil
        statusNotice = nil
        if mode == .race {
            _ = await launchRace()
            return
        }
        guard let draft = await generatePlan(nodes: nodes) else { return }
        // Only honor the user's `store.autoStartMulti` preference so a provider cannot hijack auto-start.
        let shouldAutoStart = mode == .run
            || (draft.isSimple && autoStartSimple)
            || (!draft.isSimple && autoStartMulti)
        if shouldAutoStart {
            _ = await approveAndStart()
        }
    }

    /// Generates an `AutopilotPlanDraft` via `planProvider` (when injected) or local heuristic preview.
    @discardableResult
    func generatePlan(for rawGoal: String? = nil, nodes: [WorkbenchNodeItem] = []) async -> AutopilotPlanDraft? {
        guard !isPlanLocked else {
            lastError = "当前运行尚未结束，请先取消后再重新规划。"
            return nil
        }
        if let rawGoal { goalDraft = rawGoal }
        let goal = trimmedGoal
        guard !goal.isEmpty else {
            lastError = "请输入一句话目标后再规划。"
            return nil
        }

        inFlightPlanTask?.cancel()
        inFlightPlanTask = nil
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
            if let provider = planProvider {
                let target = targetSelection
                let retries = maxRetries
                let task = Task { @MainActor in try await provider(goal, target, retries) }
                inFlightPlanTask = task
                defer { if generation == activeGeneration { inFlightPlanTask = nil } }
                built = Self.sanitizeProviderDraft(try await task.value)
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
        guard !isPlanLocked, var draft = planDraft,
              let idx = draft.subtasks.firstIndex(where: { $0.id == id }) else { return }
        draft.subtasks[idx].title = title
        draft.approvedDigest = nil
        planDraft = draft
    }

    func updateSubtaskAgent(id: String, agent: WorkbenchAgentKind) {
        guard !isPlanLocked, RaceSlotConfig.supportedAgents.contains(agent),
              var draft = planDraft,
              let idx = draft.subtasks.firstIndex(where: { $0.id == id }) else { return }
        draft.subtasks[idx].agentKind = agent
        draft.approvedDigest = nil
        planDraft = draft
    }

    func removeSubtask(id: String) {
        guard !isPlanLocked, var draft = planDraft, draft.subtasks.count > 1 else { return }
        draft.subtasks.removeAll { $0.id == id }
        for index in draft.subtasks.indices { draft.subtasks[index].dependsOn.removeAll { $0 == id } }
        draft.approvedDigest = nil
        planDraft = draft
    }

    /// Computes & seals `approvedDigest` on `planDraft`, transitions to `.running`, and invokes `startRunHandler`.
    @discardableResult
    func approveAndStart() async -> Bool {
        guard !isPlanLocked else { return false }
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
        isStartingRun = true
        lastError = nil
        isEditingPlan = false
        retryBudgetUsed = 0
        retryBudgetExhausted = false

        draft.approvedDigest = draft.computeDigest()
        let firstWave = draft.subtasks.map(\.waveIndex).min() ?? 1
        for index in draft.subtasks.indices {
            draft.subtasks[index].retryCount = 0
            draft.subtasks[index].status = draft.subtasks[index].waveIndex == firstWave ? .running : .pending
        }
        planDraft = draft
        phase = .running

        guard let handler = startRunHandler else {
            isStartingRun = false
            activeRunID = "local-\(draft.id.uuidString.prefix(8).lowercased())"
            statusNotice = "已批准计划（本地预览模式）。"
            return true
        }

        let approvedDraft = draft
        let task = Task { @MainActor in try await handler(approvedDraft) }
        inFlightStartTask = task
        defer {
            if generation == activeGeneration {
                inFlightStartTask = nil
                isStartingRun = false
            }
        }

        do {
            let returnedRunID = try await task.value
            guard generation == activeGeneration, !Task.isCancelled else {
                // Prevent orphaned backend runs when cancelRun()/reset() ran while startRunHandler was suspended.
                if let returnedRunID, !returnedRunID.isEmpty {
                    await cancelRunHandler?(returnedRunID)
                }
                return false
            }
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

    /// Records a bounded self-heal retry for a subtask while running. Returns `false` once the cap is reached.
    @discardableResult
    func recordRetry(forSubtaskID id: String) -> Bool {
        guard phase == .running, var draft = planDraft,
              let idx = draft.subtasks.firstIndex(where: { $0.id == id }) else { return false }
        let subtaskCap = min(draft.subtasks[idx].maxRetries, draft.maxRetries)
        let subtaskExhausted = draft.subtasks[idx].retryCount >= subtaskCap
        let budgetExhausted = retryBudgetUsed >= draft.maxRetries
        if subtaskExhausted || budgetExhausted {
            retryBudgetExhausted = true
            draft.subtasks[idx].status = .failed
            planDraft = draft
            let reportedCap = subtaskExhausted ? subtaskCap : draft.maxRetries
            let message = "子任务「\(draft.subtasks[idx].title)」已耗尽 \(reportedCap) 次自愈重试上限，需人工介入。"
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
        cancelInFlightTasks()
        let runID = activeRunID
        activeRunID = nil
        isStartingRun = false
        isLaunchingRace = false
        isMergingOrOpeningPR = false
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
        cancelInFlightTasks()
        goalDraft = ""
        planDraft = nil
        isEditingPlan = false
        acceptanceReport = nil
        retryBudgetUsed = 0
        retryBudgetExhausted = false
        activeRunID = nil
        isStartingRun = false
        isLaunchingRace = false
        isMergingOrOpeningPR = false
        lastError = nil
        statusNotice = nil
        phase = .idle
    }

    /// Validates a 2-4 pane Race fan-out configuration and invokes `launchRaceHandler` if valid.
    @discardableResult
    func launchRace(config overrideConfig: RaceFanoutConfig? = nil) async -> Bool {
        guard !isLaunchingRace else { return false }
        let config = overrideConfig ?? RaceFanoutConfig(
            goal: goalDraft, slots: raceSlots, broadcastInputEnabled: raceBroadcastEnabled
        )
        do { try config.validate() } catch {
            lastError = error.localizedDescription
            return false
        }

        lastError = nil
        statusNotice = nil
        let sanitized = RaceFanoutConfig(
            goal: config.normalizedGoal, slots: config.slots, broadcastInputEnabled: config.broadcastInputEnabled
        )
        guard let handler = launchRaceHandler else {
            statusNotice = "已就绪 \(sanitized.slots.count) 窗格同题竞赛。"
            return true
        }

        let activeGeneration = generation
        isLaunchingRace = true
        let task = Task { @MainActor in try await handler(sanitized) }
        inFlightRaceTask = task
        defer {
            if generation == activeGeneration {
                inFlightRaceTask = nil
                isLaunchingRace = false
            }
        }

        do {
            try await task.value
            guard generation == activeGeneration, !Task.isCancelled else { return false }
            statusNotice = "已启动 \(sanitized.slots.count) 窗格同题竞赛。"
            return true
        } catch is CancellationError {
            return false
        } catch {
            guard generation == activeGeneration else { return false }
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
        guard let report = acceptanceReport, !isMergingOrOpeningPR else { return false }
        let activeGeneration = generation
        isMergingOrOpeningPR = true
        lastError = nil
        guard let handler = mergeOrPRHandler else {
            isMergingOrOpeningPR = false
            statusNotice = "已触发合并 / 开 PR 流程。"
            return true
        }
        let task = Task { @MainActor in try await handler(report) }
        inFlightMergeTask = task
        defer {
            if generation == activeGeneration {
                inFlightMergeTask = nil
                isMergingOrOpeningPR = false
            }
        }
        do {
            try await task.value
            guard generation == activeGeneration, !Task.isCancelled else { return false }
            statusNotice = "已触发合并 / 开 PR 流程。"
            return true
        } catch is CancellationError {
            return false
        } catch {
            guard generation == activeGeneration else { return false }
            lastError = error.localizedDescription
            return false
        }
    }

    // MARK: - Helpers & Heuristic Planner

    private func cancelInFlightTasks() {
        inFlightPlanTask?.cancel(); inFlightPlanTask = nil
        inFlightStartTask?.cancel(); inFlightStartTask = nil
        inFlightRaceTask?.cancel(); inFlightRaceTask = nil
        inFlightMergeTask?.cancel(); inFlightMergeTask = nil
    }

    private static func sanitizeProviderDraft(_ raw: AutopilotPlanDraft) -> AutopilotPlanDraft {
        var draft = raw
        draft.approvedDigest = nil
        draft.maxRetries = clampedRetries(draft.maxRetries)
        for index in draft.subtasks.indices {
            draft.subtasks[index].maxRetries = min(clampedRetries(draft.subtasks[index].maxRetries), draft.maxRetries)
        }
        return draft
    }

    private static func clampedRetries(_ value: Int) -> Int {
        min(max(value, AutopilotPlanDraft.retryRange.lowerBound), AutopilotPlanDraft.retryRange.upperBound)
    }
}
