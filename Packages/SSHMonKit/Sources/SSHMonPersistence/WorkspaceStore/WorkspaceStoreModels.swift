import Foundation

public enum WorkspaceStoreError: Error, LocalizedError, Sendable, Equatable {
    case closed
    case invalidInput(String)
    case unsupportedSchemaVersion(Int32)
    case foreignKeyViolation
    case uniqueConstraintViolation
    case checkConstraintViolation
    case database(Int32, String)

    public var errorDescription: String? {
        switch self {
        case .closed:
            return "工作区数据库已关闭。"
        case .invalidInput(let detail):
            return "工作区数据参数无效：\(detail)"
        case .unsupportedSchemaVersion(let version):
            return "工作区数据库版本过高（v\(version)），当前版本无法降级读取。"
        case .foreignKeyViolation:
            return "工作区数据引用了不存在的关联记录。"
        case .uniqueConstraintViolation:
            return "工作区数据违反唯一性约束。"
        case .checkConstraintViolation:
            return "工作区数据违反字段取值约束。"
        case .database(let code, let message):
            return "工作区数据库错误（SQLite \(code)）：\(message)"
        }
    }
}

public struct WorkspaceMigrationRecord: Equatable, Sendable {
    public let version: Int32
    public let name: String
    public let appliedAt: Date

    public init(version: Int32, name: String, appliedAt: Date) {
        self.version = version
        self.name = name
        self.appliedAt = appliedAt
    }
}

public enum WorkspaceNodeKind: String, Codable, Equatable, Hashable, CaseIterable, Sendable {
    case local
    case ssh
    case mesh
    case jump
}

public enum WorkspaceNodeTier: String, Codable, Equatable, Hashable, CaseIterable, Sendable {
    case zeroInstallSSH = "zero_install_ssh"
    case lanSMLD = "lan_smld"
    case meshNetd = "mesh_netd"
}

public struct WorkspaceNodeRecord: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    public var displayName: String
    public var kind: WorkspaceNodeKind
    public var tier: WorkspaceNodeTier
    public var isDefaultLocal: Bool
    public var host: String
    public var port: Int
    public var username: String
    public var meshPeerNodeID: String?
    public var jumpNodeID: String?
    public var capabilities: [String]
    public var selfPolicySignedJSON: String?
    public var maxConcurrentAgents: Int
    public var lastSeenAt: Date?
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: String,
        displayName: String,
        kind: WorkspaceNodeKind,
        tier: WorkspaceNodeTier,
        isDefaultLocal: Bool = false,
        host: String = "",
        port: Int = 22,
        username: String = "",
        meshPeerNodeID: String? = nil,
        jumpNodeID: String? = nil,
        capabilities: [String] = [],
        selfPolicySignedJSON: String? = nil,
        maxConcurrentAgents: Int = 4,
        lastSeenAt: Date? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.displayName = displayName
        self.kind = kind
        self.tier = tier
        self.isDefaultLocal = isDefaultLocal
        self.host = host
        self.port = port
        self.username = username
        self.meshPeerNodeID = meshPeerNodeID
        self.jumpNodeID = jumpNodeID
        self.capabilities = capabilities
        self.selfPolicySignedJSON = selfPolicySignedJSON
        self.maxConcurrentAgents = maxConcurrentAgents
        self.lastSeenAt = lastSeenAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public enum WorkspaceAgentKind: String, Codable, Equatable, Hashable, CaseIterable, Sendable {
    case none
    case claude
    case codex
    case gemini
    case agy
    case opencode
    case other
}

public struct WorkspaceProjectRecord: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    public var nodeID: String
    public var name: String
    public var rootPath: String
    public var defaultBranch: String
    public var defaultAgent: WorkspaceAgentKind
    public var trustedConfigSHA256: String?
    public var trustedConfigApprovedAt: Date?
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: String,
        nodeID: String,
        name: String,
        rootPath: String,
        defaultBranch: String = "main",
        defaultAgent: WorkspaceAgentKind = .none,
        trustedConfigSHA256: String? = nil,
        trustedConfigApprovedAt: Date? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.nodeID = nodeID
        self.name = name
        self.rootPath = rootPath
        self.defaultBranch = defaultBranch
        self.defaultAgent = defaultAgent
        self.trustedConfigSHA256 = trustedConfigSHA256
        self.trustedConfigApprovedAt = trustedConfigApprovedAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public enum WorkspaceState: String, Codable, Equatable, Hashable, CaseIterable, Sendable {
    case sleep
    case active
    case archived
}

public struct WorkspaceRecord: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    public var projectID: String
    public var nodeID: String
    public var parentWorkspaceID: String?
    public var title: String
    public var branch: String
    public var worktreePath: String
    public var baseCommit: String?
    public var state: WorkspaceState
    public var source: String
    public var permissionMode: String
    public var resumeRecordJSON: String?
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: String,
        projectID: String,
        nodeID: String,
        parentWorkspaceID: String? = nil,
        title: String,
        branch: String,
        worktreePath: String,
        baseCommit: String? = nil,
        state: WorkspaceState = .active,
        source: String = "manual",
        permissionMode: String = "approve_first",
        resumeRecordJSON: String? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.projectID = projectID
        self.nodeID = nodeID
        self.parentWorkspaceID = parentWorkspaceID
        self.title = title
        self.branch = branch
        self.worktreePath = worktreePath
        self.baseCommit = baseCommit
        self.state = state
        self.source = source
        self.permissionMode = permissionMode
        self.resumeRecordJSON = resumeRecordJSON
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public enum WorkspaceIntegrationTier: String, Codable, Equatable, Hashable, CaseIterable, Sendable {
    case raw
    case l1BlockingAPI = "l1_blocking_api"
    case l2ReadonlyEvent = "l2_readonly_event"
    case l3ScreenProbe = "l3_screen_probe"
}

public enum WorkspaceTurnState: String, Codable, Equatable, Hashable, CaseIterable, Sendable {
    case none
    case idle
    case working
    case waitingInput = "waiting_input"
    case waitingApproval = "waiting_approval"
    case completed
    case failed
    case exited
}

public enum WorkspaceConnectionState: String, Codable, Equatable, Hashable, CaseIterable, Sendable {
    case attached
    case detachedAlive = "detached_alive"
    case reconnecting
    case hostOffline = "host_offline"
    case exited
}

public struct WorkspaceSessionRecord: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    public var ptySessionID: String
    public var workspaceID: String?
    public var nodeID: String
    public var title: String
    public var cwd: String
    public var agentKind: WorkspaceAgentKind
    public var integrationTier: WorkspaceIntegrationTier
    public var turnState: WorkspaceTurnState
    public var connState: WorkspaceConnectionState
    public var tmuxLocator: String?
    public var receivedBytes: UInt64
    public var ringCapacityBytes: Int
    public var exitCode: Int?
    public var detachedAt: Date?
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: String,
        ptySessionID: String,
        workspaceID: String? = nil,
        nodeID: String,
        title: String,
        cwd: String = "",
        agentKind: WorkspaceAgentKind = .none,
        integrationTier: WorkspaceIntegrationTier = .raw,
        turnState: WorkspaceTurnState = .none,
        connState: WorkspaceConnectionState = .attached,
        tmuxLocator: String? = nil,
        receivedBytes: UInt64 = 0,
        ringCapacityBytes: Int = 262_144,
        exitCode: Int? = nil,
        detachedAt: Date? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.ptySessionID = ptySessionID
        self.workspaceID = workspaceID
        self.nodeID = nodeID
        self.title = title
        self.cwd = cwd
        self.agentKind = agentKind
        self.integrationTier = integrationTier
        self.turnState = turnState
        self.connState = connState
        self.tmuxLocator = tmuxLocator
        self.receivedBytes = receivedBytes
        self.ringCapacityBytes = ringCapacityBytes
        self.exitCode = exitCode
        self.detachedAt = detachedAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}
