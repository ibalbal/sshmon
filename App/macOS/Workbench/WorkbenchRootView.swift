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
        if let selectedID = state.selectedSessionID,
           let match = state.localSessions.first(where: { $0.id == selectedID }) {
            return match
        }
        return state.localSessions.first
    }

    private var activePendingApproval: WorkbenchPendingApproval? {
        let approvals = model.allWorkbenchPendingApprovals
        if let sessionID = activeRemoteTerminal?.id ?? activeLocalSession?.id,
           let exact = approvals.first(where: { $0.sessionID == sessionID }) {
            return exact
        }
        return approvals.first(where: { $0.nodeID == activeNode.id })
    }

    var body: some View {
        let allApprovals = model.allWorkbenchPendingApprovals
        VStack(spacing: 0) {
            WorkbenchTopBar(
                pendingCount: allApprovals.count,
                sidebarVisible: $state.sidebarVisible,
                companionVisible: $state.companionVisible,
                onOpenInbox: {
                    state.sidebarVisible = true
                    state.inboxExpanded = true
                },
                onOpenCommandPalette: {
                    model.presentCommandPalette(preferredSession: activeRemoteTerminal)
                },
                onOpenQuickLauncher: {
                    model.presentWorkbenchQuickLauncher(for: activeNode.id)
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
                    .frame(width: 288)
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
    }

    private var mainStage: some View {
        VStack(spacing: 0) {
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
                        state.selectedSessionID = tabID
                        model.setActiveTerminalTab(tabID)
                    },
                    closeTab: { tabID in
                        model.removeIdleDuplicateSessionIfUnused(tabID)
                        if state.selectedSessionID == tabID {
                            state.selectedSessionID = model.sessions(for: hostState.server.id).last?.id
                        }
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
                onTapTelemetryDrawer: {
                    state.companionTab = .telemetry
                    state.companionVisible = true
                }
            )
        }
    }
}
