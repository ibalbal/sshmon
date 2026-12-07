#if os(macOS)
import Foundation

// MARK: - Worktree IPC Models (`mesh/worktree` + `/v1/worktrees/*`)

public enum WorkbenchWorktreeState: String, Codable, Equatable, Hashable, Sendable {
    case active
    case sleeping
}

public struct WorkbenchResumeRecord: Codable, Equatable, Hashable, Sendable {
    public var worktreeId: String
    public var path: String?
    public var branch: String?
    public var agentKind: String?
    public var agentSessionId: String?
    public var lastSummary: String?
    public var sleptAtMs: Int64

    public init(
        worktreeId: String, path: String? = nil, branch: String? = nil,
        agentKind: String? = nil, agentSessionId: String? = nil,
        lastSummary: String? = nil, sleptAtMs: Int64
    ) {
        self.worktreeId = worktreeId
        self.path = path
        self.branch = branch
        self.agentKind = agentKind
        self.agentSessionId = agentSessionId
        self.lastSummary = lastSummary
        self.sleptAtMs = sleptAtMs
    }
}

public struct WorkbenchWorktreeInfo: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String
    public var path: String
    public var head: String?
    public var branch: String?
    public var bare: Bool?
    public var detached: Bool?
    public var locked: Bool?
    public var lockReason: String?
    public var prunable: Bool?
    public var pruneReason: String?
    public var isMain: Bool?
    public var state: WorkbenchWorktreeState
    public var resume: WorkbenchResumeRecord?
}

public struct WorkbenchWorktreeListResponse: Codable, Equatable, Sendable {
    public var repoRoot: String
    public var worktrees: [WorkbenchWorktreeInfo]

    public init(repoRoot: String, worktrees: [WorkbenchWorktreeInfo]) {
        self.repoRoot = repoRoot
        self.worktrees = worktrees
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        repoRoot = try c.decode(String.self, forKey: .repoRoot)
        worktrees = try c.decodeIfPresent([WorkbenchWorktreeInfo].self, forKey: .worktrees) ?? []
    }
}

public struct WorkbenchCreateWorktreeRequest: Codable, Equatable, Sendable {
    public var repoRoot: String
    public var baseDir: String?
    public var worktreePath: String
    public var branch: String
    public var baseRef: String?
    public var useExistingBranch: Bool?
    public var runSetupHook: Bool?
    public var copyFiles: [String]?
    public var apfsCloneDirs: [String]?

    public init(
        repoRoot: String, baseDir: String? = nil, worktreePath: String, branch: String,
        baseRef: String? = nil, useExistingBranch: Bool? = nil, runSetupHook: Bool? = nil,
        copyFiles: [String]? = nil, apfsCloneDirs: [String]? = nil
    ) {
        self.repoRoot = repoRoot
        self.baseDir = baseDir
        self.worktreePath = worktreePath
        self.branch = branch
        self.baseRef = baseRef
        self.useExistingBranch = useExistingBranch
        self.runSetupHook = runSetupHook
        self.copyFiles = copyFiles
        self.apfsCloneDirs = apfsCloneDirs
    }
}

public struct WorkbenchCreateWorktreeResponse: Codable, Equatable, Sendable {
    public var worktree: WorkbenchWorktreeInfo
    public var copiedFiles: [String]?
    public var clonedDirs: [String: String]?
    public var setupHookRan: Bool?
    public var setupOutput: String?
}

public struct WorkbenchSleepWorktreeRequest: Codable, Equatable, Sendable {
    public var repoRoot: String?
    public var id: String?
    public var worktreePath: String?
    public var branch: String?
    public var agentKind: String?
    public var agentSessionId: String?
    public var lastSummary: String?

    public init(
        repoRoot: String? = nil, id: String? = nil, worktreePath: String? = nil,
        branch: String? = nil, agentKind: String? = nil,
        agentSessionId: String? = nil, lastSummary: String? = nil
    ) {
        self.repoRoot = repoRoot
        self.id = id
        self.worktreePath = worktreePath
        self.branch = branch
        self.agentKind = agentKind
        self.agentSessionId = agentSessionId
        self.lastSummary = lastSummary
    }
}

public struct WorkbenchSleepWorktreeResponse: Codable, Equatable, Sendable {
    public var ok: Bool
    public var worktreeId: String
    public var state: WorkbenchWorktreeState
    public var resume: WorkbenchResumeRecord
}

public struct WorkbenchWakeWorktreeRequest: Codable, Equatable, Sendable {
    public var repoRoot: String?
    public var id: String?
    public var worktreePath: String?

    public init(repoRoot: String? = nil, id: String? = nil, worktreePath: String? = nil) {
        self.repoRoot = repoRoot
        self.id = id
        self.worktreePath = worktreePath
    }
}

public struct WorkbenchWakeWorktreeResponse: Codable, Equatable, Sendable {
    public var ok: Bool
    public var worktreeId: String
    public var state: WorkbenchWorktreeState
    public var previousResume: WorkbenchResumeRecord?
}

public struct WorkbenchCloseWorktreeRequest: Codable, Equatable, Sendable {
    public var repoRoot: String
    public var worktreePath: String
    public var baseBranch: String?
    public var force: Bool?
    public var deleteBranch: Bool?
    public var skipArchiveHook: Bool?

    public init(
        repoRoot: String, worktreePath: String, baseBranch: String? = nil,
        force: Bool? = nil, deleteBranch: Bool? = nil, skipArchiveHook: Bool? = nil
    ) {
        self.repoRoot = repoRoot
        self.worktreePath = worktreePath
        self.baseBranch = baseBranch
        self.force = force
        self.deleteBranch = deleteBranch
        self.skipArchiveHook = skipArchiveHook
    }
}

public struct WorkbenchCloseWorktreeResponse: Codable, Equatable, Sendable {
    public var removed: Bool
    public var branchDeleted: Bool?
    public var archiveHookRan: Bool?
    public var archiveHookErr: String?
    public var archiveOutput: String?
    public var dirtyFilesCount: Int?
    public var unmergedCommits: Int?
}

public enum WorkbenchTrustStatus: String, Codable, Equatable, Hashable, Sendable {
    case trusted
    case untrustedNew = "untrusted_new"
    case changed
}

public struct WorkbenchTrustEntry: Codable, Equatable, Hashable, Sendable {
    public var repoRoot: String
    public var sha256: String
    public var trustedAtMs: Int64
}

public struct WorkbenchTrustCheckResult: Codable, Equatable, Hashable, Sendable {
    public var repoRoot: String
    public var status: WorkbenchTrustStatus
    public var currentSha256: String
    public var trustedSha256: String?
    public var trustedAtMs: Int64?
}

public struct WorkbenchAirttyHooksConfig: Codable, Equatable, Hashable, Sendable {
    public var setup: String?
    public var archive: String?
}

public struct WorkbenchAirttyAutoApprovalConfig: Codable, Equatable, Hashable, Sendable {
    public var preset: String
    public var allow: [String]?
    public var ask: [String]?
    public var alwaysEscalate: [String]?
}

public struct WorkbenchAirttyAutopilotConfig: Codable, Equatable, Hashable, Sendable {
    public var autoStartSimple: Bool
    public var autoStartMulti: Bool
    public var maxRetries: Int
    public var maxRunMinutes: Int
}

public struct WorkbenchAirttyConfig: Codable, Equatable, Hashable, Sendable {
    public var version: Int
    public var defaultBranch: String
    public var defaultAgent: String
    public var copyFiles: [String]?
    public var apfsCloneDirs: [String]?
    public var hooks: WorkbenchAirttyHooksConfig
    public var gateRemovalOnArchiveHook: Bool
    public var autoApproval: WorkbenchAirttyAutoApprovalConfig
    public var autopilot: WorkbenchAirttyAutopilotConfig
}

public struct WorkbenchRiskFinding: Codable, Equatable, Hashable, Sendable {
    public var field: String
    public var rule: String
    public var severity: String
    public var code: String
    public var message: String
}

public struct WorkbenchCheckConfigRequest: Codable, Equatable, Sendable {
    public var repoRoot: String
    public init(repoRoot: String) { self.repoRoot = repoRoot }
}

public struct WorkbenchCheckConfigResponse: Codable, Equatable, Sendable {
    public var repoRoot: String
    public var exists: Bool
    public var trust: WorkbenchTrustCheckResult?
    public var config: WorkbenchAirttyConfig?
    public var findings: [WorkbenchRiskFinding]

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        repoRoot = try c.decode(String.self, forKey: .repoRoot)
        exists = try c.decode(Bool.self, forKey: .exists)
        trust = try c.decodeIfPresent(WorkbenchTrustCheckResult.self, forKey: .trust)
        config = try c.decodeIfPresent(WorkbenchAirttyConfig.self, forKey: .config)
        findings = try c.decodeIfPresent([WorkbenchRiskFinding].self, forKey: .findings) ?? []
    }
}

public struct WorkbenchTrustConfigRequest: Codable, Equatable, Sendable {
    public var repoRoot: String
    public var expectedSha256: String?
    public var revoke: Bool?

    public init(repoRoot: String, expectedSha256: String? = nil, revoke: Bool? = nil) {
        self.repoRoot = repoRoot
        self.expectedSha256 = expectedSha256
        self.revoke = revoke
    }
}

public struct WorkbenchTrustConfigResponse: Codable, Equatable, Sendable {
    public var ok: Bool
    public var repoRoot: String
    public var revoked: Bool?
    public var entry: WorkbenchTrustEntry?
}
#endif
