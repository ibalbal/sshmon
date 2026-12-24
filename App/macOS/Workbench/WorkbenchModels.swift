import Foundation
import Observation
import SSHMonCore

/// Legacy Autopilot and Worktree task metadata, removed with those modules in P4-00.
enum WorkbenchNodeTier: String, CaseIterable, Equatable, Sendable {
    case local
    case tier1SSH
    case tier2SMLD
    case tier3Mesh

    var badgeLabel: String {
        switch self {
        case .local: return "本地"
        case .tier1SSH: return "SSH"
        case .tier2SMLD: return "局域网"
        case .tier3Mesh: return "直连"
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

    var canonicalKind: CanonicalAgentKind {
        switch self {
        case .claude: return .claude
        case .codex: return .codex
        case .gemini: return .gemini
        case .agy: return .agy
        case .opencode: return .opencode
        case .other: return .other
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

/// Tiered auto-approval policy tier: Tier C MUST NEVER offer workspace-wide auto-allow.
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

/// Who asked the broker: a terminal pane, or a Bot's own CLI run (which names itself).
enum WorkbenchAgentRequester: Hashable, Sendable {
    case pane(TerminalPaneID)
    case bot(UUID)

    var paneID: TerminalPaneID? {
        if case .pane(let id) = self { return id }
        return nil
    }
}

struct WorkbenchPendingApproval: Identifiable, Equatable, Sendable {
    let id: String
    let requester: WorkbenchAgentRequester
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
    /// The tab this row stands for.
    let id: TerminalTabID
    let nodeID: UUID
    let title: String
    let directory: String
    let statusText: String
    let isConnected: Bool
    let isDetached: Bool
    let hasUnreadOutput: Bool
    let launchCommand: String?
    let agentKind: WorkbenchAgentKind?
    let turnState: WorkbenchTurnState
    let pendingApproval: WorkbenchPendingApproval?
    var hasCompletedUnreadTask: Bool = false
    var isOffline: Bool = false
    var isDemoPreview: Bool = false

    var isWaitingApproval: Bool {
        pendingApproval != nil || turnState == .waitingApproval
    }

    var isCompletedUnread: Bool {
        !isWaitingApproval && turnState != .working && (turnState == .completed || hasCompletedUnreadTask)
    }

    var localizedStatusLabel: String {
        if isDemoPreview { return "预览" }
        if isWaitingApproval { return "等待审批" }
        if turnState == .working { return "运行中" }
        if isCompletedUnread { return "已完成" }
        if isOffline || turnState == .failed { return "已断开" }
        return isConnected ? "空闲" : "未连接"
    }

    /// Deterministic rank for default `按状态` sidebar sorting:
    /// `waitingApproval` (0) → `working` (1) → `completed` unread (2) → `waitingInput` (3) → `failed` (4) → `idle` (5).
    var statusSortRank: Int {
        if isWaitingApproval { return 0 }
        if turnState == .working { return 1 }
        if isCompletedUnread { return 2 }
        if turnState == .waitingInput { return 3 }
        if turnState == .failed || isOffline { return 4 }
        return 5
    }
}

/// One execution node in the flat sidebar host directory (`This Mac` is always pinned at index 0).
struct WorkbenchNodeItem: Identifiable, Equatable, Sendable {
    /// Stable UUID representing `This Mac` as a first-class local execution node.
    static let localMacNodeID = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!

    let id: UUID
    let serverID: UUID?
    let name: String
    let subtitle: String
    let isLocal: Bool
    let isOnline: Bool
    let cpuPercent: Double?
    let sessions: [WorkbenchSessionItem]
    var username: String = ""
    var isPeerDirect: Bool = false
    var isJump: Bool = false
    var isMeshNode: Bool = false
    var routeSource = AirTTYRouteBadgeSource.host(sessions: [], isMesh: false, peerRoute: nil)
    var hasAlert: Bool = false

    var pendingApprovalCount: Int {
        sessions.filter(\.isWaitingApproval).count
    }

    /// Calm semantic SF Symbol representing this infrastructure node (sprites live strictly on Bots).
    var nodeSymbolName: String {
        if isLocal { return "laptopcomputer" }
        if isPeerDirect { return "point.3.connected.trianglepath.dotted" }
        if isJump || isMeshNode { return "network" }
        return "server.rack"
    }

    var landingSubtitle: String {
        if isLocal { return subtitle.isEmpty ? "localhost" : subtitle }
        let endpoint = username.isEmpty ? subtitle : "\(username)@\(subtitle)"
        return [endpoint, isOnline ? "在线" : "离线"].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

/// Sort mode for the flat top-level `会话` (Active Sessions) group in `WorkbenchSidebarView`.
enum WorkbenchSessionSortMode: String, CaseIterable, Equatable, Sendable {
    case byStatus
    case byNode

    var title: String {
        switch self {
        case .byStatus: return "按状态"
        case .byNode: return "按机器"
        }
    }

    var symbolName: String {
        switch self {
        case .byStatus: return "line.3.horizontal.decrease"
        case .byNode: return "server.rack"
        }
    }

    var next: WorkbenchSessionSortMode {
        self == .byStatus ? .byNode : .byStatus
    }
}

/// One flat session row entry pairing a `WorkbenchSessionItem` with its hosting `WorkbenchNodeItem`.
struct WorkbenchSidebarSessionEntry: Identifiable, Equatable, Sendable {
    let session: WorkbenchSessionItem
    let node: WorkbenchNodeItem

    var id: TerminalTabID { session.id }

    var compactSingleLineTitle: String {
        let cmd = session.launchCommand?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let title = session.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let dir = session.directory.trimmingCharacters(in: .whitespacesAndNewlines)
        let detail: String
        if !title.isEmpty && title != node.name {
            detail = title
        } else if !cmd.isEmpty {
            detail = cmd
        } else if !dir.isEmpty {
            detail = dir
        } else {
            return node.name
        }
        return "\(node.name) · \(detail)"
    }

    var compactSubtitle: String {
        let dir = session.directory.trimmingCharacters(in: .whitespacesAndNewlines)
        if !dir.isEmpty {
            return "\(node.name) · \(dir)"
        }
        return node.name
    }
}

enum WorkbenchSidebarOrdering {
    /// Produces the flat 1-level standalone terminal list (zero tree indentation),
    /// excluding Bot-owned sessions by default so Bots never spam the `终端` section.
    static func sortedSessions(
        from nodes: [WorkbenchNodeItem],
        excludingSessionIDs: Set<TerminalTabID> = [],
        mode: WorkbenchSessionSortMode
    ) -> [WorkbenchSidebarSessionEntry] {
        let indexed: [(nodeIndex: Int, sessionIndex: Int, entry: WorkbenchSidebarSessionEntry)] = nodes.enumerated().flatMap { nodeIdx, node in
            node.sessions.enumerated().compactMap { sessIdx, session in
                guard !excludingSessionIDs.contains(session.id) else { return nil }
                return (nodeIdx, sessIdx, WorkbenchSidebarSessionEntry(session: session, node: node))
            }
        }
        switch mode {
        case .byNode:
            return indexed.map(\.entry)
        case .byStatus:
            return indexed.sorted { lhs, rhs in
                let lRank = lhs.entry.session.statusSortRank
                let rRank = rhs.entry.session.statusSortRank
                if lRank != rRank { return lRank < rRank }
                if lhs.nodeIndex != rhs.nodeIndex { return lhs.nodeIndex < rhs.nodeIndex }
                return lhs.sessionIndex < rhs.sessionIndex
            }.map(\.entry)
        }
    }
}

/// Tabs in the collapsible right-hand `WorkbenchCompanionDrawerView`.
/// Strictly filtered by node capability so zero unavailable placeholders appear.
enum WorkbenchCompanionTab: String, CaseIterable, Identifiable, Equatable, Sendable {
    case files
    case diff
    case sourceControl
    case checks
    case telemetry
    case timeline

    var id: String { rawValue }

    /// 3 contextual tabs for remote SSH / Mesh Direct nodes.
    static let remoteTabs: [WorkbenchCompanionTab] = [.files, .telemetry, .timeline]
    /// 4 contextual tabs for local `This Mac` node.
    static let localTabs: [WorkbenchCompanionTab] = [.diff, .sourceControl, .checks, .timeline]

    static func visibleTabs(isLocal: Bool) -> [WorkbenchCompanionTab] {
        isLocal ? localTabs : remoteTabs
    }

    static func normalizedTab(_ current: WorkbenchCompanionTab, isLocal: Bool) -> WorkbenchCompanionTab {
        let allowed = visibleTabs(isLocal: isLocal)
        return allowed.contains(current) ? current : (allowed.first ?? .timeline)
    }

    static func tab(forShortcutDigit digit: Int, isLocal: Bool) -> WorkbenchCompanionTab? {
        let allowed = visibleTabs(isLocal: isLocal)
        let index = digit - 1
        guard allowed.indices.contains(index) else { return nil }
        return allowed[index]
    }

    var title: String {
        switch self {
        case .files: return "文件"
        case .diff: return "Diff"
        case .sourceControl: return "Git"
        case .checks: return "CI"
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

    func shortcutDigit(isLocal: Bool) -> Int? {
        guard let idx = Self.visibleTabs(isLocal: isLocal).firstIndex(of: self) else { return nil }
        return idx + 1
    }

    var shortcutDigit: Int {
        switch self {
        case .files: return 1
        case .diff: return 1
        case .sourceControl: return 2
        case .checks: return 3
        case .telemetry: return 2
        case .timeline: return 3
        }
    }
}
