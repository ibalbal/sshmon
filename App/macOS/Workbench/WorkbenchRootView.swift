import SSHMonCore
import SwiftUI

/// Unified 3-entity (`Bot` / `终端` / `节点`) macOS Workbench shell.
///
/// Architecture invariants:
/// - Single `38pt` `WorkbenchTopBar` + single `26pt` `WorkbenchTelemetryFooterBar` (`64pt` chrome in pure `终端` mode).
/// - Resizable 3-column split (`210...360pt` default `256pt` sidebar, `260...680pt` contextual inspector).
/// - Strict `>= 420pt` terminal floor and `< 960pt` sidebar/inspector mutual exclusion (zero overflow).
/// - Pixel sprites belong exclusively to `Bot`s; `终端` & `节点` stay calm and native.
struct WorkbenchRootView: View {
    var model: AppModel
    @Bindable var state: WorkbenchState
    weak var ownerWindow: WorkbenchWindowController?

    @State var localTelemetrySampler: LocalMacTelemetrySampler
    @State var draggingSidebar = false
    @State var draggingInspector = false
    @State var dragStartWidth: CGFloat = 0

    init(
        model: AppModel,
        state: WorkbenchState,
        ownerWindow: WorkbenchWindowController? = nil
    ) {
        self.model = model
        self.state = state
        self.ownerWindow = ownerWindow
        self._localTelemetrySampler = State(initialValue: LocalMacTelemetrySampler(isDemo: model.isDemo))
    }

    var nodes: [WorkbenchNodeItem] { model.workbenchNodes }
    var sharedState: WorkbenchState { model.workbenchState }
    var botStore: WorkbenchBotStore { model.workbenchBotStore }
    var quotaCoordinator: WorkbenchQuotaCoordinator { model.workbenchQuotaCoordinator }

    var activeBot: WorkbenchBot? {
        guard let bot = botStore.bot(id: state.selectedBotID), !bot.status.isArchived else { return nil }
        return bot
    }

    var activeNode: WorkbenchNodeItem {
        if let bot = activeBot {
            let sid = state.botStageMode.terminalSessionID
                ?? (state.botSplitTerminalVisible ? (bot.activeSessionID ?? bot.sessionIDs.first) : nil)
            let targetNodeID = sid.flatMap { model.nodeID(forSessionID: $0) }
                ?? bot.primaryNodeID
            if let match = nodes.first(where: { $0.id == targetNodeID }) {
                return match
            }
        }
        return nodes.first { $0.id == state.selectedNodeID }
            ?? nodes.first
            ?? WorkbenchNodeItem(
                id: WorkbenchNodeItem.localMacNodeID,
                serverID: nil,
                name: "This Mac",
                subtitle: "localhost",
                tier: .local,
                isLocal: true,
                isOnline: true,
                cpuPercent: nil,
                rttMillis: 0,
                sessions: []
            )
    }

    var activeHostState: HostState? {
        activeNode.serverID.flatMap { model.states[$0] }
    }

    var activeRemoteTerminal: SSHTerminalSession? {
        if let bot = activeBot {
            guard let sid = bot.activeSessionID ?? bot.sessionIDs.first else { return nil }
            return model.session(byTabID: sid)
        }
        guard let serverID = activeNode.serverID else { return nil }
        let owned = botStore.ownedSessionIDs
        if let selectedID = state.selectedSessionID,
           !owned.contains(selectedID),
           let match = model.session(byTabID: selectedID),
           match.server.id == serverID {
            return match
        }
        return model.sessions(for: serverID).last(where: { !owned.contains($0.id) })
    }

    var activeLocalSession: WorkbenchSessionItem? {
        _ = sharedState.localPTYRevision
        if let bot = activeBot {
            guard let sid = bot.activeSessionID ?? bot.sessionIDs.first else { return nil }
            return sharedState.localSessions.first(where: { $0.id == sid })
        }
        guard activeNode.isLocal else { return nil }
        let owned = botStore.ownedSessionIDs
        if let selectedID = state.selectedSessionID,
           !owned.contains(selectedID),
           let match = sharedState.localSessions.first(where: { $0.id == selectedID }) {
            return match
        }
        return sharedState.localSessions.last(where: { !owned.contains($0.id) })
    }

    var activeLocalPTYSession: LocalPTYSession? {
        guard let item = activeLocalSession else { return nil }
        return model.localPTYSession(for: item.id)
    }

    var activePendingApproval: WorkbenchPendingApproval? {
        Self.matchingApproval(
            in: model.allWorkbenchPendingApprovals,
            remoteTerminal: activeRemoteTerminal,
            localSession: activeLocalSession,
            bot: activeBot
        )
    }

    static func matchingApproval(
        in approvals: [WorkbenchPendingApproval],
        remoteTerminal: SSHTerminalSession?,
        localSession: WorkbenchSessionItem?,
        bot: WorkbenchBot? = nil
    ) -> WorkbenchPendingApproval? {
        if let remote = remoteTerminal,
           let match = approvals.first(where: {
               $0.sessionID == remote.id || remote.splitContainer.contains($0.sessionID)
           }) {
            return match
        }
        if let local = localSession,
           let match = approvals.first(where: { $0.sessionID == local.id }) {
            return match
        }
        if let bot {
            let owned = Set(bot.sessionIDs)
            return approvals.first { owned.contains($0.sessionID) || $0.sessionID == bot.id }
        }
        return nil
    }

    var activeSessionItem: WorkbenchSessionItem? {
        if let remote = activeRemoteTerminal {
            return activeNode.sessions.first(where: { $0.id == remote.id })
        }
        return activeLocalSession
    }

    var activeWorkingDirectory: String {
        if let remote = activeRemoteTerminal {
            let dir = remote.splitContainer.displaySession.remoteDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
            return dir.isEmpty ? "~" : dir
        }
        if let local = activeLocalSession {
            let dir = local.directory.trimmingCharacters(in: .whitespacesAndNewlines)
            return dir.isEmpty ? "~" : dir
        }
        return "~"
    }

    private var allStandaloneSessions: [WorkbenchSidebarSessionEntry] {
        WorkbenchSidebarOrdering.sortedSessions(
            from: nodes,
            excludingSessionIDs: botStore.ownedSessionIDs,
            mode: state.sessionSortMode
        )
    }

    private var activeNodeStandaloneSessions: [WorkbenchSidebarSessionEntry] {
        let owned = botStore.ownedSessionIDs
        return activeNode.sessions
            .filter { !owned.contains($0.id) }
            .map { WorkbenchSidebarSessionEntry(session: $0, node: activeNode) }
    }

    private var activeSessionContext: String? {
        if let remote = activeRemoteTerminal {
            let pane = remote.splitContainer.displaySession
            let ctx = pane.tabInlineContext?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let ctx, !ctx.isEmpty, ctx != activeNode.name { return ctx }
            let dir = pane.remoteDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
            return dir.isEmpty ? nil : dir
        }
        if let local = activeLocalSession {
            let dir = local.directory.trimmingCharacters(in: .whitespacesAndNewlines)
            if !dir.isEmpty && dir != local.title { return "\(local.title) · \(dir)" }
            return local.title.isEmpty ? nil : local.title
        }
        return nil
    }

    private var activeRepoRoot: String {
        model.activeWorkbenchLocalRepoPath(for: activeNode, in: state) ?? FileManager.default.currentDirectoryPath
    }

    var body: some View {
        let allApprovals = model.allWorkbenchPendingApprovals
        let hasTierC = allApprovals.contains { $0.riskTier == .tierC }
        let orchStore = model.workbenchOrchestrationStore
        let currentBot = activeBot
        let currentSession = activeSessionItem

        GeometryReader { geometry in
            let totalWidth = geometry.size.width
            let bodyHeight = max(0, geometry.size.height - WorkbenchLayoutMetrics.topBarHeight)
            let cols = WorkbenchLayoutMetrics.resolveColumns(
                windowWidth: totalWidth,
                sidebarVisible: state.sidebarVisible,
                inspectorVisible: state.companionVisible,
                preferredSidebar: state.sidebarWidth,
                preferredInspector: state.preferredInspectorWidth
            )

            VStack(spacing: 0) {
                WorkbenchTopBar(
                    activeBot: currentBot,
                    activeNode: activeNode,
                    activeSessionContext: activeSessionContext,
                    activeNodeSessions: activeNodeStandaloneSessions,
                    allSessions: allStandaloneSessions,
                    selectedSessionID: currentSession?.id ?? state.selectedSessionID,
                    activeRemoteTerminal: activeRemoteTerminal,
                    activeLocalPTY: activeLocalPTYSession,
                    availableServers: model.orderedDockServers,
                    isFullScreen: state.isFullScreen,
                    pendingCount: allApprovals.count,
                    hasTierCApproval: hasTierC,
                    sidebarVisible: cols.showSidebar,
                    companionVisible: cols.showInspector,
                    onToggleSidebar: {
                        state.setSidebarVisible(!cols.showSidebar, windowWidth: totalWidth)
                    },
                    onToggleCompanion: {
                        state.reconcileCompanionTab(isLocal: activeNode.isLocal)
                        state.setCompanionVisible(!cols.showInspector, windowWidth: totalWidth)
                    },
                    onOpenInbox: {
                        state.setSidebarVisible(true, windowWidth: totalWidth)
                        state.inboxExpanded = true
                    },
                    onSelectSession: { model.selectWorkbenchSession(nodeID: $0, sessionID: $1, in: ownerWindow) },
                    onCloseSession: { closeSession(nodeID: $0, sessionID: $1) },
                    onInstantNewShell: { model.workbenchRouter.openInstantShell(on: activeNode.id, in: ownerWindow) },
                    onCreateNewBot: {
                        model.presentCreateBotSheet(
                            for: activeNode.id,
                            directory: activeWorkingDirectory,
                            in: ownerWindow
                        )
                    },
                    onNewTabInCurrentDirectory: { model.workbenchRouter.openTabInCurrentDirectory(in: ownerWindow) },
                    onNewWindow: { _ = model.workbenchRouter.openNewWorkbenchWindow(selecting: activeNode.id, focus: true) },
                    onOpenQuickLauncher: { model.presentWorkbenchQuickLauncher(for: activeNode.id, in: ownerWindow) },
                    onOpenCommandPalette: {
                        model.presentCommandPalette(
                            preferredSession: activeRemoteTerminal?.splitContainer.displaySession ?? activeRemoteTerminal
                        )
                    },
                    onToggleCommandBar: { model.toggleWorkbenchCommandBar(in: ownerWindow) },
                    onOpenWorktrees: { state.worktreeSheetPresented = true },
                    onOpenOrchestration: { model.openWorkbenchOrchestration(.dagCanvas) },
                    onOpenSandboxPlanner: { model.openWorkbenchSandboxPlanner() },
                    onOpenTeamGovernance: { model.openWorkbenchTeamGovernance(.members) },
                    onOpenAuditSheet: { model.presentWorkbenchAuditSheet(in: ownerWindow) }
                )

                HStack(spacing: 0) {
                    if cols.showSidebar {
                        sidebarView(allApprovals: allApprovals, currentSession: currentSession)
                            .frame(width: cols.sidebarWidth, height: bodyHeight)
                            .clipped()

                        sidebarResizer(cols: cols, totalWidth: totalWidth)
                    }

                    mainStage(
                        bot: currentBot,
                        orchStore: orchStore,
                        sidebarShown: cols.showSidebar,
                        stageWidth: cols.terminalWidth,
                        stageHeight: bodyHeight
                    )
                    .frame(width: cols.terminalWidth, height: bodyHeight)
                    .clipped()

                    if cols.showInspector {
                        inspectorResizer(cols: cols, totalWidth: totalWidth)

                        WorkbenchCompanionDrawerView(
                            model: model,
                            selectedTab: $state.companionTab,
                            activeNode: activeNode,
                            activeHostState: activeHostState,
                            activeRemoteTerminal: activeRemoteTerminal,
                            activeLocalSession: activeLocalSession,
                            onOpenRemoteTerminal: { serverID in
                                _ = model.workbenchRouter.openTerminal(for: serverID, in: ownerWindow)
                            },
                            onCollapse: {
                                state.companionVisible = false
                            }
                        )
                        .frame(width: cols.inspectorWidth, height: bodyHeight)
                        .clipped()
                    }
                }
                .frame(width: totalWidth, height: bodyHeight, alignment: .leading)
            }
            .onChange(of: totalWidth, initial: true) { _, width in
                guard width > 0 else { return }
                state.enforceNarrowWindowSafety(for: width)
            }
        }
        .background(AirTTYPalette.Surface.canvas)
        .modifier(WorkbenchRootSheetsModifier(
            model: model,
            state: state,
            nodes: nodes,
            activeRepoRoot: activeRepoRoot,
            ownerWindow: ownerWindow
        ))
        .onAppear {
            state.loadPersistedLayoutIfNeeded(from: model.defaults, isDemo: model.isDemo)
            state.reconcileCompanionTab(isLocal: activeNode.isLocal)
            localTelemetrySampler.setActive(activeNode.isLocal)
            botStore.refreshGlobalDefaultsFromStorage()
            quotaCoordinator.start()
            Task { @MainActor in
                await botStore.syncDefaultsFromDaemon()
                await botStore.refreshDiscovery(for: WorkbenchNodeItem.localMacNodeID)
            }
        }
        .onDisappear { localTelemetrySampler.stop() }
        .onChange(of: activeNode.isLocal) { _, isLocal in
            state.reconcileCompanionTab(isLocal: isLocal)
            localTelemetrySampler.setActive(isLocal)
        }
        .onChange(of: activeNode.name) { _, _ in ownerWindow?.updateWindowTitle() }
        .onChange(of: state.selectedBotID) { _, _ in ownerWindow?.updateWindowTitle() }
    }
}
