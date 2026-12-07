import Foundation
import Observation

/// Execution-node connectivity tier displayed in the unified Workbench node tree.
enum WorkbenchNodeTier: String, CaseIterable, Equatable, Sendable {
    case local
    case tier1SSH
    case tier2SMLD
    case tier3Mesh

    var badgeLabel: String {
        switch self {
        case .local: return "本地"
        case .tier1SSH: return "T1 SSH"
        case .tier2SMLD: return "T2 SMLD"
        case .tier3Mesh: return "T3 Mesh"
        }
    }

    var detailLabel: String {
        switch self {
        case .local: return "This Mac · 本地直跑"
        case .tier1SSH: return "T1 SSH 零安装"
        case .tier2SMLD: return "T2 SMLD 局域网"
        case .tier3Mesh: return "T3 Mesh 跨网直连"
        }
    }

    var symbolName: String {
        switch self {
        case .local: return "laptopcomputer"
        case .tier1SSH: return "globe"
        case .tier2SMLD: return "wifi"
        case .tier3Mesh: return "point.3.connected.trianglepath.dotted"
        }
    }
}

/// Optional progressive Agent CLI marker attached to a standard native terminal session.
/// Every session remains a native terminal; `agentKind == nil` means a plain shell session.
enum WorkbenchAgentKind: String, CaseIterable, Equatable, Sendable {
    case claude
    case codex
    case gemini
    case agy
    case opencode
    case other

    var displayName: String {
        switch self {
        case .claude: return "Claude Code"
        case .codex: return "Codex CLI"
        case .gemini: return "Gemini CLI"
        case .agy: return "Antigravity (agy)"
        case .opencode: return "OpenCode"
        case .other: return "Agent"
        }
    }

    var shortName: String {
        switch self {
        case .claude: return "Claude"
        case .codex: return "Codex"
        case .gemini: return "Gemini"
        case .agy: return "agy"
        case .opencode: return "OpenCode"
        case .other: return "Agent"
        }
    }
}

/// Canonical turn state surfaced progressively inside terminal rows and status pills.
enum WorkbenchTurnState: String, Equatable, Sendable {
    case idle
    case working
    case waitingApproval
    case waitingInput
    case completed
    case failed
}

/// Tiered auto-approval policy tier (N8): Tier C MUST NEVER offer workspace-wide auto-allow.
enum WorkbenchRiskTier: String, CaseIterable, Equatable, Sendable {
    case tierA = "A"
    case tierB = "B"
    case tierC = "C"

    var badgeTitle: String {
        switch self {
        case .tierA: return "Tier A"
        case .tierB: return "Tier B"
        case .tierC: return "Tier C · 高危"
        }
    }

    var allowsWorkspaceGrant: Bool {
        self != .tierC
    }
}

enum WorkbenchApprovalDecision: Equatable, Sendable {
    case allowOnce
    case allowWorkspace
    case deny
}

struct WorkbenchPendingApproval: Identifiable, Equatable, Sendable {
    let id: String
    let sessionID: UUID
    let nodeID: UUID
    let nodeTitle: String
    let agentKind: WorkbenchAgentKind
    let toolName: String
    let commandPreview: String
    let targetPath: String?
    let riskTier: WorkbenchRiskTier
    let createdAt: Date
    let expiresAt: Date

    var allowsWorkspaceGrant: Bool { riskTier.allowsWorkspaceGrant }

    var workspaceRuleKey: String {
        "\(nodeID.uuidString):\(agentKind.rawValue):\(toolName.lowercased())"
    }

    func remainingSeconds(at now: Date) -> Int {
        max(0, Int(ceil(expiresAt.timeIntervalSince(now))))
    }

    func formattedCountdown(at now: Date) -> String {
        let total = remainingSeconds(at: now)
        if total <= 0 { return "0:00" }
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

/// One unified terminal session item (always a native terminal, with optional progressive agent fields).
struct WorkbenchSessionItem: Identifiable, Equatable, Sendable {
    let id: UUID
    let nodeID: UUID
    let title: String
    let directory: String
    let statusText: String
    let isConnected: Bool
    let isDetached: Bool
    let hasUnreadOutput: Bool
    let isLocalScaffold: Bool
    let launchCommand: String?
    let agentKind: WorkbenchAgentKind?
    let turnState: WorkbenchTurnState
    let pendingApproval: WorkbenchPendingApproval?
}

/// One execution node in the unified sidebar tree (`This Mac` is always pinned at index 0).
struct WorkbenchNodeItem: Identifiable, Equatable, Sendable {
    /// Stable UUID representing `This Mac` as a first-class local execution node.
    static let localMacNodeID = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!

    let id: UUID
    let serverID: UUID?
    let name: String
    let subtitle: String
    let tier: WorkbenchNodeTier
    let isLocal: Bool
    let isOnline: Bool
    let cpuPercent: Double?
    let rttMillis: Int?
    let sessions: [WorkbenchSessionItem]

    var pendingApprovalCount: Int {
        sessions.filter { $0.pendingApproval != nil || $0.turnState == .waitingApproval }.count
    }
}

/// Tabs in the collapsible right-hand `CompanionDrawer`.
enum WorkbenchCompanionTab: String, CaseIterable, Identifiable, Equatable, Sendable {
    case files
    case diff
    case sourceControl
    case checks
    case telemetry
    case timeline

    var id: String { rawValue }

    var title: String {
        switch self {
        case .files: return "文件"
        case .diff: return "Diff"
        case .sourceControl: return "Git / PR"
        case .checks: return "CI 检查"
        case .telemetry: return "遥测"
        case .timeline: return "时间线"
        }
    }

    var symbolName: String {
        switch self {
        case .files: return "folder"
        case .diff: return "doc.text.magnifyingglass"
        case .sourceControl: return "arrow.triangle.branch"
        case .checks: return "checklist"
        case .telemetry: return "waveform.path.ecg"
        case .timeline: return "list.bullet.indent"
        }
    }

    var shortcutDigit: Int {
        switch self {
        case .files: return 1
        case .diff: return 2
        case .sourceControl: return 3
        case .checks: return 4
        case .telemetry: return 5
        case .timeline: return 6
        }
    }
}
