#if os(macOS)
import Foundation
import SSHMonCore

// MARK: - Node Dispatch Scoring (`/v1/nodes/score`)

public struct M4ScoreNodesRequest: Codable, Equatable, Sendable {
    public var requireGpu: Bool?
    public var candidates: [NodeScoreInput]

    public init(requireGpu: Bool? = nil, candidates: [NodeScoreInput]) {
        self.requireGpu = requireGpu
        self.candidates = candidates
    }
}

public struct M4ScoreNodesResponse: Codable, Equatable, Sendable {
    public var requireGpu: Bool
    public var ranked: [NodeScoreResult]

    public init(requireGpu: Bool = false, ranked: [NodeScoreResult] = []) {
        self.requireGpu = requireGpu
        self.ranked = ranked
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        requireGpu = try c.decodeIfPresent(Bool.self, forKey: .requireGpu) ?? false
        ranked = try c.decodeIfPresent([NodeScoreResult].self, forKey: .ranked) ?? []
    }
}

// MARK: - DAG Runs & Dispatch (`/v1/runs*`)

public struct M4ListRunsResponse: Codable, Equatable, Sendable {
    public var runs: [DAGRunRecord]

    public init(runs: [DAGRunRecord] = []) { self.runs = runs }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        runs = try c.decodeIfPresent([DAGRunRecord].self, forKey: .runs) ?? []
    }
}

public struct M4CreateRunRequest: Codable, Equatable, Sendable {
    public var id: String?
    public var goal: String
    public var strategy: DAGRunStrategy
    public var preferredNode: String?
    public var requireGpu: Bool?
    public var maxRetries: Int?
    public var maxRunMinutes: Int?
    public var nodes: [DAGNodeSpec]
    public var lineage: [WorktreeLineageEntry]?

    public init(
        id: String? = nil, goal: String, strategy: DAGRunStrategy = .dag,
        preferredNode: String? = nil, requireGpu: Bool? = nil,
        maxRetries: Int? = nil, maxRunMinutes: Int? = nil,
        nodes: [DAGNodeSpec], lineage: [WorktreeLineageEntry]? = nil
    ) {
        self.id = id; self.goal = goal; self.strategy = strategy
        self.preferredNode = preferredNode; self.requireGpu = requireGpu
        self.maxRetries = maxRetries; self.maxRunMinutes = maxRunMinutes
        self.nodes = nodes; self.lineage = lineage
    }
}

public struct M4RunResponse: Codable, Equatable, Sendable {
    public var run: DAGRunRecord
    public init(run: DAGRunRecord) { self.run = run }
}

public struct M4CancelRunRequest: Codable, Equatable, Sendable {
    public var runId: String
    public init(runId: String) { self.runId = runId }
}

public struct M4DispatchNodeRequest: Codable, Equatable, Sendable {
    public var runId: String
    public var nodeId: String?
    public var targetNode: String?
    public var agentKind: String?
    public var dependsOn: [String]?
    public var prompt: String?
    public var parentWorkspaceId: String?
    public var workspaceId: String?

    public init(
        runId: String, nodeId: String? = nil, targetNode: String? = nil,
        agentKind: String? = nil, dependsOn: [String]? = nil, prompt: String? = nil,
        parentWorkspaceId: String? = nil, workspaceId: String? = nil
    ) {
        self.runId = runId; self.nodeId = nodeId; self.targetNode = targetNode
        self.agentKind = agentKind; self.dependsOn = dependsOn; self.prompt = prompt
        self.parentWorkspaceId = parentWorkspaceId; self.workspaceId = workspaceId
    }
}

public struct M4CompleteDispatchedNodeRequest: Codable, Equatable, Sendable {
    public var runId: String
    public var nodeId: String
    public var status: DAGNodeStatus
    public var summary: String?
    public var diffStat: String?
    public var filesChanged: [String]?
    public var error: String?

    public init(
        runId: String, nodeId: String, status: DAGNodeStatus,
        summary: String? = nil, diffStat: String? = nil,
        filesChanged: [String]? = nil, error: String? = nil
    ) {
        self.runId = runId; self.nodeId = nodeId; self.status = status
        self.summary = summary; self.diffStat = diffStat
        self.filesChanged = filesChanged; self.error = error
    }
}

public struct M4DispatchNodeResponse: Codable, Equatable, Sendable {
    public var run: DAGRunRecord
    public var node: DAGNodeRecord
    public init(run: DAGRunRecord, node: DAGNodeRecord) { self.run = run; self.node = node }
}

// MARK: - Decision Gates (`/v1/gates/*`)

public struct M4AskDecisionGateRequest: Codable, Equatable, Sendable {
    public var id: String?
    public var runId: String
    public var nodeId: String?
    public var question: String
    public var contextRedacted: String?
    public var options: [String]?
    public var timeoutSec: Int64?

    public init(
        id: String? = nil, runId: String, nodeId: String? = nil, question: String,
        contextRedacted: String? = nil, options: [String]? = nil, timeoutSec: Int64? = nil
    ) {
        self.id = id; self.runId = runId; self.nodeId = nodeId; self.question = question
        self.contextRedacted = contextRedacted; self.options = options; self.timeoutSec = timeoutSec
    }
}

public struct M4ResolveDecisionGateRequest: Codable, Equatable, Sendable {
    public var gateId: String
    public var allow: Bool
    public var selectedOption: String?
    public var reason: String?
    public var actorDeviceId: String?
    public var decidedAtUnixMs: Int64?
    public var decisionSignature: String?

    public init(
        gateId: String, allow: Bool, selectedOption: String? = nil,
        reason: String? = nil, actorDeviceId: String? = nil,
        decidedAtUnixMs: Int64? = nil, decisionSignature: String? = nil
    ) {
        self.gateId = gateId; self.allow = allow; self.selectedOption = selectedOption
        self.reason = reason; self.actorDeviceId = actorDeviceId
        self.decidedAtUnixMs = decidedAtUnixMs; self.decisionSignature = decisionSignature
    }
}

public struct M4DecisionGateResponse: Codable, Equatable, Sendable {
    public var gate: DecisionGateRecord
    public init(gate: DecisionGateRecord) { self.gate = gate }
}

// MARK: - Worktree Hot Handoff (`/v1/worktrees/handoff`)

public struct M4HandoffWorktreeRequest: Codable, Equatable, Sendable {
    public var repoRoot: String
    public var workspaceId: String?
    public var targetNode: String
    public var branch: String?
    public var summary: String?
    public var envHintKeys: [String]?
    public var suspendLocal: Bool?
    public var batteryPercent: Int?
    public var onACPower: Bool?
    public var activeMinutes: Int?

    public init(
        repoRoot: String, workspaceId: String? = nil, targetNode: String,
        branch: String? = nil, summary: String? = nil, envHintKeys: [String]? = nil,
        suspendLocal: Bool? = nil, batteryPercent: Int? = nil,
        onACPower: Bool? = nil, activeMinutes: Int? = nil
    ) {
        self.repoRoot = repoRoot; self.workspaceId = workspaceId; self.targetNode = targetNode
        self.branch = branch; self.summary = summary
        self.envHintKeys = envHintKeys.map(HandoffEnvHintAllowlist.filterSafeKeys)
        self.suspendLocal = suspendLocal; self.batteryPercent = batteryPercent
        self.onACPower = onACPower; self.activeMinutes = activeMinutes
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(repoRoot, forKey: .repoRoot); try c.encodeIfPresent(workspaceId, forKey: .workspaceId)
        try c.encode(targetNode, forKey: .targetNode); try c.encodeIfPresent(branch, forKey: .branch)
        try c.encodeIfPresent(summary, forKey: .summary)
        try c.encodeIfPresent(envHintKeys.map(HandoffEnvHintAllowlist.filterSafeKeys), forKey: .envHintKeys)
        try c.encodeIfPresent(suspendLocal, forKey: .suspendLocal)
        try c.encodeIfPresent(batteryPercent, forKey: .batteryPercent)
        try c.encodeIfPresent(onACPower, forKey: .onACPower)
        try c.encodeIfPresent(activeMinutes, forKey: .activeMinutes)
    }
}

public struct M4HandoffWorktreeResponse: Codable, Equatable, Sendable {
    public var handoff: HandoffPackage
    public init(handoff: HandoffPackage) { self.handoff = handoff }
}

// MARK: - Read-Only AIOps Bots (`/v1/aiops/*`)

public struct M4ListAIOpsBotsResponse: Codable, Equatable, Sendable {
    public var bots: [AIOpsBotConfig]
    public var incidents: [AIOpsIncidentRecord]

    public init(bots: [AIOpsBotConfig] = [], incidents: [AIOpsIncidentRecord] = []) {
        self.bots = bots; self.incidents = incidents
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        bots = try c.decodeIfPresent([AIOpsBotConfig].self, forKey: .bots) ?? []
        incidents = try c.decodeIfPresent([AIOpsIncidentRecord].self, forKey: .incidents) ?? []
    }
}

public struct M4SaveAIOpsBotRequest: Codable, Equatable, Sendable {
    public var bot: AIOpsBotConfig
    public init(bot: AIOpsBotConfig) { self.bot = bot }
}

public struct M4SaveAIOpsBotResponse: Codable, Equatable, Sendable {
    public var bot: AIOpsBotConfig
    public init(bot: AIOpsBotConfig) { self.bot = bot }
}

public struct M4TriggerAIOpsTriageRequest: Codable, Equatable, Sendable {
    public var botId: String?
    public var nodeId: String
    public var metricKind: String
    public var incidentId: String?
    public var manual: Bool?
    public var commands: [String]?
    public var allowReadOnlyTriageAgent: Bool
    public var policySigned: Bool?
    public var sampleLogs: [String]?

    public init(
        botId: String? = nil, nodeId: String, metricKind: String, incidentId: String? = nil,
        manual: Bool? = nil, commands: [String]? = nil, allowReadOnlyTriageAgent: Bool,
        policySigned: Bool? = nil, sampleLogs: [String]? = nil
    ) {
        self.botId = botId; self.nodeId = nodeId; self.metricKind = metricKind
        self.incidentId = incidentId; self.manual = manual; self.commands = commands
        self.allowReadOnlyTriageAgent = allowReadOnlyTriageAgent
        self.policySigned = policySigned; self.sampleLogs = sampleLogs
    }
}

public struct M4TriggerAIOpsTriageResponse: Codable, Equatable, Sendable {
    public var deduplicated: Bool
    public var incident: AIOpsIncidentRecord?
    public var card: AIOpsDiagnosticCard?

    public init(deduplicated: Bool = false, incident: AIOpsIncidentRecord? = nil, card: AIOpsDiagnosticCard? = nil) {
        self.deduplicated = deduplicated; self.incident = incident; self.card = card
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        deduplicated = try c.decodeIfPresent(Bool.self, forKey: .deduplicated) ?? false
        incident = try c.decodeIfPresent(AIOpsIncidentRecord.self, forKey: .incident)
        card = try c.decodeIfPresent(AIOpsDiagnosticCard.self, forKey: .card)
    }
}
#endif
