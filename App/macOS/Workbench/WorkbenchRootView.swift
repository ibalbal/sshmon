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
    var botStore: WorkbenchBotStore { model.workbenchBotStore }
    var quotaCoordinator: WorkbenchQuotaCoordinator { model.workbenchQuotaCoordinator }

    var stageContent: WorkbenchStageContent {
        model.resolveWorkbenchStage(in: state)
    }

    var activeBot: WorkbenchBot? {
        stageContent.botID.flatMap { botStore.bot(id: $0) }
    }

    var activeNode: WorkbenchNodeItem {
        let stage = stageContent
        if let tabID = stage.displayedTabID,
           let targetNodeID = model.nodeID(forSessionID: tabID),
           let match = nodes.first(where: { $0.id == targetNodeID }) {
            return match
        }
        if let bot = activeBot,
           let match = nodes.first(where: { $0.id == bot.primaryNodeID }) {
            return match
        }
        return nodes.first { $0.id == state.selectedNodeID }
            ?? nodes.first
            ?? WorkbenchNodeItem(
                id: WorkbenchNodeItem.localMacNodeID,
                serverID: nil,
                name: "This Mac",
                subtitle: "localhost",
                isLocal: true,
                isOnline: true,
                cpuPercent: nil,
                sessions: []
            )
    }

    var activeHostState: HostState? {
        activeNode.serverID.flatMap { model.states[$0] }
    }

    var activeRemoteTerminal: SSHTerminalSession? {
        stageContent.remoteTabID.flatMap { model.session(byTabID: $0) }
    }

    var activeLocalSession: WorkbenchSessionItem? {
        _ = state.app.localPTYRevision
        guard let id = stageContent.localTabID else { return nil }
        return state.app.localSessions.first(where: { $0.id == id })
    }

    var activeLocalPTYSession: LocalPTYSession? {
        stageContent.localTabID.flatMap { model.workbenchApp.localTabs[$0]?.displaySession }
    }

    var activePendingApproval: WorkbenchPendingApproval? {
        Self.matchingApproval(
            in: model.allWorkbenchPendingApprovals,
            remoteTerminal: activeRemoteTerminal,
            localPaneIDs: stageContent.localTabID.flatMap { model.workbenchApp.localTabs[$0]?.leafIDs } ?? [],
            botRequesters: activeBot.map { model.requesters(boundTo: $0) } ?? []
        )
    }

    static func matchingApproval(
        in approvals: [WorkbenchPendingApproval],
        remoteTerminal: SSHTerminalSession?,
        localPaneIDs: [TerminalPaneID],
        botRequesters: Set<WorkbenchAgentRequester> = []
    ) -> WorkbenchPendingApproval? {
        if let remote = remoteTerminal,
           let match = approvals.first(where: { $0.requester.paneID.map(remote.splitContainer.contains) == true }) {
            return match
        }
        // An approval names the pane that asked, so it matches any pane of the shown tab.
        if let match = approvals.first(where: { $0.requester.paneID.map(localPaneIDs.contains) == true }) {
            return match
        }
        return approvals.first { botRequesters.contains($0.requester) }
    }

    var activeSessionItem: WorkbenchSessionItem? {
        if let remote = activeRemoteTerminal {
            return activeNode.sessions.first(where: { $0.id == remote.tabID })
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
        let orchStore = model.orchestrationPanel(for: state)
        let stage = stageContent
        let currentBot = stage.botID.flatMap { botStore.bot(id: $0) }
        let displayedTabID = stage.displayedTabID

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
                    commandsForTab: model.commandsForTab,
                    activeBot: currentBot,
                    activeNode: activeNode,
                    activeSessionContext: activeSessionContext,
                    activeNodeSessions: activeNodeStandaloneSessions,
                    allSessions: allStandaloneSessions,
                    selectedSessionID: displayedTabID,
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
                        model.presentCommandPalette(in: ownerWindow)
                    },
                    onToggleCommandBar: { model.toggleWorkbenchCommandBar(in: ownerWindow) },
                    onToggleCopilotBar: { model.toggleWorkbenchCopilotBar(in: ownerWindow) },
                    onOpenWorktrees: { state.worktreeSheetPresented = true },
                    onOpenOrchestration: { model.openWorkbenchOrchestration(.dagCanvas, in: ownerWindow) },
                    onOpenSandboxPlanner: { model.openWorkbenchSandboxPlanner(in: ownerWindow) },
                    onOpenTeamGovernance: { model.openWorkbenchTeamGovernance(.members, in: ownerWindow) },
                    onOpenAuditSheet: { model.presentWorkbenchAuditSheet(in: ownerWindow) }
                )

                HStack(spacing: 0) {
                    if cols.showSidebar {
                        sidebarView(allApprovals: allApprovals, stage: stage)
                            .frame(width: cols.sidebarWidth, height: bodyHeight)
                            .clipped()

                        sidebarResizer(cols: cols, totalWidth: totalWidth)
                    }

                    mainStage(
                        stage: stage,
                        bot: currentBot,
                        orchStore: orchStore,
                        sidebarShown: cols.showSidebar,
                        stageHeight: bodyHeight
                    )
                    .frame(width: cols.terminalWidth, height: bodyHeight)
                    .clipped()

                    if cols.showInspector {
                        inspectorResizer(cols: cols, totalWidth: totalWidth)

                        WorkbenchCompanionDrawerView(
                            model: model,
                            state: state,
                            selectedTab: $state.companionTab,
                            activeNode: activeNode,
                            activeHostState: activeHostState,
                            activeRemoteTerminal: activeRemoteTerminal,
                            stage: stage,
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
