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
        case .sourceControl, .checks: return 340
        case .files, .telemetry: return 288
        }
    }

    var body: some View {
        let allApprovals = model.allWorkbenchPendingApprovals
        VStack(spacing: 0) {
            WorkbenchTopBar(
                pendingCount: allApprovals.count,
                sidebarVisible: $state.sidebarVisible,
                companionVisible: $state.companionVisible,
                autopilotVisible: state.autopilotVisible,
                onOpenInbox: {
                    state.sidebarVisible = true
                    state.inboxExpanded = true
                },
                onOpenCommandPalette: {
                    model.presentCommandPalette(preferredSession: activeRemoteTerminal)
                },
                onOpenQuickLauncher: {
                    model.presentWorkbenchQuickLauncher(for: activeNode.id)
                },
                onToggleAutopilot: {
                    state.autopilotVisible.toggle()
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
                        }
                    )
                    .frame(width: 236)

                    SettingsPalette.divider.frame(width: 0.75)
                }

                mainStage
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                if state.companionVisible {
                    SettingsPalette.divider.frame(width: 0.75)
                    WorkbenchCompanionDrawerView(
                        model: model,
                        selectedTab: $state.companionTab,
                        activeNode: activeNode,
                        activeHostState: activeHostState,
                        activeRemoteTerminal: activeRemoteTerminal,
                        onCollapse: { state.companionVisible = false }
                    )
                    .frame(width: companionDrawerWidth)
                }
            }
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
    }

    private var mainStage: some View {
        VStack(spacing: 0) {
            if state.autopilotVisible {
                WorkbenchAutopilotOverlayStrip(store: model.workbenchAutopilotStore, nodes: nodes)
            }

            if let approval = activePendingApproval {
                WorkbenchInlineApprovalBar(approval: approval) { decision in
                    model.resolveWorkbenchApproval(approval, decision: decision)
                }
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
                    state.companionTab = .telemetry
                    state.companionVisible = true
                }
            )
        }
    }
}
