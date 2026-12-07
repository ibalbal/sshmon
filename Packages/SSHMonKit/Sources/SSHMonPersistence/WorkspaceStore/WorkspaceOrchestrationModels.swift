import Foundation

/// Strategy persisted inside `dag_runs` (schema v3).
public enum WorkspaceDAGRunStrategy: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case autopilot = "autopilot"
    case dag = "dag"
    case race = "race"
}

/// Persisted row inside `dag_runs` (schema v3).
public struct WorkspaceDAGRunRecord: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String
    public var goal: String
    public var strategy: WorkspaceDAGRunStrategy
    public var status: String
    public var payloadJSON: String
    public var createdAtMs: Int64
    public var updatedAtMs: Int64

    public init(
        id: String,
        goal: String,
        strategy: WorkspaceDAGRunStrategy = .dag,
        status: String = "pending",
        payloadJSON: String = "{}",
        createdAtMs: Int64,
        updatedAtMs: Int64? = nil
    ) {
        self.id = id
        self.goal = goal
        self.strategy = strategy
        self.status = status
        self.payloadJSON = payloadJSON
        self.createdAtMs = createdAtMs
        self.updatedAtMs = updatedAtMs ?? createdAtMs
    }
}

/// Lifecycle state persisted inside `decision_gates` (schema v3).
public enum WorkspaceDecisionGateStatus: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case pending = "pending"
    case approved = "approved"
    case rejected = "rejected"
    case expired = "expired"

    public var isTerminal: Bool { self != .pending }
}

/// Persisted row inside `decision_gates` (schema v3).
public struct WorkspaceDecisionGateRecord: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String
    public var runID: String
    public var status: WorkspaceDecisionGateStatus
    public var nonce: String
    public var expiresAtMs: Int64
    public var payloadJSON: String
    public var updatedAtMs: Int64

    public init(
        id: String,
        runID: String,
        status: WorkspaceDecisionGateStatus = .pending,
        nonce: String,
        expiresAtMs: Int64,
        payloadJSON: String = "{}",
        updatedAtMs: Int64
    ) {
        self.id = id
        self.runID = runID
        self.status = status
        self.nonce = nonce
        self.expiresAtMs = expiresAtMs
        self.payloadJSON = payloadJSON
        self.updatedAtMs = updatedAtMs
    }
}

/// Atomic compare-and-swap outcome returned by `WorkspaceStore.resolveDecisionGateCAS(...)`.
public enum WorkspaceDecisionGateCASOutcome: Equatable, Hashable, Sendable {
    case resolved(WorkspaceDecisionGateRecord)
    case alreadyResolved(WorkspaceDecisionGateRecord)
    case expired(WorkspaceDecisionGateRecord)
    case notFound
}

/// Persisted row inside `aiops_incidents` (schema v3).
public struct WorkspaceAIOpsIncidentRecord: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String
    public var nodeID: String
    public var metricKind: String
    public var incidentKey: String
    public var deduplicated: Bool
    public var createdAtMs: Int64
    public var payloadJSON: String

    public init(
        id: String,
        nodeID: String,
        metricKind: String,
        incidentKey: String,
        deduplicated: Bool = false,
        createdAtMs: Int64,
        payloadJSON: String = "{}"
    ) {
        self.id = id
        self.nodeID = nodeID
        self.metricKind = metricKind
        self.incidentKey = incidentKey
        self.deduplicated = deduplicated
        self.createdAtMs = createdAtMs
        self.payloadJSON = payloadJSON
    }
}
