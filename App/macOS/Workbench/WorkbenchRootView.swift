import SwiftUI
import SSHMonCore

/// Unified `Sidebar | MainStage | Inspector` macOS Workbench shell.
///
/// Architecture invariants:
/// - Single `38pt` `WorkbenchTopBar` + single `26pt` `WorkbenchTelemetryFooterBar` (`64pt` total chrome).
/// - Zero double toolbars, zero double bottom bars, zero vertical jump between `This Mac` and remote SSH.
/// - Draggable `1pt` AppKit split dividers (`WorkspaceColumnResizerLine`) with `UserDefaults` persistence.
/// - Strict `>= 420pt` terminal floor and `< 960pt` sidebar/inspector mutual exclusion (zero overflow).
/// - Zero SwiftUI spring animations rescaling the live Metal `MTKView` grid during drag or toggle.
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

    var activeNode: WorkbenchNodeItem {
        nodes.first { $0.id == state.selectedNodeID }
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
                sessions: [],
                spriteID: sharedState.localSpriteID
            )
    }

    var activeHostState: HostState? {
        activeNode.serverID.flatMap { model.states[$0] }
    }

    var activeRemoteTerminal: SSHTerminalSession? {
        guard let serverID = activeNode.serverID else { return nil }
        if let selectedID = state.selectedSessionID,
           let match = model.session(byTabID: selectedID),
           match.server.id == serverID {
            return match
        }
        return model.existingTerminalSession(for: serverID)
    }

    var activeLocalSession: WorkbenchSessionItem? {
        guard activeNode.isLocal else { return nil }
        _ = sharedState.localPTYRevision
        if let selectedID = state.selectedSessionID,
           let match = sharedState.localSessions.first(where: { $0.id == selectedID }) {
            return match
        }
        return sharedState.localSessions.first
    }

    var activeLocalPTYSession: LocalPTYSession? {
        guard let item = activeLocalSession else { return nil }
        return model.localPTYSession(for: item.id)
    }

    var activePendingApproval: WorkbenchPendingApproval? {
        Self.matchingApproval(
            in: model.allWorkbenchPendingApprovals,
            remoteTerminal: activeRemoteTerminal,
            localSession: activeLocalSession
        )
    }

    /// Matches strictly against the active terminal pane (or its split panes) so an approval
    /// from session A on the same node never leaks inside session B's terminal pane.
    static func matchingApproval(
        in approvals: [WorkbenchPendingApproval],
        remoteTerminal: SSHTerminalSession?,
        localSession: WorkbenchSessionItem?
    ) -> WorkbenchPendingApproval? {
        if let remote = remoteTerminal {
            return approvals.first {
                $0.sessionID == remote.id || remote.splitContainer.contains($0.sessionID)
            }
        }
        if let local = localSession {
            return approvals.first { $0.sessionID == local.id }
        }
        return nil
    }

    private var allSortedSessions: [WorkbenchSidebarSessionEntry] {
        WorkbenchSidebarOrdering.sortedSessions(from: nodes, mode: state.sessionSortMode)
    }

    private var activeNodeSessions: [WorkbenchSidebarSessionEntry] {
        activeNode.sessions.map { WorkbenchSidebarSessionEntry(session: $0, node: activeNode) }
    }

    private var activeSessionItem: WorkbenchSessionItem? {
        if let remote = activeRemoteTerminal {
            return activeNode.sessions.first(where: { $0.id == remote.id })
        }
        return activeLocalSession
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
            if !dir.isEmpty && dir != local.title {
                return "\(local.title) · \(dir)"
            }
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
        let currentSession = activeSessionItem
        let activePose = currentSession?.spritePose ?? activeNode.aggregatedSpritePose
        let activeSpriteID = currentSession.map { activeNode.effectiveRawSpriteID(for: $0) } ?? activeNode.spriteID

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
                    activeNode: activeNode,
                    activeSessionContext: activeSessionContext,
                    activeSessionPose: activePose,
                    activeSessionRawSpriteID: activeSpriteID,
                    activeNodeSessions: activeNodeSessions,
                    allSessions: allSortedSessions,
                    selectedSessionID: currentSession?.id ?? state.selectedSessionID,
                    activeRemoteTerminal: activeRemoteTerminal,
                    activeLocalPTY: activeLocalPTYSession,
                    availableServers: model.orderedDockServers,
                    isFullScreen: state.isFullScreen,
                    pendingCount: allApprovals.count,
                    hasTierCApproval: hasTierC,
                    sidebarVisible: cols.showSidebar,
                    companionVisible: cols.showInspector,
                    autopilotVisible: state.autopilotVisible,
                    orchestrationStore: orchStore,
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
                    onSelectSession: { nodeID, sessionID in
                        model.selectWorkbenchSession(nodeID: nodeID, sessionID: sessionID, in: ownerWindow)
                    },
                    onCloseSession: { nodeID, sessionID in
                        closeSession(nodeID: nodeID, sessionID: sessionID)
                    },
                    onInstantNewShell: {
                        model.workbenchRouter.openInstantShell(on: activeNode.id, in: ownerWindow)
                    },
                    onLaunchPreset: { preset in
                        model.launchWorkbenchSession(
                            WorkbenchLaunchRequest(nodeID: activeNode.id, directory: "~", preset: preset, customCommand: ""),
                            in: ownerWindow
                        )
                    },
                    onNewTabInCurrentDirectory: {
                        model.workbenchRouter.openTabInCurrentDirectory(in: ownerWindow)
                    },
                    onNewWindow: {
                        _ = model.workbenchRouter.openNewWorkbenchWindow(selecting: activeNode.id, focus: true)
                    },
                    onOpenQuickLauncher: {
                        model.presentWorkbenchQuickLauncher(for: activeNode.id, in: ownerWindow)
                    },
                    onOpenCommandPalette: {
                        model.presentCommandPalette(
                            preferredSession: activeRemoteTerminal?.splitContainer.displaySession ?? activeRemoteTerminal
                        )
                    },
                    onToggleAutopilot: {
                        state.autopilotVisible.toggle()
                    },
                    onOpenWorktrees: {
                        state.worktreeSheetPresented = true
                    },
                    onOpenOrchestration: {
                        model.openWorkbenchOrchestration(.dagCanvas)
                    },
                    onOpenSandboxPlanner: {
                        model.openWorkbenchSandboxPlanner()
                    },
                    onOpenTeamGovernance: {
                        model.openWorkbenchTeamGovernance(.members)
                    },
                    onOpenAuditSheet: {
                        model.presentWorkbenchAuditSheet(in: ownerWindow)
                    }
                )

                HStack(spacing: 0) {
                    if cols.showSidebar {
                        WorkbenchSidebarView(
                            nodes: nodes,
                            pendingApprovals: allApprovals,
                            selectedNodeID: activeNode.id,
                            selectedSessionID: currentSession?.id ?? state.selectedSessionID,
                            sessionSortMode: $state.sessionSortMode,
                            inboxExpanded: $state.inboxExpanded,
                            orchestrationStore: orchStore,
                            onSelectApproval: { model.focusWorkbenchApproval($0, in: ownerWindow) },
                            onSelectSession: { nodeID, sessionID in
                                model.selectWorkbenchSession(nodeID: nodeID, sessionID: sessionID, in: ownerWindow)
                            },
                            onCloseSession: { nodeID, sessionID in
                                closeSession(nodeID: nodeID, sessionID: sessionID)
                            },
                            onSelectNode: { nodeID in
                                model.selectWorkbenchNode(nodeID, in: ownerWindow)
                            },
                            onInstantNewShellForNode: { nodeID in
                                model.workbenchRouter.openInstantShell(on: nodeID, in: ownerWindow)
                            },
                            onQuickLaunchForNode: { nodeID in
                                model.presentWorkbenchQuickLauncher(for: nodeID, in: ownerWindow)
                            },
                            onOpenSFTPForNode: { nodeID in
                                _ = model.workbenchRouter.openSFTP(for: nodeID, in: ownerWindow)
                            },
                            onChangeNodeSprite: { nodeID, spriteID in
                                model.updateWorkbenchNodeSprite(nodeID: nodeID, spriteID: spriteID)
                            },
                            onEditNode: { nodeID in
                                model.selectServer(nodeID)
                                model.openSettings?()
                            },
                            onOpenNodeInNewWindow: { nodeID in
                                _ = model.workbenchRouter.openNewWorkbenchWindow(selecting: nodeID, focus: true)
                            },
                            onAddRemoteServer: {
                                model.requestAddServerSheet()
                                model.openSettings?()
                            },
                            onToggleSortMode: {
                                state.sessionSortMode = state.sessionSortMode.next
                                state.persistSessionSortMode(to: model.defaults, isDemo: model.isDemo)
                            }
                        )
                        .frame(width: cols.sidebarWidth, height: bodyHeight)
                        .clipped()

                        sidebarResizer(cols: cols, totalWidth: totalWidth)
                    }

                    mainStage(orchStore: orchStore, sidebarShown: cols.showSidebar, stageHeight: bodyHeight)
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
        }
        .onDisappear {
            localTelemetrySampler.stop()
        }
        .onChange(of: activeNode.isLocal) { _, isLocal in
            state.reconcileCompanionTab(isLocal: isLocal)
            localTelemetrySampler.setActive(isLocal)
        }
        .onChange(of: activeNode.name) { _, _ in
            ownerWindow?.updateWindowTitle()
        }
    }
}
