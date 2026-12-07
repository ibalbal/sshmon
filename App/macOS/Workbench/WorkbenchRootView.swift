import SwiftUI
import SSHMonCore

/// Unified `Sidebar | MainStage | CompanionDrawer` macOS Workbench shell.
///
/// Design invariants (D4 locked):
/// - Zero AI-vs-Terminal mode split and zero "hide AI" toggle.
/// - `This Mac` is always pinned first as a first-class execution node.
/// - `WorkbenchInlineApprovalBar` appears progressively inside the terminal pane ONLY when
///   `pendingApproval != nil`.
/// - Monitoring lives as a companion highlight: compact footer bar + optional `遥测` drawer tab.
struct WorkbenchRootView: View {
    var model: AppModel
    @Bindable var state: WorkbenchState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var nodes: [WorkbenchNodeItem] { model.workbenchNodes }

    private var activeNode: WorkbenchNodeItem {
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
                sessions: []
            )
    }

    private var activeHostState: HostState? {
        activeNode.serverID.flatMap { model.states[$0] }
    }

    private var activeRemoteTerminal: SSHTerminalSession? {
        guard let serverID = activeNode.serverID else { return nil }
        if let selectedID = state.selectedSessionID,
           let match = model.session(byTabID: selectedID),
           match.server.id == serverID {
            return match
        }
        return model.existingTerminalSession(for: serverID)
    }

    private var activeLocalSession: WorkbenchSessionItem? {
        guard activeNode.isLocal else { return nil }
        _ = state.localPTYRevision
        if let selectedID = state.selectedSessionID,
           let match = state.localSessions.first(where: { $0.id == selectedID }) {
            return match
        }
        return state.localSessions.first
    }

    private var activeLocalPTYSession: LocalPTYSession? {
        guard let item = activeLocalSession else { return nil }
        return model.localPTYSession(for: item.id)
    }

    private var activePendingApproval: WorkbenchPendingApproval? {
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

    private var companionDrawerWidth: CGFloat {
        switch state.companionTab {
        case .diff: return 520
        case .timeline: return 368
        case .sourceControl, .checks: return 340
        case .files, .telemetry: return 288
        }
    }

    private var ecosystemAccountKey: String {
        let s = model.meshController.status
        return "\(s.loggedIn ? "1" : "0")|\(s.serverUrl)|\(s.user?.id ?? "")"
    }

    private var activeMeshShareIDs: [String] {
        model.meshController.status.myShares.filter { $0.revokedAt == nil }.map(\.id)
    }

    private var activeWindowTitle: String {
        if let remote = activeRemoteTerminal {
            let label = remote.splitContainer.displaySession.tabInlineContext
            if let label, !label.isEmpty, label != activeNode.name {
                return "\(activeNode.name) · \(label)"
            }
            return "\(activeNode.name) · ssh"
        }
        if let local = activeLocalSession, !local.title.isEmpty {
            return "\(activeNode.name) · \(local.title)"
        }
        return activeNode.name
    }

    private var activeRepoRoot: String {
        model.activeWorkbenchLocalRepoPath(for: activeNode) ?? FileManager.default.currentDirectoryPath
    }

    var body: some View {
        let allApprovals = model.allWorkbenchPendingApprovals
        let hasTierC = allApprovals.contains { $0.riskTier == .tierC }
        let orchStore = model.workbenchOrchestrationStore
        let ecoStore = model.workbenchEcosystemStore
        VStack(spacing: 0) {
            WorkbenchTopBar(
                activeTitle: activeWindowTitle,
                pendingCount: allApprovals.count,
                hasTierCApproval: hasTierC,
                sidebarVisible: $state.sidebarVisible,
                companionVisible: $state.companionVisible,
                autopilotVisible: state.autopilotVisible,
                orchestrationStore: orchStore,
                onOpenInbox: {
                    withAnimation(WorkbenchMotion.animation(.smooth, reduceMotion: reduceMotion)) {
                        state.sidebarVisible = true
                        state.inboxExpanded = true
                    }
                },
                onOpenCommandPalette: {
                    model.presentCommandPalette(preferredSession: activeRemoteTerminal)
                },
                onOpenQuickLauncher: {
                    model.presentWorkbenchQuickLauncher(for: activeNode.id)
                },
                onToggleAutopilot: {
                    withAnimation(WorkbenchMotion.animation(.snappy, reduceMotion: reduceMotion)) {
                        state.autopilotVisible.toggle()
                    }
                },
                onOpenWorktrees: {
                    state.worktreeSheetPresented = true
                }
            )
            SettingsPalette.divider.frame(height: 0.75)

            HStack(spacing: 0) {
                if state.sidebarVisible {
                    WorkbenchSidebarView(
                        nodes: nodes,
                        pendingApprovals: allApprovals,
                        selectedNodeID: activeNode.id,
                        selectedSessionID: state.selectedSessionID,
                        inboxExpanded: $state.inboxExpanded,
                        expandedNodeIDs: $state.expandedNodeIDs,
                        orchestrationStore: orchStore,
                        onSelectApproval: { model.focusWorkbenchApproval($0) },
                        onSelectNode: { model.selectWorkbenchNode($0) },
                        onSelectSession: { model.selectWorkbenchSession(nodeID: $0, sessionID: $1) },
                        onQuickLaunchForNode: { model.presentWorkbenchQuickLauncher(for: $0) },
                        onAddRemoteServer: {
                            model.selectServer(nil)
                            model.openSettings?()
                        },
                        onOpenSettings: {
                            model.showGlobalSettings()
                            model.openSettings?()
                        },
                        onOpenSandboxPlanner: { model.openWorkbenchSandboxPlanner() },
                        onOpenTeamGovernance: { model.openWorkbenchTeamGovernance(.members) }
                    )
                    .frame(width: 240)
                    .transition(WorkbenchMotion.slideTransition(edge: .leading, reduceMotion: reduceMotion))

                    SettingsPalette.divider.frame(width: 0.75)
                }

                mainStage(orchStore: orchStore)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                if state.companionVisible {
                    SettingsPalette.divider.frame(width: 0.75)
                    WorkbenchCompanionDrawerView(
                        model: model,
                        selectedTab: $state.companionTab,
                        activeNode: activeNode,
                        activeHostState: activeHostState,
                        activeRemoteTerminal: activeRemoteTerminal,
                        activeLocalSession: activeLocalSession,
                        onCollapse: {
                            withAnimation(WorkbenchMotion.animation(.smooth, reduceMotion: reduceMotion)) {
                                state.companionVisible = false
                            }
                        }
                    )
                    .frame(width: companionDrawerWidth)
                    .animation(reduceMotion ? nil : .smooth(duration: 0.24), value: companionDrawerWidth)
                    .transition(WorkbenchMotion.slideTransition(edge: .trailing, reduceMotion: reduceMotion))
                }
            }
            .animation(WorkbenchMotion.animation(.smooth, reduceMotion: reduceMotion), value: state.sidebarVisible)
            .animation(WorkbenchMotion.animation(.smooth, reduceMotion: reduceMotion), value: state.companionVisible)
        }
        .background(SettingsPalette.canvas)
        .sheet(isPresented: $state.quickLauncherPresented) {
            WorkbenchQuickLauncherSheet(
                nodes: nodes,
                initialNodeID: state.quickLauncherNodeID,
                onCancel: { state.quickLauncherPresented = false },
                onLaunch: { request in
                    state.quickLauncherPresented = false
                    model.launchWorkbenchSession(request)
                }
            )
            .withAppLanguageEnvironment()
        }
        .sheet(isPresented: $state.auditSheetPresented) {
            WorkbenchAuditSheet(
                entries: state.auditEntries,
                autoApprovedCount: state.autoApprovedCount,
                isConnected: state.brokerConnected,
                isDemo: model.isDemo,
                isLoading: state.brokerCoordinator?.isLoadingAudit ?? false,
                errorMessage: state.brokerLastError,
                onRefresh: {
                    Task { @MainActor in
                        await model.workbenchBrokerCoordinator.refreshAudit()
                    }
                },
                onClose: { state.auditSheetPresented = false }
            )
            .withAppLanguageEnvironment()
        }
        .sheet(isPresented: $state.worktreeSheetPresented) {
            WorktreeManagerSheet(
                store: model.workbenchWorktreeStore,
                nodes: nodes,
                onCloseSheet: { state.worktreeSheetPresented = false }
            )
            .withAppLanguageEnvironment()
        }
        .sheet(item: $state.pendingTrustConfigDraft) { draft in
            WorktreeTrustConfigSheet(
                draft: draft,
                onTrustAndSave: { accepted in
                    _ = model.workbenchWorktreeStore.trustAndSave(accepted)
                    state.pendingTrustConfigDraft = nil
                },
                onOpenReadOnly: { rejected in
                    model.workbenchWorktreeStore.openReadOnly(rejected)
                    state.pendingTrustConfigDraft = nil
                }
            )
            .withAppLanguageEnvironment()
        }
        .sheet(isPresented: Binding(
            get: { orchStore.workspaceSheetPresented },
            set: { orchStore.workspaceSheetPresented = $0 }
        )) {
            OrchestrationWorkspaceSheet(
                store: orchStore,
                defaultRepoRoot: activeRepoRoot,
                onClose: { orchStore.workspaceSheetPresented = false }
            )
            .withAppLanguageEnvironment()
        }
        .sheet(isPresented: Binding(
            get: { orchStore.handoffSheetPresented },
            set: { orchStore.handoffSheetPresented = $0 }
        )) {
            HandoffSheetView(
                store: orchStore,
                defaultRepoRoot: activeRepoRoot,
                onClose: { orchStore.handoffSheetPresented = false }
            )
            .withAppLanguageEnvironment()
        }
        .sheet(isPresented: Binding(
            get: { ecoStore.sandboxSheetPresented },
            set: { ecoStore.sandboxSheetPresented = $0 }
        )) {
            SandboxPlannerSheetView(
                store: ecoStore,
                onClose: { ecoStore.sandboxSheetPresented = false }
            )
            .withAppLanguageEnvironment()
        }
        .sheet(isPresented: Binding(
            get: { ecoStore.governanceSheetPresented },
            set: { ecoStore.governanceSheetPresented = $0 }
        )) {
            TeamGovernanceSheetView(
                store: ecoStore,
                onClose: { ecoStore.governanceSheetPresented = false }
            )
            .withAppLanguageEnvironment()
        }
        .onAppear {
            if !model.isDemo {
                orchStore.allowReadOnlyTriageAgent = model.meshController.status.selfPolicy.allowReadOnlyTriageAgent
                ecoStore.syncAccountContext(accountKey: ecosystemAccountKey, shareIds: activeMeshShareIDs)
            }
        }
        .onChange(of: ecosystemAccountKey) { _, key in
            if !model.isDemo {
                ecoStore.syncAccountContext(accountKey: key, shareIds: activeMeshShareIDs)
            }
        }
        .onChange(of: activeMeshShareIDs) { _, ids in
            if !model.isDemo {
                ecoStore.syncAccountContext(accountKey: ecosystemAccountKey, shareIds: ids)
            }
        }
        .onChange(of: model.meshController.status.selfPolicy.allowReadOnlyTriageAgent) { _, allowed in
            if !model.isDemo {
                orchStore.allowReadOnlyTriageAgent = allowed
            }
        }
    }

    private func mainStage(orchStore: OrchestrationWorkbenchStore) -> some View {
        let handoffActive = orchStore.handoffSuggestion != nil || !orchStore.activePressureWarnings.isEmpty
        return VStack(spacing: 0) {
            if handoffActive {
                WorkbenchHandoffBanner(store: orchStore)
                    .transition(WorkbenchMotion.slideTransition(edge: .top, reduceMotion: reduceMotion))
            }

            if state.autopilotVisible {
                WorkbenchAutopilotOverlayStrip(store: model.workbenchAutopilotStore, nodes: nodes)
                    .transition(WorkbenchMotion.slideTransition(edge: .top, reduceMotion: reduceMotion))
            }

            if let approval = activePendingApproval {
                WorkbenchInlineApprovalBar(approval: approval) { decision in
                    model.resolveWorkbenchApproval(approval, decision: decision)
                }
                .transition(WorkbenchMotion.slideTransition(edge: .top, reduceMotion: reduceMotion))
            }

            if let remoteSession = activeRemoteTerminal, let hostState = activeHostState {
                SSHTerminalPane(
                    session: remoteSession,
                    hostState: hostState,
                    tabs: model.sessions(for: hostState.server.id),
                    availableServers: model.orderedDockServers,
                    monitorCollapsed: true,
                    sftpExpanded: state.companionVisible && state.companionTab == .files,
                    visibleColumns: [.terminal],
                    toggleMonitorCollapsed: {
                        state.companionTab = .telemetry
                        state.companionVisible.toggle()
                    },
                    toggleSFTP: {
                        if state.companionVisible && state.companionTab == .files {
                            state.companionVisible = false
                        } else {
                            state.companionTab = .files
                            state.companionVisible = true
                        }
                    },
                    selectTab: { tabID in
                        model.selectWorkbenchSession(nodeID: hostState.server.id, sessionID: tabID)
                    },
                    closeTab: { tabID in
                        model.requestCloseWorkbenchRemoteTab(tabID)
                    },
                    addSameServerTab: { model.presentWorkbenchQuickLauncher(for: activeNode.id) },
                    openServerTab: { model.selectWorkbenchNode($0) },
                    connect: {
                        if let window = state.windowController?.window {
                            remoteSession.activate(in: window, focus: true)
                        }
                    },
                    collapse: {},
                    isStandardWindow: true
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let localPTY = activeLocalPTYSession {
                WorkbenchLocalTerminalPane(
                    activeSession: localPTY,
                    allSessions: activeNode.sessions,
                    onSelectSession: { id in
                        model.selectWorkbenchSession(nodeID: WorkbenchNodeItem.localMacNodeID, sessionID: id)
                    },
                    onCloseSession: { id in
                        model.requestCloseLocalPTYSession(id)
                    },
                    onNewSession: {
                        model.presentWorkbenchQuickLauncher(for: WorkbenchNodeItem.localMacNodeID)
                    },
                    onRestartSession: {
                        model.restartLocalPTYSession(localPTY.id)
                    }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                WorkbenchNodeStagePlaceholder(
                    node: activeNode,
                    localSession: activeLocalSession,
                    launchNotice: state.lastLaunchNotice,
                    onLaunchPreset: { preset in
                        model.launchWorkbenchSession(WorkbenchLaunchRequest(
                            nodeID: activeNode.id,
                            directory: "~",
                            preset: preset,
                            customCommand: ""
                        ))
                    },
                    onOpenQuickLauncher: { model.presentWorkbenchQuickLauncher(for: activeNode.id) }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            WorkbenchTelemetryFooterBar(
                node: activeNode,
                hostState: activeHostState,
                autoApprovedCount: state.autoApprovedCount,
                quotaSnapshot: state.activeQuotaSnapshot,
                onTapAutoApprovalAudit: {
                    model.presentWorkbenchAuditSheet()
                },
                onTapTelemetryDrawer: {
                    withAnimation(WorkbenchMotion.animation(.smooth, reduceMotion: reduceMotion)) {
                        state.companionTab = .telemetry
                        state.companionVisible = true
                    }
                }
            )
        }
        .animation(WorkbenchMotion.animation(.snappy, reduceMotion: reduceMotion), value: handoffActive)
        .animation(WorkbenchMotion.animation(.snappy, reduceMotion: reduceMotion), value: state.autopilotVisible)
        .animation(WorkbenchMotion.animation(.snappy, reduceMotion: reduceMotion), value: activePendingApproval?.id)
    }
}
