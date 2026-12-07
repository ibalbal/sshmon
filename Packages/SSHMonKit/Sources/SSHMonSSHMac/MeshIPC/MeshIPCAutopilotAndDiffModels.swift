#if os(macOS)
import Foundation
import SSHMonCore

// MARK: - Autopilot IPC Models (`mesh/autopilot` + `/v1/autopilot/*`)

public struct WorkbenchAutopilotRunSpec: Codable, Equatable, Sendable {
    public var runId: String
    public var goal: String
    public var repoRoot: String?
    public var preferredNode: String?
    public var autoStartSimple: Bool
    public var autoStartMulti: Bool
    public var maxRetries: Int
    public var disableRetry: Bool?
    /// Go `time.Duration` serialized as nanoseconds.
    public var maxRunDuration: Int64
    public var maxConcurrency: Int?

    public init(
        runId: String, goal: String, repoRoot: String? = nil, preferredNode: String? = nil,
        autoStartSimple: Bool = true, autoStartMulti: Bool = false, maxRetries: Int = 3,
        disableRetry: Bool? = nil, maxRunDuration: Int64 = 45 * 60 * 1_000_000_000,
        maxConcurrency: Int? = nil
    ) {
        self.runId = runId
        self.goal = goal
        self.repoRoot = repoRoot
        self.preferredNode = preferredNode
        self.autoStartSimple = autoStartSimple
        self.autoStartMulti = autoStartMulti
        self.maxRetries = maxRetries
        self.disableRetry = disableRetry
        self.maxRunDuration = maxRunDuration
        self.maxConcurrency = maxConcurrency
    }
}

public struct WorkbenchAutopilotSubtaskSpec: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var prompt: String
    public var targetNode: String
    public var agentKind: CanonicalAgentKind?
    public var dependsOn: [String]?
    public var verifyCmd: String?

    public init(
        id: String, title: String, prompt: String, targetNode: String = "auto",
        agentKind: CanonicalAgentKind? = nil, dependsOn: [String]? = nil, verifyCmd: String? = nil
    ) {
        self.id = id
        self.title = title
        self.prompt = prompt
        self.targetNode = targetNode
        self.agentKind = agentKind
        self.dependsOn = dependsOn
        self.verifyCmd = verifyCmd
    }
}

public struct WorkbenchAutopilotRunPlan: Codable, Equatable, Sendable {
    public var spec: WorkbenchAutopilotRunSpec
    public var subtasks: [WorkbenchAutopilotSubtaskSpec]
    public var requiresApproval: Bool
    public var approved: Bool
    public var approvedDigest: String?
    public var approvedAtUnixMs: Int64?
    public var approvedBy: String?
    public var createdAtUnixMs: Int64

    public init(
        spec: WorkbenchAutopilotRunSpec, subtasks: [WorkbenchAutopilotSubtaskSpec],
        requiresApproval: Bool, approved: Bool = false, approvedDigest: String? = nil,
        approvedAtUnixMs: Int64? = nil, approvedBy: String? = nil, createdAtUnixMs: Int64
    ) {
        self.spec = spec
        self.subtasks = subtasks
        self.requiresApproval = requiresApproval
        self.approved = approved
        self.approvedDigest = approvedDigest
        self.approvedAtUnixMs = approvedAtUnixMs
        self.approvedBy = approvedBy
        self.createdAtUnixMs = createdAtUnixMs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        spec = try c.decode(WorkbenchAutopilotRunSpec.self, forKey: .spec)
        subtasks = try c.decodeIfPresent([WorkbenchAutopilotSubtaskSpec].self, forKey: .subtasks) ?? []
        requiresApproval = try c.decode(Bool.self, forKey: .requiresApproval)
        approved = try c.decode(Bool.self, forKey: .approved)
        approvedDigest = try c.decodeIfPresent(String.self, forKey: .approvedDigest)
        approvedAtUnixMs = try c.decodeIfPresent(Int64.self, forKey: .approvedAtUnixMs)
        approvedBy = try c.decodeIfPresent(String.self, forKey: .approvedBy)
        createdAtUnixMs = try c.decode(Int64.self, forKey: .createdAtUnixMs)
    }
}

public struct WorkbenchAutopilotPlanCardItem: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var targetNode: String
    public var agentKind: CanonicalAgentKind?
    public var dependsOn: [String]?
    public var verifyCmd: String?
}

public struct WorkbenchAutopilotPlanCard: Codable, Equatable, Sendable {
    public var runId: String
    public var goal: String
    public var mode: String
    public var requiresApproval: Bool
    public var approved: Bool
    public var subtaskCount: Int
    public var maxRetries: Int
    public var maxRunMinutes: Int
    public var waves: [[WorkbenchAutopilotPlanCardItem]]

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        runId = try c.decode(String.self, forKey: .runId)
        goal = try c.decode(String.self, forKey: .goal)
        mode = try c.decode(String.self, forKey: .mode)
        requiresApproval = try c.decode(Bool.self, forKey: .requiresApproval)
        approved = try c.decode(Bool.self, forKey: .approved)
        subtaskCount = try c.decode(Int.self, forKey: .subtaskCount)
        maxRetries = try c.decode(Int.self, forKey: .maxRetries)
        maxRunMinutes = try c.decode(Int.self, forKey: .maxRunMinutes)
        waves = try c.decodeIfPresent([[WorkbenchAutopilotPlanCardItem]].self, forKey: .waves) ?? []
    }
}

public struct WorkbenchAutopilotPlanRequest: Codable, Equatable, Sendable {
    public var runId: String?
    public var goal: String
    public var repoRoot: String?
    public var preferredNode: String?
    public var defaultAgent: CanonicalAgentKind?
    public var autoStartSimple: Bool?
    public var autoStartMulti: Bool?
    public var maxRetries: Int?
    public var disableRetry: Bool?
    public var maxRunMinutes: Int?
    public var maxConcurrency: Int?
    public var subtasks: [WorkbenchAutopilotSubtaskSpec]?
    public var approve: Bool?
    public var actor: String?

    public init(
        runId: String? = nil, goal: String, repoRoot: String? = nil, preferredNode: String? = nil,
        defaultAgent: CanonicalAgentKind? = nil, autoStartSimple: Bool? = nil, autoStartMulti: Bool? = nil,
        maxRetries: Int? = nil, disableRetry: Bool? = nil, maxRunMinutes: Int? = nil,
        maxConcurrency: Int? = nil, subtasks: [WorkbenchAutopilotSubtaskSpec]? = nil,
        approve: Bool? = nil, actor: String? = nil
    ) {
        self.runId = runId
        self.goal = goal
        self.repoRoot = repoRoot
        self.preferredNode = preferredNode
        self.defaultAgent = defaultAgent
        self.autoStartSimple = autoStartSimple
        self.autoStartMulti = autoStartMulti
        self.maxRetries = maxRetries
        self.disableRetry = disableRetry
        self.maxRunMinutes = maxRunMinutes
        self.maxConcurrency = maxConcurrency
        self.subtasks = subtasks
        self.approve = approve
        self.actor = actor
    }
}

public struct WorkbenchAutopilotPlanResponse: Codable, Equatable, Sendable {
    public var plan: WorkbenchAutopilotRunPlan
    public var card: WorkbenchAutopilotPlanCard
}

public struct WorkbenchAutopilotValidateRequest: Codable, Equatable, Sendable {
    public var plan: WorkbenchAutopilotRunPlan
    public init(plan: WorkbenchAutopilotRunPlan) { self.plan = plan }
}

public struct WorkbenchAutopilotValidateResponse: Codable, Equatable, Sendable {
    public var valid: Bool
    public var error: String?
    public var card: WorkbenchAutopilotPlanCard?
    public var digest: String?
}

// MARK: - Diff IPC Models (`mesh/diff` + `/v1/diff/*`)

public struct WorkbenchDiffFileStat: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String { path }
    public var path: String
    public var oldPath: String?
    public var status: DiffFileStatus
    public var additions: Int
    public var deletions: Int
    public var binary: Bool
    public var collapsed: Bool
}

public struct WorkbenchDiffSummaryResponse: Codable, Equatable, Sendable {
    public var repoRoot: String
    public var branch: String
    public var baseRef: String
    public var staged: Bool
    public var files: [WorkbenchDiffFileStat]
    public var totalAdditions: Int
    public var totalDeletions: Int
    public var truncated: Bool

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        repoRoot = try c.decode(String.self, forKey: .repoRoot)
        branch = try c.decode(String.self, forKey: .branch)
        baseRef = try c.decode(String.self, forKey: .baseRef)
        staged = try c.decode(Bool.self, forKey: .staged)
        files = try c.decodeIfPresent([WorkbenchDiffFileStat].self, forKey: .files) ?? []
        totalAdditions = try c.decode(Int.self, forKey: .totalAdditions)
        totalDeletions = try c.decode(Int.self, forKey: .totalDeletions)
        truncated = try c.decode(Bool.self, forKey: .truncated)
    }
}

public struct WorkbenchDiffPatchResponse: Codable, Equatable, Sendable {
    public var repoRoot: String
    public var baseRef: String
    public var file: String
    public var staged: Bool
    public var patch: String
    public var bytes: Int
    public var truncated: Bool
    public var binary: Bool
}

public struct WorkbenchDiffCommentsResponse: Codable, Equatable, Sendable {
    public var workspaceId: String
    public var comments: [DiffReviewComment]

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        workspaceId = try c.decode(String.self, forKey: .workspaceId)
        comments = try c.decodeIfPresent([DiffReviewComment].self, forKey: .comments) ?? []
    }
}

public struct WorkbenchAddDiffCommentRequest: Codable, Equatable, Sendable {
    public var id: String?
    public var workspaceId: String
    public var filePath: String
    public var side: DiffCommentSide
    public var startLine: Int
    public var endLine: Int?
    public var anchorText: String?
    public var body: String
    public var status: DiffCommentStatus?

    public init(
        id: String? = nil, workspaceId: String, filePath: String,
        side: DiffCommentSide = .new, startLine: Int, endLine: Int? = nil,
        anchorText: String? = nil, body: String, status: DiffCommentStatus? = nil
    ) {
        self.id = id
        self.workspaceId = workspaceId
        self.filePath = filePath
        self.side = side
        self.startLine = startLine
        self.endLine = endLine
        self.anchorText = anchorText
        self.body = body
        self.status = status
    }
}

public struct WorkbenchAddDiffCommentResponse: Codable, Equatable, Sendable {
    public var comment: DiffReviewComment
}

public struct WorkbenchReplyDiffCommentRequest: Codable, Equatable, Sendable {
    public var workspaceId: String
    public var commentId: String
    public var author: String?
    public var body: String
    public var resolve: Bool?

    public init(
        workspaceId: String, commentId: String, author: String? = "user",
        body: String, resolve: Bool? = nil
    ) {
        self.workspaceId = workspaceId
        self.commentId = commentId
        self.author = author
        self.body = body
        self.resolve = resolve
    }
}

public struct WorkbenchReplyDiffCommentResponse: Codable, Equatable, Sendable {
    public var comment: DiffReviewComment
    public var reply: DiffReviewReply?
}
#endif
