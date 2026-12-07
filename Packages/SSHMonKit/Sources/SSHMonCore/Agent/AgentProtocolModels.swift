import Foundation

/// Versioning constants for AirTTY Agent Protocol v1 (mirrors `mesh/proto/agent_protocol.go`).
/// Strictly vendor-neutral: vendor-specific CLI/hook payloads stay isolated in Go adapters.
public enum CanonicalAgentProtocolVersion {
    public static let current = "1.0"
    public static let minimumSupported = "1.0"
}

/// Strictly the 6 canonical protocol event kinds. Unknown values fail decoding closed.
public enum CanonicalAgentEventKind: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case sessionStarted = "session.started"
    case turnWorking = "turn.working"
    case approvalRequested = "approval.requested"
    case approvalResolved = "approval.resolved"
    case turnCompleted = "turn.completed"
    case turnFailed = "turn.failed"
}

public enum CanonicalAgentKind: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case none = "none"
    case claude = "claude"
    case codex = "codex"
    case gemini = "gemini"
    case agy = "agy"
    case opencode = "opencode"
    case other = "other"
}

public enum CanonicalIntegrationTier: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case adapterL1 = "adapter_l1"
    case adapterL2 = "adapter_l2"
    case probeL3 = "probe_l3"
}

public enum CanonicalTurnState: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case none = "none"
    case idle = "idle"
    case thinking = "thinking"
    case toolRunning = "tool_running"
    case waitingApproval = "waiting_approval"
    case waitingInput = "waiting_input"
    case turnDone = "turn_done"
    case error = "error"
}

public enum CanonicalRiskLevel: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case low = "low"
    case medium = "medium"
    case high = "high"
    case critical = "critical"

    public var rank: Int {
        switch self {
        case .low: return 1
        case .medium: return 2
        case .high: return 3
        case .critical: return 4
        }
    }
}

public enum CanonicalApprovalStatus: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case pending = "pending"
    case autoApproved = "auto_approved"
    case approved = "approved"
    case denied = "denied"
    case expired = "expired"
    case superseded = "superseded"

    public var isTerminal: Bool {
        self != .pending
    }
}

public enum CanonicalDecisionSource: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case autoPolicy = "auto_policy"
    case userMac = "user_mac"
    case userMobile = "user_mobile"
    case timeoutDeny = "timeout_deny"
}

public enum CanonicalPolicyTier: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case tierAAuto = "tier_a_auto"
    case tierBAsk = "tier_b_ask"
    case tierCEscalate = "tier_c_escalate"

    public var allowsWorkspaceGrant: Bool {
        self != .tierCEscalate
    }
}

public enum CanonicalApprovalScope: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case once = "once"
    case workspace = "workspace"
}

/// Vendor-neutral canonical approval request and audit record (`proto.ApprovalEnvelope`).
public struct CanonicalApprovalEnvelope: Codable, Identifiable, Equatable, Sendable {
    public var approvalId: String
    public var sessionId: String
    public var workspaceId: String?
    public var nodeId: String?
    public var agentKind: CanonicalAgentKind
    public var toolName: String
    public var actionKind: String?
    public var commandPreviewRedacted: String?
    public var targetPath: String?
    public var riskLevel: CanonicalRiskLevel
    public var policyTier: CanonicalPolicyTier
    public var policyRuleId: String?
    public var status: CanonicalApprovalStatus
    public var decisionSource: CanonicalDecisionSource?
    public var decisionSignature: String?
    public var createdAtUnixMs: Int64
    public var expiresAtUnixMs: Int64

    public var id: String { approvalId }

    public var createdAt: Date {
        Date(timeIntervalSince1970: TimeInterval(createdAtUnixMs) / 1000.0)
    }

    public var expiresAt: Date {
        Date(timeIntervalSince1970: TimeInterval(expiresAtUnixMs) / 1000.0)
    }

    public var allowsWorkspaceGrant: Bool {
        policyTier.allowsWorkspaceGrant
    }

    public init(
        approvalId: String,
        sessionId: String,
        workspaceId: String? = nil,
        nodeId: String? = nil,
        agentKind: CanonicalAgentKind,
        toolName: String,
        actionKind: String? = nil,
        commandPreviewRedacted: String? = nil,
        targetPath: String? = nil,
        riskLevel: CanonicalRiskLevel,
        policyTier: CanonicalPolicyTier,
        policyRuleId: String? = nil,
        status: CanonicalApprovalStatus,
        decisionSource: CanonicalDecisionSource? = nil,
        decisionSignature: String? = nil,
        createdAtUnixMs: Int64,
        expiresAtUnixMs: Int64
    ) {
        self.approvalId = approvalId
        self.sessionId = sessionId
        self.workspaceId = workspaceId
        self.nodeId = nodeId
        self.agentKind = agentKind
        self.toolName = toolName
        self.actionKind = actionKind
        self.commandPreviewRedacted = commandPreviewRedacted
        self.targetPath = targetPath
        self.riskLevel = riskLevel
        self.policyTier = policyTier
        self.policyRuleId = policyRuleId
        self.status = status
        self.decisionSource = decisionSource
        self.decisionSignature = decisionSignature
        self.createdAtUnixMs = createdAtUnixMs
        self.expiresAtUnixMs = expiresAtUnixMs
    }
}

/// Vendor-neutral canonical lifecycle event (`proto.AgentEvent`).
public struct CanonicalAgentEvent: Codable, Identifiable, Equatable, Sendable {
    public var eventId: String
    public var sessionId: String
    public var workspaceId: String?
    public var nodeId: String?
    public var seq: Int64
    public var kind: CanonicalAgentEventKind
    public var agentKind: CanonicalAgentKind
    public var source: CanonicalIntegrationTier
    public var turnState: CanonicalTurnState
    public var summaryRedacted: String?
    public var occurredAtUnixMs: Int64
    public var approval: CanonicalApprovalEnvelope?

    public var id: String { eventId }

    public var occurredAt: Date {
        Date(timeIntervalSince1970: TimeInterval(occurredAtUnixMs) / 1000.0)
    }

    public init(
        eventId: String,
        sessionId: String,
        workspaceId: String? = nil,
        nodeId: String? = nil,
        seq: Int64,
        kind: CanonicalAgentEventKind,
        agentKind: CanonicalAgentKind,
        source: CanonicalIntegrationTier,
        turnState: CanonicalTurnState,
        summaryRedacted: String? = nil,
        occurredAtUnixMs: Int64,
        approval: CanonicalApprovalEnvelope? = nil
    ) {
        self.eventId = eventId
        self.sessionId = sessionId
        self.workspaceId = workspaceId
        self.nodeId = nodeId
        self.seq = seq
        self.kind = kind
        self.agentKind = agentKind
        self.source = source
        self.turnState = turnState
        self.summaryRedacted = summaryRedacted
        self.occurredAtUnixMs = occurredAtUnixMs
        self.approval = approval
    }
}

/// Summary returned by `GET /v1/agent/status` over `c.sock` (never carries broker tokens).
public struct AgentBrokerStatus: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var hookEndpoint: String
    public var protocolVersion: String
    public var minProtocolVersion: String?
    public var pendingCount: Int
    public var autoApprovedCount: UInt64
    public var approvedCount: UInt64?
    public var deniedCount: UInt64?
    public var expiredCount: UInt64?
    public var droppedEventsTotal: UInt64?

    public init(
        enabled: Bool,
        hookEndpoint: String = "",
        protocolVersion: String = CanonicalAgentProtocolVersion.current,
        minProtocolVersion: String? = CanonicalAgentProtocolVersion.minimumSupported,
        pendingCount: Int = 0,
        autoApprovedCount: UInt64 = 0,
        approvedCount: UInt64? = nil,
        deniedCount: UInt64? = nil,
        expiredCount: UInt64? = nil,
        droppedEventsTotal: UInt64? = nil
    ) {
        self.enabled = enabled
        self.hookEndpoint = hookEndpoint
        self.protocolVersion = protocolVersion
        self.minProtocolVersion = minProtocolVersion
        self.pendingCount = pendingCount
        self.autoApprovedCount = autoApprovedCount
        self.approvedCount = approvedCount
        self.deniedCount = deniedCount
        self.expiredCount = expiredCount
        self.droppedEventsTotal = droppedEventsTotal
    }
}

/// Request payload for `POST /v1/agent/approvals/resolve` (`proto.ApprovalDecision`).
public struct AgentApprovalResolveRequest: Codable, Equatable, Sendable {
    public var approvalId: String
    public var allow: Bool
    public var scope: CanonicalApprovalScope
    public var reason: String?
    public var source: CanonicalDecisionSource
    public var signature: String?
    public var decidedAtUnixMs: Int64
    public var actorDeviceId: String?

    public init(
        approvalId: String,
        allow: Bool,
        scope: CanonicalApprovalScope = .once,
        reason: String? = nil,
        source: CanonicalDecisionSource = .userMac,
        signature: String? = nil,
        decidedAtUnixMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        actorDeviceId: String? = nil
    ) {
        self.approvalId = approvalId
        self.allow = allow
        self.scope = scope
        self.reason = reason
        self.source = source
        self.signature = signature
        self.decidedAtUnixMs = decidedAtUnixMs
        self.actorDeviceId = actorDeviceId
    }
}

public struct AgentPendingApprovalsResponse: Codable, Equatable, Sendable {
    public var approvals: [CanonicalApprovalEnvelope]

    public init(approvals: [CanonicalApprovalEnvelope] = []) {
        self.approvals = approvals
    }
}

public struct AgentEventsResponse: Codable, Equatable, Sendable {
    public var events: [CanonicalAgentEvent]
    public var nextSeq: Int64
    public var truncated: Bool?
    public var droppedEventsTotal: UInt64?

    public init(
        events: [CanonicalAgentEvent] = [],
        nextSeq: Int64 = 0,
        truncated: Bool? = nil,
        droppedEventsTotal: UInt64? = nil
    ) {
        self.events = events
        self.nextSeq = nextSeq
        self.truncated = truncated
        self.droppedEventsTotal = droppedEventsTotal
    }
}

public struct AgentAuditResponse: Codable, Equatable, Sendable {
    public var entries: [CanonicalApprovalEnvelope]
    public var autoApprovedCount: UInt64
    public var totalRecorded: UInt64?

    public init(
        entries: [CanonicalApprovalEnvelope] = [],
        autoApprovedCount: UInt64 = 0,
        totalRecorded: UInt64? = nil
    ) {
        self.entries = entries
        self.autoApprovedCount = autoApprovedCount
        self.totalRecorded = totalRecorded
    }
}

public struct AgentSessionEnvRequest: Codable, Equatable, Sendable {
    public var sessionId: String
    public var workspaceId: String?
    public var workspaceRoot: String?
    public var startListener: Bool?

    public init(
        sessionId: String,
        workspaceId: String? = nil,
        workspaceRoot: String? = nil,
        startListener: Bool? = nil
    ) {
        self.sessionId = sessionId
        self.workspaceId = workspaceId
        self.workspaceRoot = workspaceRoot
        self.startListener = startListener
    }
}

public struct AgentSessionEnvResponse: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var hookEndpoint: String
    public var protocolVersion: String
    public var env: [String: String]

    public init(
        enabled: Bool,
        hookEndpoint: String = "",
        protocolVersion: String = CanonicalAgentProtocolVersion.current,
        env: [String: String] = [:]
    ) {
        self.enabled = enabled
        self.hookEndpoint = hookEndpoint
        self.protocolVersion = protocolVersion
        self.env = env
    }
}
