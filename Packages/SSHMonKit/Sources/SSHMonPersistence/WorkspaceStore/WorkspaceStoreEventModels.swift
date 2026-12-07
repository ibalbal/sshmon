import Foundation

public enum WorkspaceRunStatus: String, Codable, Equatable, Hashable, CaseIterable, Sendable {
    case planning
    case running
    case waitingGate = "waiting_gate"
    case completed
    case cancelled
    case failed
}

public struct WorkspaceRunRecord: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    public var coordinatorWorkspaceID: String?
    public var title: String
    public var goalPrompt: String
    public var strategy: String
    public var planJSON: String
    public var status: WorkspaceRunStatus
    public var summary: String
    public var autoStart: Bool
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: String,
        coordinatorWorkspaceID: String? = nil,
        title: String,
        goalPrompt: String,
        strategy: String = "autopilot",
        planJSON: String = "{}",
        status: WorkspaceRunStatus = .planning,
        summary: String = "",
        autoStart: Bool = false,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.coordinatorWorkspaceID = coordinatorWorkspaceID
        self.title = title
        self.goalPrompt = goalPrompt
        self.strategy = strategy
        self.planJSON = planJSON
        self.status = status
        self.summary = summary
        self.autoStart = autoStart
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public enum WorkspaceRiskTier: String, Codable, Equatable, Hashable, CaseIterable, Sendable {
    case low
    case medium
    case high
    case critical
}

public enum WorkspacePolicyAction: String, Codable, Equatable, Hashable, CaseIterable, Sendable {
    case autoAllow = "auto_allow"
    case ask
    case forceAsk = "force_ask"
    case deny
}

public enum WorkspaceApprovalStatus: String, Codable, Equatable, Hashable, CaseIterable, Sendable {
    case pending
    case autoApproved = "auto_approved"
    case approved
    case denied
    case expired
    case superseded
}

public struct WorkspaceApprovalRecord: Identifiable, Codable, Equatable, Sendable {
    public var id: String { approvalID }
    public var approvalID: String
    public var sessionID: String
    public var workspaceID: String?
    public var nonce: String
    public var toolName: String
    public var toolCategory: String
    public var riskTier: WorkspaceRiskTier
    public var policyAction: WorkspacePolicyAction
    public var policyRuleID: String?
    public var commandPreview: String
    public var status: WorkspaceApprovalStatus
    public var decisionSource: String?
    public var decisionSignature: Data?
    public var expiresAt: Date
    public var resolvedAt: Date?
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        approvalID: String,
        sessionID: String,
        workspaceID: String? = nil,
        nonce: String = "",
        toolName: String = "",
        toolCategory: String = "shell",
        riskTier: WorkspaceRiskTier,
        policyAction: WorkspacePolicyAction,
        policyRuleID: String? = nil,
        commandPreview: String,
        status: WorkspaceApprovalStatus = .pending,
        decisionSource: String? = nil,
        decisionSignature: Data? = nil,
        expiresAt: Date,
        resolvedAt: Date? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.approvalID = approvalID
        self.sessionID = sessionID
        self.workspaceID = workspaceID
        self.nonce = nonce
        self.toolName = toolName
        self.toolCategory = toolCategory
        self.riskTier = riskTier
        self.policyAction = policyAction
        self.policyRuleID = policyRuleID
        self.commandPreview = commandPreview
        self.status = status
        self.decisionSource = decisionSource
        self.decisionSignature = decisionSignature
        self.expiresAt = expiresAt
        self.resolvedAt = resolvedAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public struct WorkspaceEventRecord: Identifiable, Codable, Equatable, Sendable {
    public var id: String { eventID }
    public var eventID: String
    public var seq: Int64
    public var protocolVersion: Int
    public var eventType: String
    public var sessionID: String
    public var workspaceID: String?
    public var nodeID: String
    public var agentKind: WorkspaceAgentKind
    public var source: String
    public var summaryRedacted: String
    public var approvalID: String?
    public var payloadJSON: String?
    public var occurredAt: Date

    public init(
        eventID: String,
        seq: Int64,
        protocolVersion: Int = 1,
        eventType: String,
        sessionID: String,
        workspaceID: String? = nil,
        nodeID: String,
        agentKind: WorkspaceAgentKind = .none,
        source: String = "adapter_l1",
        summaryRedacted: String = "",
        approvalID: String? = nil,
        payloadJSON: String? = nil,
        occurredAt: Date = Date()
    ) {
        self.eventID = eventID
        self.seq = seq
        self.protocolVersion = protocolVersion
        self.eventType = eventType
        self.sessionID = sessionID
        self.workspaceID = workspaceID
        self.nodeID = nodeID
        self.agentKind = agentKind
        self.source = source
        self.summaryRedacted = summaryRedacted
        self.approvalID = approvalID
        self.payloadJSON = payloadJSON
        self.occurredAt = occurredAt
    }
}

public struct WorkspaceSnippetRecord: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var commandTemplate: String
    public var category: String
    public var tags: [String]
    public var autoExecute: Bool
    public var serverScopeIDs: [String]
    public var isBuiltIn: Bool
    public var version: Int64
    public var createdAt: Date
    public var updatedAt: Date
    public var deletedAt: Date?

    public init(
        id: String,
        title: String,
        commandTemplate: String,
        category: String = "常用运维",
        tags: [String] = [],
        autoExecute: Bool = true,
        serverScopeIDs: [String] = [],
        isBuiltIn: Bool = false,
        version: Int64 = 1,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        deletedAt: Date? = nil
    ) {
        self.id = id
        self.title = title
        self.commandTemplate = commandTemplate
        self.category = category
        self.tags = tags
        self.autoExecute = autoExecute
        self.serverScopeIDs = serverScopeIDs
        self.isBuiltIn = isBuiltIn
        self.version = version
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
    }
}

public struct WorkspaceRetentionPolicy: Equatable, Sendable {
    public var maxEventsPerSession: Int
    public var eventMaxAge: TimeInterval
    public var resolvedApprovalMaxAge: TimeInterval
    public var deletedSnippetTombstoneMaxAge: TimeInterval
    public var detachedSessionMaxAge: TimeInterval

    public static let `default` = WorkspaceRetentionPolicy()

    public init(
        maxEventsPerSession: Int = 2_000,
        eventMaxAge: TimeInterval = 30 * 24 * 3_600,
        resolvedApprovalMaxAge: TimeInterval = 30 * 24 * 3_600,
        deletedSnippetTombstoneMaxAge: TimeInterval = 30 * 24 * 3_600,
        detachedSessionMaxAge: TimeInterval = 12 * 3_600
    ) {
        self.maxEventsPerSession = maxEventsPerSession
        self.eventMaxAge = eventMaxAge
        self.resolvedApprovalMaxAge = resolvedApprovalMaxAge
        self.deletedSnippetTombstoneMaxAge = deletedSnippetTombstoneMaxAge
        self.detachedSessionMaxAge = detachedSessionMaxAge
    }

    var isValid: Bool {
        (1...100_000).contains(maxEventsPerSession)
            && eventMaxAge.isFinite && eventMaxAge > 0
            && resolvedApprovalMaxAge.isFinite && resolvedApprovalMaxAge > 0
            && deletedSnippetTombstoneMaxAge.isFinite && deletedSnippetTombstoneMaxAge > 0
            && detachedSessionMaxAge.isFinite && detachedSessionMaxAge > 0
    }
}

public struct WorkspaceRetentionReport: Equatable, Sendable {
    public let expiredApprovals: Int
    public let deletedApprovals: Int
    public let deletedEvents: Int
    public let deletedSnippetTombstones: Int
    public let deletedDetachedSessions: Int

    public init(
        expiredApprovals: Int,
        deletedApprovals: Int,
        deletedEvents: Int,
        deletedSnippetTombstones: Int,
        deletedDetachedSessions: Int
    ) {
        self.expiredApprovals = expiredApprovals
        self.deletedApprovals = deletedApprovals
        self.deletedEvents = deletedEvents
        self.deletedSnippetTombstones = deletedSnippetTombstones
        self.deletedDetachedSessions = deletedDetachedSessions
    }
}
