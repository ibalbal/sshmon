import SSHMonShared
import CoreGraphics
import Foundation
import Observation
import SSHMonCore

/// Unified command launcher presets (`⌥⌘T`) — zero AI vs Terminal mode split.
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

    var shortTitle: String {
        switch self {
        case .loginShell: return "Shell"
        case .claudeCode: return "Claude"
        case .codexCLI: return "Codex"
        case .geminiCLI: return "Gemini"
        case .antigravity: return "agy"
        case .openCode: return "OpenCode"
        case .custom: return "自定义"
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

/// Active main-stage view mode when a `WorkbenchBot` is selected.
enum WorkbenchBotStageMode: Equatable, Hashable, Sendable {
    case conversation
    case terminal(UUID)

    var terminalSessionID: UUID? {
        if case .terminal(let id) = self { return id }
        return nil
    }

    var isConversation: Bool {
        if case .conversation = self { return true }
        return false
    }
}

/// Shared across all workbench windows for the lifetime of one AppModel.
@MainActor
@Observable
final class WorkbenchAppState {
    /// Cached once without calling blocking `Host.current()` mDNS resolution on `@MainActor`.
    static let cachedLocalHostSubtitle: String = {
        let hostName = ProcessInfo.processInfo.hostName.trimmingCharacters(in: .whitespacesAndNewlines)
        return hostName.isEmpty ? "localhost" : hostName
    }()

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

    var localTabs: [UUID: TerminalSplitContainer<LocalPTYSession>] = [:]
    var localPTYSessions: [UUID: LocalPTYSession] {
        Dictionary(uniqueKeysWithValues: localTabs.values.flatMap { $0.panes }.map { ($0.id, $0) })
    }

    /// The tab holding a pane. Tabs are looked up by their own identity in `localTabs`;
    /// a tab ID never names one of its panes.
    func localTab(containingPane paneID: UUID) -> TerminalSplitContainer<LocalPTYSession>? {
        localTabs.values.first { $0.contains(paneID) }
    }

    /// The session a bot binds for the requester that reported an event or asked for
    /// approval: a local pane's tab. Broker requests come only from local panes and
    /// bots, and a bot names itself.
    func boundSessionID(forPane paneID: UUID) -> UUID {
        localTab(containingPane: paneID)?.id ?? paneID
    }

    /// The requesters whose approvals belong to a bot: the panes of its local tabs and
    /// the bot itself.
    func paneIDs(boundTo bot: WorkbenchBot) -> Set<UUID> {
        Set(bot.sessionIDs.flatMap { localTabs[$0]?.leafIDs ?? [] } + [bot.id])
    }
    @ObservationIgnored var brokerCoordinator: WorkbenchBrokerCoordinator?
    @ObservationIgnored var diffReviewStore: DiffReviewStore?
    let sourceControlStore = SourceControlStore()
    let autopilotStore = AutopilotWorkbenchStore()
    @ObservationIgnored var worktreeStore: WorktreeWorkbenchStore?
    @ObservationIgnored var orchestrationStore: OrchestrationWorkbenchStore?
    @ObservationIgnored var ecosystemStore: EcosystemWorkbenchStore?
    @ObservationIgnored var botStore: WorkbenchBotStore?
    @ObservationIgnored var quotaCoordinator: WorkbenchQuotaCoordinator?
    @ObservationIgnored var defaultHooksInstalled = false
    /// Optional plug-in point to spawn a local `This Mac` PTY session.
    @ObservationIgnored var onSpawnLocalPTYSession: ((WorkbenchLaunchRequest) -> UUID?)?
    /// Optional plug-in point to forward approval resolution to the loopback Approval Broker.
    @ObservationIgnored var onResolveApproval: ((WorkbenchPendingApproval, WorkbenchApprovalDecision) -> Void)?


}

/// Selection, presentation and layout belong to a single window.
@MainActor
@Observable
final class WorkbenchState {
    let app: WorkbenchAppState

    init(app: WorkbenchAppState) {
        self.app = app
    }

    @ObservationIgnored var autopilotPanel: AutopilotPanelState?
    @ObservationIgnored var ecosystemPanel: EcosystemPanelState?
    @ObservationIgnored var worktreePanel: WorktreePanelState?
    @ObservationIgnored var diffReviewPanel: DiffReviewPanelState?
    @ObservationIgnored var sourceControlPanel: SourceControlPanelState?
    @ObservationIgnored var orchestrationPanel: OrchestrationPanelState?

    var selectedBotID: UUID?
    var botStageMode: WorkbenchBotStageMode = .conversation
    var botSplitTerminalVisible = false
    var createBotSheetPresented = false
    var createBotInitialNodeID: UUID = WorkbenchNodeItem.localMacNodeID
    var createBotInitialDirectory: String = "~"
    var botDirectoryEditTargetID: UUID?
    var selectedNodeID: UUID = WorkbenchNodeItem.localMacNodeID
    var selectedSessionID: UUID?
    var sidebarVisible = true
    var companionVisible = false
    var companionTab: WorkbenchCompanionTab = .diff
    var sidebarWidth: CGFloat = WorkbenchLayoutMetrics.sidebarDefaultWidth
    var inspectorWidth: CGFloat = WorkbenchLayoutMetrics.inspectorDefaultWidth
    var inspectorDiffWidth: CGFloat = WorkbenchLayoutMetrics.inspectorDiffDefaultWidth
    /// Measured width of the main stage column, written exclusively by the stage view's GeometryReader.
    /// Zero until initial layout completes; `WorkbenchStageResolution` reads only this value.
    var stageWidth: CGFloat = 0
    var sessionSortMode: WorkbenchSessionSortMode = .byStatus
    var isFullScreen = false
    var inboxExpanded = true
    var expandedNodeIDs: Set<UUID> = [WorkbenchNodeItem.localMacNodeID]
    var quickLauncherPresented = false
    var quickLauncherNodeID: UUID = WorkbenchNodeItem.localMacNodeID
    var accountSheetPresented = false
    var quotaPopoverPresented = false
    var botComposerVisible = true
    var terminalCmdKBarVisible = false
    var pinTerminalAIBar = false
    var botComposerFocusRevision = 0
    var botRenameTargetID: UUID?
    var auditSheetPresented = false
    var autopilotVisible = false
    var worktreeSheetPresented = false
    var sandboxSheetPresented = false
    var governanceSheetPresented = false
    var pendingTrustConfigDraft: AirttyConfigTrustDraft?
    var lastLaunchNotice: String?

    @ObservationIgnored var lastWindowWidth: CGFloat = 1180
    @ObservationIgnored var layoutLoaded = false
    /// Tracks the remote `SSHTerminalSession.id` currently presented inside this window
    /// so `isPresented` transitions stay atomic on session switch, close, and reopen.
    @ObservationIgnored var presentedRemoteSessionID: UUID?
    /// Tracks the server ID whose `SSHSFTPSession` is currently presented inside the inspector.
    @ObservationIgnored var presentedSFTPHostID: UUID?

    var preferredInspectorWidth: CGFloat {
        companionTab == .diff ? inspectorDiffWidth : inspectorWidth
    }

    func setPreferredInspectorWidth(_ width: CGFloat) {
        let clamped = WorkbenchLayoutMetrics.clampInspectorWidth(width)
        if companionTab == .diff {
            inspectorDiffWidth = clamped
        } else {
            inspectorWidth = clamped
        }
    }

    func resetInspectorWidth() {
        if companionTab == .diff {
            inspectorDiffWidth = WorkbenchLayoutMetrics.inspectorDiffDefaultWidth
        } else {
            inspectorWidth = WorkbenchLayoutMetrics.inspectorDefaultWidth
        }
    }

    func resetSidebarWidth() {
        sidebarWidth = WorkbenchLayoutMetrics.sidebarDefaultWidth
    }

    func updateStageWidth(_ width: CGFloat) {
        let normalized: CGFloat = (width.isFinite && width > 0) ? width : 0
        if stageWidth != normalized {
            stageWidth = normalized
        }
    }

    /// Toggles sidebar while enforcing narrow-window (`< 960pt`) mutual exclusion with the inspector.
    func setSidebarVisible(_ visible: Bool, windowWidth: CGFloat? = nil) {
        let width = windowWidth ?? lastWindowWidth
        if visible {
            let minBoth = WorkbenchLayoutMetrics.sidebarMinWidth
                + WorkbenchLayoutMetrics.inspectorMinWidth
                + WorkbenchLayoutMetrics.minimumTerminalWidth
                + 2 * WorkbenchLayoutMetrics.dividerWidth
            if companionVisible && (width < WorkbenchLayoutMetrics.narrowMutexThreshold || width < minBoth) {
                companionVisible = false
            }
        }
        sidebarVisible = visible
    }

    /// Toggles right inspector while enforcing narrow-window (`< 960pt`) mutual exclusion with the sidebar.
    func setCompanionVisible(_ visible: Bool, windowWidth: CGFloat? = nil) {
        let width = windowWidth ?? lastWindowWidth
        if visible {
            let minBoth = WorkbenchLayoutMetrics.sidebarMinWidth
                + WorkbenchLayoutMetrics.inspectorMinWidth
                + WorkbenchLayoutMetrics.minimumTerminalWidth
                + 2 * WorkbenchLayoutMetrics.dividerWidth
            if sidebarVisible && (width < WorkbenchLayoutMetrics.narrowMutexThreshold || width < minBoth) {
                sidebarVisible = false
            }
        }
        companionVisible = visible
    }

    /// Auto-collapses inspector first, then sidebar, if shrinking the window cannot keep terminal `>= 420pt`.
    func enforceNarrowWindowSafety(for windowWidth: CGFloat) {
        guard windowWidth.isFinite, windowWidth > 0 else { return }
        lastWindowWidth = windowWidth
        let resolved = WorkbenchLayoutMetrics.resolveColumns(
            windowWidth: windowWidth,
            sidebarVisible: sidebarVisible,
            inspectorVisible: companionVisible,
            preferredSidebar: sidebarWidth,
            preferredInspector: preferredInspectorWidth
        )
        if companionVisible != resolved.showInspector {
            companionVisible = resolved.showInspector
        }
        if sidebarVisible != resolved.showSidebar {
            sidebarVisible = resolved.showSidebar
        }
    }

    /// Ensures `companionTab` always matches a valid tab for the current node capability.
    func reconcileCompanionTab(isLocal: Bool) {
        let valid = WorkbenchCompanionTab.normalizedTab(companionTab, isLocal: isLocal)
        if companionTab != valid {
            companionTab = valid
        }
    }

    func loadPersistedLayoutIfNeeded(from defaults: AirTTYPreferences, isDemo: Bool) {
        guard !layoutLoaded else { return }
        layoutLoaded = true
        guard !isDemo else { return }
        if let savedSide = defaults.object(forKey: WorkbenchLayoutMetrics.sidebarWidthDefaultsKey) as? Double {
            sidebarWidth = WorkbenchLayoutMetrics.clampSidebarWidth(CGFloat(savedSide))
        }
        if let savedInsp = defaults.object(forKey: WorkbenchLayoutMetrics.inspectorWidthDefaultsKey) as? Double {
            inspectorWidth = WorkbenchLayoutMetrics.clampInspectorWidth(CGFloat(savedInsp))
        }
        if let savedDiff = defaults.object(forKey: WorkbenchLayoutMetrics.inspectorDiffWidthDefaultsKey) as? Double {
            inspectorDiffWidth = WorkbenchLayoutMetrics.clampInspectorWidth(CGFloat(savedDiff))
        }
        if let rawSort = defaults.string(forKey: WorkbenchLayoutMetrics.sessionSortModeDefaultsKey),
           let parsed = WorkbenchSessionSortMode(rawValue: rawSort) {
            sessionSortMode = parsed
        }
        pinTerminalAIBar = defaults.bool(forKey: WorkbenchLayoutMetrics.pinTerminalAIBarDefaultsKey)
    }

    func persistPinTerminalAIBar(to defaults: AirTTYPreferences, isDemo: Bool) {
        guard !isDemo else { return }
        defaults.set(pinTerminalAIBar, forKey: WorkbenchLayoutMetrics.pinTerminalAIBarDefaultsKey)
    }

    func persistColumnWidths(to defaults: AirTTYPreferences, isDemo: Bool) {
        guard !isDemo else { return }
        defaults.set(Double(sidebarWidth), forKey: WorkbenchLayoutMetrics.sidebarWidthDefaultsKey)
        defaults.set(Double(inspectorWidth), forKey: WorkbenchLayoutMetrics.inspectorWidthDefaultsKey)
        defaults.set(Double(inspectorDiffWidth), forKey: WorkbenchLayoutMetrics.inspectorDiffWidthDefaultsKey)
    }

    func persistSessionSortMode(to defaults: AirTTYPreferences, isDemo: Bool) {
        guard !isDemo else { return }
        defaults.set(sessionSortMode.rawValue, forKey: WorkbenchLayoutMetrics.sessionSortModeDefaultsKey)
    }
}
