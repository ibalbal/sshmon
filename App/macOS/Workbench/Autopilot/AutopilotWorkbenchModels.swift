import CryptoKit
import Foundation
import SSHMonCore

/// Target execution placement selector matching CLI `--on <node|auto>`.
enum AutopilotTargetSelection: Equatable, Hashable, Sendable {
    case auto
    case node(id: UUID, name: String, tier: WorkbenchNodeTier)

    var cliArgument: String {
        switch self {
        case .auto: return "auto"
        case let .node(_, name, _): return name
        }
    }

    var pillLabel: String {
        switch self {
        case .auto: return "--on auto"
        case let .node(_, name, _): return "--on \(name)"
        }
    }

    var displayLabel: String {
        switch self {
        case .auto: return "自动选点 (auto)"
        case let .node(_, name, _): return name
        }
    }

    var tier: WorkbenchNodeTier? {
        switch self {
        case .auto: return nil
        case let .node(_, _, tier): return tier
        }
    }

    var symbolName: String {
        switch self {
        case .auto: return "wand.and.stars"
        case let .node(_, _, tier): return tier.symbolName
        }
    }
}

/// Top-level launch mode shown as a compact pill in `AutopilotGoalBarView`.
enum AutopilotLaunchMode: String, CaseIterable, Identifiable, Equatable, Sendable {
    case plan
    case run
    case race

    var id: String { rawValue }

    var title: String {
        switch self {
        case .plan: return "规划"
        case .run: return "运行"
        case .race: return "竞赛 2-4"
        }
    }

    var symbolName: String {
        switch self {
        case .plan: return "list.bullet.indent"
        case .run: return "play.fill"
        case .race: return "flag.2.crossed"
        }
    }
}

/// Lifecycle status of a single `Autopilot Lite` subtask inside an execution wave.
enum AutopilotSubtaskStatus: String, CaseIterable, Equatable, Sendable {
    case pending
    case running
    case retrying
    case waitingApproval
    case passed
    case failed
    case cancelled

    var label: String {
        switch self {
        case .pending: return "待执行"
        case .running: return "运行中"
        case .retrying: return "自愈重试"
        case .waitingApproval: return "待审批"
        case .passed: return "已通过"
        case .failed: return "失败"
        case .cancelled: return "已取消"
        }
    }

    var symbolName: String {
        switch self {
        case .pending: return "circle"
        case .running: return "bolt.circle.fill"
        case .retrying: return "arrow.trianglehead.2.clockwise.rotate.90.circle.fill"
        case .waitingApproval: return "hand.raised.circle.fill"
        case .passed: return "checkmark.circle.fill"
        case .failed: return "xmark.circle.fill"
        case .cancelled: return "minus.circle"
        }
    }
}

/// One planned or running subtask in an `AutopilotPlanDraft`.
struct AutopilotSubtaskItem: Identifiable, Equatable, Sendable {
    let id: String
    var title: String
    var waveIndex: Int
    var isParallel: Bool
    var dependsOn: [String]
    var targetNodeLabel: String
    var targetNodeTier: WorkbenchNodeTier
    var agentKind: WorkbenchAgentKind
    var status: AutopilotSubtaskStatus
    var retryCount: Int
    var maxRetries: Int
    var sessionID: TerminalTabID?
    var summary: String?

    init(
        id: String,
        title: String,
        waveIndex: Int,
        isParallel: Bool,
        dependsOn: [String] = [],
        targetNodeLabel: String,
        targetNodeTier: WorkbenchNodeTier = .local,
        agentKind: WorkbenchAgentKind = .claude,
        status: AutopilotSubtaskStatus = .pending,
        retryCount: Int = 0,
        maxRetries: Int = 3,
        sessionID: TerminalTabID? = nil,
        summary: String? = nil
    ) {
        self.id = id
        self.title = title
        self.waveIndex = max(1, waveIndex)
        self.isParallel = isParallel
        self.dependsOn = dependsOn
        self.targetNodeLabel = targetNodeLabel
        self.targetNodeTier = targetNodeTier
        self.agentKind = agentKind
        self.status = status
        self.retryCount = max(0, retryCount)
        self.maxRetries = max(0, maxRetries)
        self.sessionID = sessionID
        self.summary = summary
    }
}

/// Grouped execution wave derived from `AutopilotPlanDraft.subtasks`.
struct AutopilotExecutionWave: Identifiable, Equatable, Sendable {
    let waveIndex: Int
    let isParallel: Bool
    let items: [AutopilotSubtaskItem]

    var id: Int { waveIndex }
}

/// Compact `Autopilot Lite` plan draft (simple single-step vs multi-subtask wave plan).
struct AutopilotPlanDraft: Identifiable, Equatable, Sendable {
    static let retryRange = 0...5

    let id: UUID
    var goal: String
    var subtasks: [AutopilotSubtaskItem]
    var targetNodeLabel: String
    var targetNodeTier: WorkbenchNodeTier?
    var isAutoNode: Bool
    var autoStartMulti: Bool
    var maxRetries: Int
    var approvedDigest: String?

    init(
        id: UUID = UUID(),
        goal: String,
        subtasks: [AutopilotSubtaskItem],
        targetNodeLabel: String,
        targetNodeTier: WorkbenchNodeTier? = nil,
        isAutoNode: Bool = false,
        autoStartMulti: Bool = false,
        maxRetries: Int = 3,
        approvedDigest: String? = nil
    ) {
        self.id = id
        self.goal = goal
        self.subtasks = subtasks
        self.targetNodeLabel = targetNodeLabel
        self.targetNodeTier = targetNodeTier
        self.isAutoNode = isAutoNode
        self.autoStartMulti = autoStartMulti
        self.maxRetries = min(max(maxRetries, Self.retryRange.lowerBound), Self.retryRange.upperBound)
        self.approvedDigest = approvedDigest
    }

    var isSimple: Bool { subtasks.count <= 1 }
    var isMultiWave: Bool { !isSimple }

    var waves: [AutopilotExecutionWave] {
        let grouped = Dictionary(grouping: subtasks, by: \.waveIndex)
        return grouped.keys.sorted().map { wave in
            let items = grouped[wave] ?? []
            let parallel = items.count > 1 && items.contains(where: \.isParallel)
            return AutopilotExecutionWave(waveIndex: wave, isParallel: parallel, items: items)
        }
    }

    /// Deterministic, length-prefixed SHA-256 fingerprint over every execution-relevant field
    /// so delimiter injection cannot collide and any plan/subtask edit invalidates prior approval.
    func computeDigest() -> String {
        var canonical = ""
        func appendField(_ value: String) {
            canonical += "\(value.utf8.count):\(value);"
        }
        appendField("v2")
        appendField(goal)
        appendField(targetNodeLabel)
        appendField(targetNodeTier?.rawValue ?? "")
        appendField(isAutoNode ? "1" : "0")
        appendField(autoStartMulti ? "1" : "0")
        appendField(String(maxRetries))
        appendField(String(subtasks.count))
        for item in subtasks {
            appendField(item.id)
            appendField(String(item.waveIndex))
            appendField(item.isParallel ? "1" : "0")
            appendField(item.targetNodeLabel)
            appendField(item.targetNodeTier.rawValue)
            appendField(item.agentKind.rawValue)
            appendField(String(item.maxRetries))
            let sortedDeps = item.dependsOn.sorted()
            appendField(String(sortedDeps.count))
            for dep in sortedDeps { appendField(dep) }
            appendField(item.title)
        }
        let digest = SHA256.hash(data: Data(canonical.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    var isApprovalDigestCurrent: Bool {
        guard let approvedDigest, !approvedDigest.isEmpty else { return false }
        return approvedDigest == computeDigest()
    }
}

enum AutopilotTestStatus: String, Equatable, Sendable {
    case passed
    case failed
    case skipped
    case running

    var label: String {
        switch self {
        case .passed: return "单测通过"
        case .failed: return "单测失败"
        case .skipped: return "未运行测试"
        case .running: return "测试运行中"
        }
    }

    var symbolName: String {
        switch self {
        case .passed: return "checkmark.seal.fill"
        case .failed: return "xmark.octagon.fill"
        case .skipped: return "minus.circle"
        case .running: return "hourglass"
        }
    }
}

struct AutopilotDiffSummary: Equatable, Sendable {
    let filesChanged: Int
    let additions: Int
    let deletions: Int

    var formattedStat: String { "+\(max(0, additions))/-\(max(0, deletions))" }
}

struct AutopilotChangedFile: Identifiable, Equatable, Sendable {
    let path: String
    let additions: Int
    let deletions: Int

    var id: String { path }
}

/// Unified post-run acceptance summary card model (strictly zero raw secrets).
struct AutopilotAcceptanceReport: Identifiable, Equatable, Sendable {
    let id: UUID
    let runID: String
    let goal: String
    let conclusion: String
    let passedCount: Int
    let totalCount: Int
    let selfHealRetries: Int
    let maxRetries: Int
    let testStatus: AutopilotTestStatus
    let diffSummary: AutopilotDiffSummary
    let autoApprovedCount: Int
    let escalatedCount: Int
    let changedFiles: [AutopilotChangedFile]
    let keyDecisions: [String]
    let primarySessionID: TerminalTabID?
    let completedAt: Date

    init(
        id: UUID = UUID(),
        runID: String = UUID().uuidString.lowercased(),
        goal: String,
        conclusion: String = "",
        passedCount: Int,
        totalCount: Int,
        selfHealRetries: Int = 0,
        maxRetries: Int = 3,
        testStatus: AutopilotTestStatus,
        diffSummary: AutopilotDiffSummary,
        autoApprovedCount: Int = 0,
        escalatedCount: Int = 0,
        changedFiles: [AutopilotChangedFile] = [],
        keyDecisions: [String] = [],
        primarySessionID: TerminalTabID? = nil,
        completedAt: Date = Date()
    ) {
        self.id = id
        self.runID = runID
        self.goal = goal
        self.conclusion = conclusion.isEmpty
            ? "已完成 \(passedCount)/\(max(passedCount, totalCount)) 个子任务。"
            : conclusion
        self.passedCount = max(0, passedCount)
        self.totalCount = max(0, totalCount)
        self.selfHealRetries = max(0, selfHealRetries)
        self.maxRetries = max(0, maxRetries)
        self.testStatus = testStatus
        self.diffSummary = diffSummary
        self.autoApprovedCount = max(0, autoApprovedCount)
        self.escalatedCount = max(0, escalatedCount)
        self.changedFiles = changedFiles
        self.keyDecisions = keyDecisions
        self.primarySessionID = primarySessionID
        self.completedAt = completedAt
    }

    var allPassed: Bool {
        totalCount > 0 && passedCount >= totalCount && testStatus != .failed
    }

    func redacted() -> AutopilotAcceptanceReport {
        AutopilotAcceptanceReport(
            id: id,
            runID: runID,
            goal: Self.redactSecrets(goal),
            conclusion: Self.redactSecrets(conclusion),
            passedCount: passedCount,
            totalCount: totalCount,
            selfHealRetries: selfHealRetries,
            maxRetries: maxRetries,
            testStatus: testStatus,
            diffSummary: diffSummary,
            autoApprovedCount: autoApprovedCount,
            escalatedCount: escalatedCount,
            changedFiles: changedFiles,
            keyDecisions: keyDecisions.map(Self.redactSecrets),
            primarySessionID: primarySessionID,
            completedAt: completedAt
        )
    }

    /// Defensive client-side scrubber guaranteeing common secret tokens & PEM keys never render verbatim.
    static func redactSecrets(_ input: String) -> String {
        AutopilotSecretRedactor.redact(input)
    }
}

/// One pane participant in a 2-4 pane same-prompt broadcast competition.
struct RaceSlotConfig: Identifiable, Equatable, Sendable {
    static let supportedAgents: [WorkbenchAgentKind] = [.claude, .codex, .gemini, .agy, .opencode]

    let id: UUID
    var nodeID: UUID
    var nodeLabel: String
    var nodeTier: WorkbenchNodeTier
    var agentKind: WorkbenchAgentKind

    init(
        id: UUID = UUID(),
        nodeID: UUID = WorkbenchNodeItem.localMacNodeID,
        nodeLabel: String = "This Mac",
        nodeTier: WorkbenchNodeTier = .local,
        agentKind: WorkbenchAgentKind = .claude
    ) {
        self.id = id
        self.nodeID = nodeID
        self.nodeLabel = nodeLabel
        self.nodeTier = nodeTier
        self.agentKind = agentKind
    }
}

/// Configuration for a 2-4 pane same-prompt Race fan-out mixing `This Mac` + remote nodes + 5 Tier-1 CLIs.
struct RaceFanoutConfig: Equatable, Sendable {
    static let minSlots = 2
    static let maxSlots = 4

    enum ValidationError: LocalizedError, Equatable, Sendable {
        case emptyGoal
        case tooFewSlots(Int)
        case tooManySlots(Int)
        case unsupportedAgent(WorkbenchAgentKind)

        var errorDescription: String? {
            switch self {
            case .emptyGoal:
                return "请输入竞赛目标 Prompt 后再启动。"
            case let .tooFewSlots(count):
                return "同题竞赛至少需要 \(RaceFanoutConfig.minSlots) 个窗格（当前 \(count) 个）。"
            case let .tooManySlots(count):
                return "同题竞赛最多支持 \(RaceFanoutConfig.maxSlots) 个窗格（当前 \(count) 个）。"
            case let .unsupportedAgent(kind):
                return "不支持的竞赛 Agent 类型：\(kind.displayName)。"
            }
        }
    }

    var goal: String
    var slots: [RaceSlotConfig]
    var broadcastInputEnabled: Bool

    init(goal: String, slots: [RaceSlotConfig], broadcastInputEnabled: Bool = true) {
        self.goal = goal
        self.slots = slots
        self.broadcastInputEnabled = broadcastInputEnabled
    }

    var normalizedGoal: String {
        goal.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func validate() throws {
        guard !normalizedGoal.isEmpty else { throw ValidationError.emptyGoal }
        if slots.count < Self.minSlots { throw ValidationError.tooFewSlots(slots.count) }
        if slots.count > Self.maxSlots { throw ValidationError.tooManySlots(slots.count) }
        for slot in slots where !RaceSlotConfig.supportedAgents.contains(slot.agentKind) {
            throw ValidationError.unsupportedAgent(slot.agentKind)
        }
    }

    static func defaultPresets(count: Int = 2, nodes: [WorkbenchNodeItem] = []) -> [RaceSlotConfig] {
        let clamped = min(max(count, minSlots), maxSlots)
        let pool: [(UUID, String, WorkbenchNodeTier)] = nodes.isEmpty
            ? [(WorkbenchNodeItem.localMacNodeID, "This Mac", .local)]
            : nodes.map { ($0.id, $0.name, $0.tier) }
        let agents = RaceSlotConfig.supportedAgents
        return (0..<clamped).map { index in
            let target = pool[index % pool.count]
            return RaceSlotConfig(
                nodeID: target.0,
                nodeLabel: target.1,
                nodeTier: target.2,
                agentKind: agents[index % agents.count]
            )
        }
    }
}

enum AutopilotRunPhase: Equatable, Sendable {
    case idle
    case planning
    case awaitingApproval
    case running
    case completed
    case failed(String)
    case cancelled
}

// P4-00: Autopilot and Worktree use these configuration categories as task
// metadata. They do not describe an observed connection or classify LANs.
extension WorkbenchNodeItem {
    var tier: WorkbenchNodeTier {
        if isLocal { return .local }
        return isMeshNode || isPeerDirect ? .tier3Mesh : .tier1SSH
    }
}
