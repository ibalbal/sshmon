import Foundation
import Observation
import SSHMonCore

/// Unified `⌘T` command presets — zero AI vs Terminal mode split.
enum WorkbenchCommandPreset: String, CaseIterable, Identifiable, Equatable, Sendable {
    case loginShell
    case claudeCode
    case codexCLI
    case geminiCLI
    case antigravity
    case openCode
    case custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .loginShell: return "Login Shell"
        case .claudeCode: return "Claude Code"
        case .codexCLI: return "Codex CLI"
        case .geminiCLI: return "Gemini CLI"
        case .antigravity: return "Antigravity (agy)"
        case .openCode: return "OpenCode"
        case .custom: return "自定义命令"
        }
    }

    var subtitle: String {
        switch self {
        case .loginShell: return "交互式默认 Shell"
        case .claudeCode: return "claude"
        case .codexCLI: return "codex"
        case .geminiCLI: return "gemini"
        case .antigravity: return "agy"
        case .openCode: return "opencode"
        case .custom: return "在终端中执行指定命令"
        }
    }

    var defaultCommand: String? {
        switch self {
        case .loginShell: return nil
        case .claudeCode: return "claude"
        case .codexCLI: return "codex"
        case .geminiCLI: return "gemini"
        case .antigravity: return "agy"
        case .openCode: return "opencode"
        case .custom: return nil
        }
    }

    var symbolName: String {
        switch self {
        case .loginShell: return "terminal"
        case .claudeCode: return "sparkles"
        case .codexCLI: return "chevron.left.forwardslash.chevron.right"
        case .geminiCLI: return "diamond"
        case .antigravity: return "bolt.circle"
        case .openCode: return "command"
        case .custom: return "text.cursor"
        }
    }

    var agentKind: WorkbenchAgentKind? {
        switch self {
        case .loginShell, .custom: return nil
        case .claudeCode: return .claude
        case .codexCLI: return .codex
        case .geminiCLI: return .gemini
        case .antigravity: return .agy
        case .openCode: return .opencode
        }
    }
}

struct WorkbenchLaunchRequest: Equatable, Sendable {
    var nodeID: UUID
    var directory: String
    var preset: WorkbenchCommandPreset
    var customCommand: String

    var normalizedDirectory: String {
        directory.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var resolvedCommand: String? {
        switch preset {
        case .custom:
            let trimmed = customCommand.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        default:
            return preset.defaultCommand
        }
    }
}

/// Pure `@Observable` state container for the unified macOS `Sidebar | MainStage | CompanionDrawer` shell.
@MainActor
@Observable
final class WorkbenchState {
    var selectedNodeID: UUID = WorkbenchNodeItem.localMacNodeID
    var selectedSessionID: UUID?
    var sidebarVisible = true
    var companionVisible = false
    var companionTab: WorkbenchCompanionTab = .files
    var inboxExpanded = false
    var expandedNodeIDs: Set<UUID> = [WorkbenchNodeItem.localMacNodeID]
    var quickLauncherPresented = false
    var quickLauncherNodeID: UUID = WorkbenchNodeItem.localMacNodeID
    var auditSheetPresented = false
    var autopilotVisible = false
    var worktreeSheetPresented = false
    var pendingTrustConfigDraft: AirttyConfigTrustDraft?
    var activeQuotaSnapshot: AgentQuotaSnapshot?
    var autoApprovedCount = 0
    var auditEntries: [CanonicalApprovalEnvelope] = []
    var isBrokerAuthoritative = false
    var brokerConnected = false
    var brokerLastError: String?
    var localPTYRevision = 0
    var pendingApprovals: [WorkbenchPendingApproval] = []
    var localSessions: [WorkbenchSessionItem] = []
    var workspaceAllowedRules: Set<String> = []
    var lastLaunchNotice: String?

    @ObservationIgnored var windowController: WorkbenchWindowController?
    @ObservationIgnored var localPTYSessions: [UUID: LocalPTYSession] = [:]
    @ObservationIgnored var brokerCoordinator: WorkbenchBrokerCoordinator?
    @ObservationIgnored var diffReviewStore: DiffReviewStore?
    @ObservationIgnored var sourceControlStore: SourceControlStore?
    @ObservationIgnored var autopilotStore: AutopilotWorkbenchStore?
    @ObservationIgnored var worktreeStore: WorktreeWorkbenchStore?
    @ObservationIgnored var orchestrationStore: OrchestrationWorkbenchStore?
    @ObservationIgnored var ecosystemStore: EcosystemWorkbenchStore?
    @ObservationIgnored var defaultHooksInstalled = false
    /// Tracks the remote `SSHTerminalSession.id` currently presented inside `WorkbenchWindow`
    /// so `isPresented` transitions stay atomic on session switch, close, and reopen.
    @ObservationIgnored var presentedRemoteSessionID: UUID?
    /// Tracks the server ID whose `SSHSFTPSession` is currently presented inside `CompanionDrawer`.
    @ObservationIgnored var presentedSFTPHostID: UUID?
    /// M1a Wave 2 plug-in point: spawn a live local `This Mac` PTY (via `airtty-netd` `c.sock`
    /// Multi-Attach / direct `LocalProcessTerminalView`) instead of creating a scaffold entry.
    @ObservationIgnored var onSpawnLocalPTYSession: ((WorkbenchLaunchRequest) -> UUID?)?
    /// M1a Wave 2 plug-in point: forward approval resolution to the loopback Approval Broker.
    @ObservationIgnored var onResolveApproval: ((WorkbenchPendingApproval, WorkbenchApprovalDecision) -> Void)?
}
