import Foundation

/// Execution topology strategy for a cross-machine M4 orchestration run.
public enum DAGRunStrategy: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case autopilot = "autopilot"
    case dag = "dag"
    case race = "race"
}

/// Lifecycle state of an individual node in a cross-machine orchestration DAG.
public enum DAGNodeStatus: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case pending = "pending"
    case queued = "queued"
    case running = "running"
    case waitingGate = "waiting_gate"
    case passed = "passed"
    case failed = "failed"
    case skipped = "skipped"
    case needsAttention = "needs_attention"

    public var isTerminal: Bool {
        self == .passed || self == .failed || self == .skipped
    }
}

/// Aggregate lifecycle state of a `DAGRunRecord` (matches Go `m4-go-core` snake_case strings).
public enum DAGRunStatus: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case pending = "pending"
    case planning = "planning"
    case running = "running"
    case waitingGate = "waiting_gate"
    case passed = "passed"
    case completed = "completed"
    case failed = "failed"
    case canceled = "canceled"
    case needsAttention = "needs_attention"

    public var isTerminal: Bool {
        self == .passed || self == .completed || self == .failed || self == .canceled
    }

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        if raw == "cancelled" {
            self = .canceled
            return
        }
        guard let parsed = Self(rawValue: raw) else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Unknown DAGRunStatus: \(raw)")
            )
        }
        self = parsed
    }
}

/// Authoring specification for creating a node inside `POST /v1/runs`.
public struct DAGNodeSpec: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String
    public var title: String
    public var prompt: String
    public var targetNode: String
    public var agentKind: String?
    public var dependsOn: [String]
    public var verifyCmd: String?
    public var requireGpu: Bool?
    public var workspaceId: String?
    public var parentWorkspaceId: String?
    public var gateQuestion: String?

    public init(
        id: String, title: String, prompt: String, targetNode: String = "auto",
        agentKind: String? = nil, dependsOn: [String] = [], verifyCmd: String? = nil,
        requireGpu: Bool? = nil, workspaceId: String? = nil, parentWorkspaceId: String? = nil,
        gateQuestion: String? = nil
    ) {
        self.id = id; self.title = title; self.prompt = prompt; self.targetNode = targetNode
        self.agentKind = agentKind; self.dependsOn = dependsOn; self.verifyCmd = verifyCmd
        self.requireGpu = requireGpu; self.workspaceId = workspaceId
        self.parentWorkspaceId = parentWorkspaceId; self.gateQuestion = gateQuestion
    }
}

/// Persisted and wire-encoded runtime record of a single DAG node.
public struct DAGNodeRecord: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String
    public var title: String
    public var prompt: String
    public var targetNode: String
    public var assignedNode: String?
    public var agentKind: String?
    public var dependsOn: [String]
    public var status: DAGNodeStatus
    public var workspaceId: String?
    public var parentWorkspaceId: String?
    public var branch: String?
    public var verifyCmd: String?
    public var requireGpu: Bool
    public var attempt: Int
    public var summary: String?
    public var diffStat: String?
    public var filesChanged: [String]
    public var error: String?
    public var gateId: String?
    public var startedAtUnixMs: Int64?
    public var finishedAtUnixMs: Int64?

    public init(
        id: String, title: String = "", prompt: String = "", targetNode: String = "auto",
        assignedNode: String? = nil, agentKind: String? = nil, dependsOn: [String] = [],
        status: DAGNodeStatus = .pending, workspaceId: String? = nil, parentWorkspaceId: String? = nil,
        branch: String? = nil, verifyCmd: String? = nil, requireGpu: Bool = false, attempt: Int = 0,
        summary: String? = nil, diffStat: String? = nil, filesChanged: [String] = [],
        error: String? = nil, gateId: String? = nil, startedAtUnixMs: Int64? = nil,
        finishedAtUnixMs: Int64? = nil
    ) {
        self.id = id; self.title = title; self.prompt = prompt; self.targetNode = targetNode
        self.assignedNode = assignedNode; self.agentKind = agentKind; self.dependsOn = dependsOn
        self.status = status; self.workspaceId = workspaceId; self.parentWorkspaceId = parentWorkspaceId
        self.branch = branch; self.verifyCmd = verifyCmd; self.requireGpu = requireGpu
        self.attempt = max(0, attempt)
        self.summary = summary; self.diffStat = diffStat; self.filesChanged = filesChanged
        self.error = error; self.gateId = gateId
        self.startedAtUnixMs = startedAtUnixMs; self.finishedAtUnixMs = finishedAtUnixMs
    }

    public var canonicalAgentKind: CanonicalAgentKind? {
        guard let raw = agentKind, !raw.isEmpty else { return nil }
        return CanonicalAgentKind(rawValue: raw)
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, prompt, targetNode, assignedNode, agentKind, dependsOn, status
        case workspaceId, parentWorkspaceId, branch, verifyCmd, requireGpu, attempt, retries
        case summary, summaryRedacted, diffStat, filesChanged, error, gateId, startedAtUnixMs, finishedAtUnixMs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        prompt = try c.decodeIfPresent(String.self, forKey: .prompt) ?? ""
        targetNode = try c.decodeIfPresent(String.self, forKey: .targetNode) ?? "auto"
        assignedNode = try c.decodeIfPresent(String.self, forKey: .assignedNode)
        let rawAgent = try c.decodeIfPresent(String.self, forKey: .agentKind)
        agentKind = (rawAgent?.isEmpty == false) ? rawAgent : nil
        dependsOn = try c.decodeIfPresent([String].self, forKey: .dependsOn) ?? []
        status = try c.decodeIfPresent(DAGNodeStatus.self, forKey: .status) ?? .pending
        workspaceId = try c.decodeIfPresent(String.self, forKey: .workspaceId)
        parentWorkspaceId = try c.decodeIfPresent(String.self, forKey: .parentWorkspaceId)
        branch = try c.decodeIfPresent(String.self, forKey: .branch)
        verifyCmd = try c.decodeIfPresent(String.self, forKey: .verifyCmd)
        requireGpu = try c.decodeIfPresent(Bool.self, forKey: .requireGpu) ?? false
        let rawAttempt = try c.decodeIfPresent(Int.self, forKey: .attempt)
            ?? c.decodeIfPresent(Int.self, forKey: .retries) ?? 0
        attempt = max(0, rawAttempt)
        summary = try c.decodeIfPresent(String.self, forKey: .summary)
            ?? c.decodeIfPresent(String.self, forKey: .summaryRedacted)
        diffStat = try c.decodeIfPresent(String.self, forKey: .diffStat)
        filesChanged = try c.decodeIfPresent([String].self, forKey: .filesChanged) ?? []
        error = try c.decodeIfPresent(String.self, forKey: .error)
        gateId = try c.decodeIfPresent(String.self, forKey: .gateId)
        startedAtUnixMs = try c.decodeIfPresent(Int64.self, forKey: .startedAtUnixMs)
        finishedAtUnixMs = try c.decodeIfPresent(Int64.self, forKey: .finishedAtUnixMs)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id); try c.encode(title, forKey: .title); try c.encode(prompt, forKey: .prompt)
        try c.encode(targetNode, forKey: .targetNode); try c.encodeIfPresent(assignedNode, forKey: .assignedNode)
        try c.encodeIfPresent(agentKind, forKey: .agentKind); try c.encode(dependsOn, forKey: .dependsOn)
        try c.encode(status, forKey: .status); try c.encodeIfPresent(workspaceId, forKey: .workspaceId)
        try c.encodeIfPresent(parentWorkspaceId, forKey: .parentWorkspaceId)
        try c.encodeIfPresent(branch, forKey: .branch); try c.encodeIfPresent(verifyCmd, forKey: .verifyCmd)
        try c.encode(requireGpu, forKey: .requireGpu); try c.encode(max(0, attempt), forKey: .attempt)
        try c.encodeIfPresent(summary, forKey: .summary); try c.encodeIfPresent(diffStat, forKey: .diffStat)
        try c.encode(filesChanged, forKey: .filesChanged); try c.encodeIfPresent(error, forKey: .error)
        try c.encodeIfPresent(gateId, forKey: .gateId)
        try c.encodeIfPresent(startedAtUnixMs, forKey: .startedAtUnixMs)
        try c.encodeIfPresent(finishedAtUnixMs, forKey: .finishedAtUnixMs)
    }
}

/// Directed dependency edge (`from` completes before `to` starts).
public struct DAGEdge: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String { "\(from)->\(to)" }
    public var from: String
    public var to: String

    public init(from: String, to: String) {
        self.from = from; self.to = to
    }

    public static func edges(from nodes: [DAGNodeRecord]) -> [DAGEdge] {
        var seen = Set<DAGEdge>()
        var out: [DAGEdge] = []
        for node in nodes {
            for dep in node.dependsOn {
                let edge = DAGEdge(from: dep, to: node.id)
                if seen.insert(edge).inserted { out.append(edge) }
            }
        }
        return out.sorted { lhs, rhs in lhs.from != rhs.from ? lhs.from < rhs.from : lhs.to < rhs.to }
    }
}

/// Parent-child worktree lineage node across local and remote execution hosts.
public struct WorktreeLineageEntry: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String { workspaceId }
    public var workspaceId: String
    public var parentWorkspaceId: String?
    public var branch: String
    public var nodeId: String
    public var label: String
    public var depth: Int

    public init(
        workspaceId: String, parentWorkspaceId: String? = nil, branch: String,
        nodeId: String, label: String = "", depth: Int = 0
    ) {
        self.workspaceId = workspaceId; self.parentWorkspaceId = parentWorkspaceId
        self.branch = branch; self.nodeId = nodeId; self.label = label; self.depth = max(0, depth)
    }

    private enum CodingKeys: String, CodingKey {
        case workspaceId, parentWorkspaceId, branch, nodeId, label, depth
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        workspaceId = try c.decode(String.self, forKey: .workspaceId)
        parentWorkspaceId = try c.decodeIfPresent(String.self, forKey: .parentWorkspaceId)
        branch = try c.decodeIfPresent(String.self, forKey: .branch) ?? ""
        nodeId = try c.decodeIfPresent(String.self, forKey: .nodeId) ?? ""
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? ""
        depth = max(0, try c.decodeIfPresent(Int.self, forKey: .depth) ?? 0)
    }
}

/// Complete cross-machine DAG orchestration run record matching Go `airtty-netd` JSON.
public struct DAGRunRecord: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String
    public var goal: String
    public var strategy: DAGRunStrategy
    public var status: DAGRunStatus
    public var preferredNode: String?
    public var requireGpu: Bool
    public var maxRetries: Int
    public var maxRunMinutes: Int
    public var nodes: [DAGNodeRecord]
    public var edges: [DAGEdge]
    public var lineage: [WorktreeLineageEntry]
    public var gates: [DecisionGateRecord]
    public var summary: String?
    public var createdAtUnixMs: Int64
    public var updatedAtUnixMs: Int64

    public init(
        id: String, goal: String, strategy: DAGRunStrategy = .dag, status: DAGRunStatus = .pending,
        preferredNode: String? = nil, requireGpu: Bool = false, maxRetries: Int = 3,
        maxRunMinutes: Int = 45, nodes: [DAGNodeRecord] = [], edges: [DAGEdge]? = nil,
        lineage: [WorktreeLineageEntry] = [], gates: [DecisionGateRecord] = [],
        summary: String? = nil, createdAtUnixMs: Int64, updatedAtUnixMs: Int64? = nil
    ) {
        self.id = id; self.goal = goal; self.strategy = strategy; self.status = status
        self.preferredNode = preferredNode; self.requireGpu = requireGpu
        self.maxRetries = max(0, maxRetries); self.maxRunMinutes = max(0, maxRunMinutes)
        self.nodes = nodes; self.edges = edges ?? DAGEdge.edges(from: nodes)
        self.lineage = lineage; self.gates = gates; self.summary = summary
        self.createdAtUnixMs = createdAtUnixMs; self.updatedAtUnixMs = updatedAtUnixMs ?? createdAtUnixMs
    }

    private enum CodingKeys: String, CodingKey {
        case id, goal, strategy, status, preferredNode, requireGpu, maxRetries, maxRunMinutes
        case nodes, edges, lineage, gates, summary, createdAtUnixMs, updatedAtUnixMs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        goal = try c.decodeIfPresent(String.self, forKey: .goal) ?? ""
        strategy = try c.decodeIfPresent(DAGRunStrategy.self, forKey: .strategy) ?? .dag
        status = try c.decodeIfPresent(DAGRunStatus.self, forKey: .status) ?? .pending
        preferredNode = try c.decodeIfPresent(String.self, forKey: .preferredNode)
        requireGpu = try c.decodeIfPresent(Bool.self, forKey: .requireGpu) ?? false
        maxRetries = max(0, try c.decodeIfPresent(Int.self, forKey: .maxRetries) ?? 0)
        maxRunMinutes = max(0, try c.decodeIfPresent(Int.self, forKey: .maxRunMinutes) ?? 0)
        let decodedNodes = try c.decodeIfPresent([DAGNodeRecord].self, forKey: .nodes) ?? []
        nodes = decodedNodes
        edges = try c.decodeIfPresent([DAGEdge].self, forKey: .edges) ?? DAGEdge.edges(from: decodedNodes)
        lineage = try c.decodeIfPresent([WorktreeLineageEntry].self, forKey: .lineage) ?? []
        gates = try c.decodeIfPresent([DecisionGateRecord].self, forKey: .gates) ?? []
        summary = try c.decodeIfPresent(String.self, forKey: .summary)
        createdAtUnixMs = try c.decodeIfPresent(Int64.self, forKey: .createdAtUnixMs) ?? 0
        updatedAtUnixMs = try c.decodeIfPresent(Int64.self, forKey: .updatedAtUnixMs) ?? createdAtUnixMs
    }
}
