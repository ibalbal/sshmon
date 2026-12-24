import AppKit
import Foundation
import SSHMonCore
import SSHMonSSHMac

extension AppModel {
    var workbenchRouter: WorkbenchCommandRouter {
        WorkbenchCommandRouter(model: self)
    }

    func workbenchWindow(for window: NSWindow?) -> WorkbenchWindowController? {
        guard let window else { return nil }
        for controller in workbenchWindows where controller.window === window { return controller }
        return nil
    }

    func workbenchWindow(for state: WorkbenchState) -> WorkbenchWindowController? {
        for controller in workbenchWindows where controller.state === state { return controller }
        return nil
    }

    var workbenchBrokerCoordinator: WorkbenchBrokerCoordinator {
        let wb = workbenchApp
        if let existing = wb.brokerCoordinator {
            return existing
        }
        let ipcClient: any AgentBrokerIPCClientProtocol
        if let conforming = meshController.client as? any AgentBrokerIPCClientProtocol {
            ipcClient = conforming
        } else {
            ipcClient = MeshIPCClient(socketPath: meshController.controlSocketPath, stateDirectory: meshController.stateDirectory.path)
        }
        let coordinator = WorkbenchBrokerCoordinator(
            client: ipcClient,
            state: wb,
            isDemo: isDemo,
            isAuditPresented: { [weak self] in
                self?.workbenchWindows.contains { $0.state.auditSheetPresented } == true
            },
            nodeResolver: { [weak self] rawNodeID in
                guard let self else {
                    return .init(id: WorkbenchNodeItem.localMacNodeID, title: "This Mac")
                }
                let trimmed = rawNodeID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !trimmed.isEmpty,
                   trimmed != self.meshController.status.selfNodeId,
                   let match = self.servers.first(where: { $0.peerNodeID == trimmed }) {
                    return .init(id: match.id, title: cleanLabel(match.displayName))
                }
                return .init(id: WorkbenchNodeItem.localMacNodeID, title: "This Mac")
            }
        )
        wb.brokerCoordinator = coordinator
        return coordinator
    }

    func localPTYSession(for paneID: TerminalPaneID) -> LocalPTYSession? {
        workbenchApp.localPTYSessions[paneID]
    }

    var resolvedWorkbenchIsDark: Bool {
        switch appAppearance {
        case .dark: return true
        case .light: return false
        case .system: return AppAppearanceStore.shared.resolvedIsDark()
        }
    }

    var activeWorkbenchVisibleHostIDs: Set<UUID> {
        var ids = Set<UUID>()
        for controller in workbenchWindows where controller.isOpenInDock {
            let selected = controller.state.selectedNodeID
            if states[selected] != nil {
                ids.insert(selected)
            }
        }
        return ids
    }

    /// Single source of truth for what the Workbench main stage currently displays in `state`.
    func updateWorkbenchStageWidth(_ width: CGFloat, in state: WorkbenchState) {
        state.updateStageWidth(width)
        reconcileStagePresentation(in: state)
    }

    func reconcileStagePresentation(in state: WorkbenchState) {
        let remoteID = resolveWorkbenchStage(in: state).remoteTabID
        if remoteID != state.presentedRemoteSessionID {
            syncWorkbenchPresentedRemoteSession(to: remoteID, in: state)
        }
    }

    func resolveWorkbenchStage(in state: WorkbenchState) -> WorkbenchStageContent {
        _ = workspaceRevision
        return WorkbenchStageResolution.resolve(
            state: state,
            bots: workbenchBotStore,
            remoteTabs: terminalSessions,
            validRemoteHostIDs: Set(states.keys)
        )
    }

    /// Resolves the remote root-tab `SSHTerminalSession.id` currently displayed on stage in `state`
    /// via `WorkbenchStageResolution`.
    func activeWorkbenchRemoteSessionID(in state: WorkbenchState) -> TerminalTabID? {
        resolveWorkbenchStage(in: state).remoteTabID
    }

    /// Resolves the local `This Mac` session ID currently displayed on stage in `state`
    /// via `WorkbenchStageResolution`.
    func activeWorkbenchLocalSessionID(in state: WorkbenchState) -> TerminalTabID? {
        resolveWorkbenchStage(in: state).localTabID
    }

    /// Unified execution-node directory with **`This Mac`** always pinned first (`.local`),
    /// followed by remote hosts with sprite metadata, link flags, and active sessions.
    var workbenchNodes: [WorkbenchNodeItem] {
        _ = workspaceRevision
        _ = statusRevision
        let wb = workbenchApp
        _ = wb.localPTYRevision
        // An approval names the pane that asked; a Bot's own request shows on no tab item.
        var approvalsByPane: [TerminalPaneID: WorkbenchPendingApproval] = [:]
        for approval in allWorkbenchPendingApprovals {
            guard let paneID = approval.requester.paneID, approvalsByPane[paneID] == nil else { continue }
            approvalsByPane[paneID] = approval
        }

        let localSessions = wb.localSessions.map { session in
            // The tab item shows an approval from any of its panes.
            let paneIDs = wb.localTabs[session.id]?.leafIDs ?? []
            let pending = paneIDs.lazy.compactMap { approvalsByPane[$0] }.first ?? session.pendingApproval
            return WorkbenchSessionItem(
                id: session.id,
                nodeID: WorkbenchNodeItem.localMacNodeID,
                title: session.title,
                directory: session.directory,
                statusText: session.statusText,
                isConnected: session.isConnected,
                isDetached: session.isDetached,
                hasUnreadOutput: session.hasUnreadOutput,
                launchCommand: session.launchCommand,
                agentKind: session.agentKind,
                turnState: pending != nil ? .waitingApproval : session.turnState,
                pendingApproval: pending,
                hasCompletedUnreadTask: session.hasCompletedUnreadTask,
                isOffline: session.isOffline,
                isDemoPreview: session.isDemoPreview
            )
        }

        let thisMac = WorkbenchNodeItem(
            id: WorkbenchNodeItem.localMacNodeID,
            serverID: nil,
            name: "This Mac",
            subtitle: WorkbenchAppState.cachedLocalHostSubtitle,
            isLocal: true,
            isOnline: true,
            cpuPercent: nil,
            sessions: localSessions,
            routeSource: .host(sessions: [], isMesh: false, peerRoute: nil)
        )

        let remoteNodes = orderedDockServers.map { server -> WorkbenchNodeItem in
            let hostState = states[server.id]
            let peer = server.peerNodeID.flatMap { meshController.peer(for: $0) }
            let hasAlert = (hostState?.hostKeyChanged == true) || !(hostState?.alertMessage.isEmpty ?? true)
            let isOnline = (hostState?.isMonitoring == true)
                || (peer?.node.online == true)
                || (isDemo && !hasAlert)
            let cpu = hostState?.snapshot?.cpu?.overallPercent
            let linkedUser = identity(for: server.identityID)?.username.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let ownUser = server.username.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedUser = ownUser.isEmpty ? linkedUser : ownUser

            let mappedSessions = sessions(for: server.id).map { term -> WorkbenchSessionItem in
                let ownedInVisibleWindow = term.isPresented
                    || workspaceWindows.contains(where: { $0.isOpenInDock && $0.hasOpenTab(term.tabID) })
                // The tab reports the pane it shows; its anchor pane may have been replaced in place.
                let shown = term.splitContainer.displaySession
                let isAlive = shown.status == .connected || shown.status == .connecting || shown.status == .preview
                let pending = term.splitContainer.leafIDs.lazy.compactMap { approvalsByPane[$0] }.first
                let inferredAgent = Self.inferAgentKind(from: shown.activeCommand)
                let completedUnread = term.splitContainer.anyCompletedUnreadTask
                let turnState = Self.mapTurnState(
                    term.tabActivityState,
                    hasPendingApproval: pending != nil,
                    hasCompletedUnreadTask: completedUnread
                )
                let isOffline = !shown.isDemo && (shown.status == .failed || (shown.canvasState.hasStarted && shown.status == .ended))
                return WorkbenchSessionItem(
                    id: term.tabID,
                    nodeID: server.id,
                    title: term.splitContainer.displaySession.tabInlineContext ?? cleanLabel(server.displayName),
                    directory: term.splitContainer.displaySession.remoteDirectory,
                    statusText: shown.statusText,
                    isConnected: shown.status == .connected || shown.status == .preview,
                    isDetached: isAlive && !ownedInVisibleWindow,
                    hasUnreadOutput: term.splitContainer.anyUnreadOutput || completedUnread,
                    launchCommand: shown.activeCommand.isEmpty ? nil : shown.activeCommand,
                    agentKind: inferredAgent,
                    turnState: turnState,
                    pendingApproval: pending,
                    hasCompletedUnreadTask: completedUnread,
                    isOffline: isOffline,
                    isDemoPreview: term.isDemo
                )
            }

            return WorkbenchNodeItem(
                id: server.id,
                serverID: server.id,
                name: cleanLabel(server.displayName),
                subtitle: server.host,
                isLocal: false,
                isOnline: isOnline,
                cpuPercent: cpu,
                sessions: mappedSessions,
                username: resolvedUser,
                isPeerDirect: server.isPeerDirect,
                isJump: server.jumpChannelID != nil,
                isMeshNode: server.peerNodeID != nil,
                routeSource: routeSource(for: server),
                hasAlert: hasAlert
            )
        }

        return [thisMac] + remoteNodes
    }

    /// Combines structured broker approvals with terminal screen-probe `TerminalApprovalRegistry` entries.
    var allWorkbenchPendingApprovals: [WorkbenchPendingApproval] {
        var combined = workbenchApp.pendingApprovals
        let coveredPanes = Set(combined.compactMap(\.requester.paneID))
        for entry in TerminalApprovalRegistry.shared.entries where !coveredPanes.contains(entry.paneID) {
            combined.append(
                WorkbenchPendingApproval(
                    id: "probe-\(entry.paneID.uuidString)",
                    requester: .pane(entry.paneID),
                    nodeID: entry.serverID,
                    nodeTitle: cleanLabel(entry.serverTitle),
                    agentKind: Self.inferAgentKind(from: entry.topic) ?? .other,
                    toolName: "terminal",
                    commandPreview: entry.topic.isEmpty ? "等待终端确认" : entry.topic,
                    targetPath: nil,
                    riskTier: .tierB,
                    createdAt: entry.updatedAt,
                    expiresAt: entry.updatedAt.addingTimeInterval(300)
                )
            )
        }
        return combined
    }

    func routeSource(for server: ServerDefinition) -> AirTTYRouteBadgeSource {
        if (server.isPeerSelfHost || server.usesPeerHostSSH), let id = server.peerNodeID {
            return routeSource(peerID: id, peerRoute: meshController.peer(for: id)?.route)
        }
        return .host(sessions: activeSessionSnapshots { $0.id == server.id }, isMesh: false, peerRoute: nil)
    }

    func routeSource(for peer: MeshPeerRuntimeStatus) -> AirTTYRouteBadgeSource {
        routeSource(peerID: peer.node.id, peerRoute: peer.route)
    }

    func routeSource(peerID: String, peerRoute: AirTTYRoute?) -> AirTTYRouteBadgeSource {
        .host(
            sessions: activeSessionSnapshots { server in
                server.peerNodeID == peerID && (server.isPeerSelfHost || server.usesPeerHostSSH)
            },
            isMesh: true, peerRoute: peerRoute
        )
    }

    // The owner supplies stable IDs. Split companions can belong to different servers.
    // Keep nil entries so opening a session suppresses an idle peer's Q52 route.
    private func activeSessionSnapshots(
        matching matches: (ServerDefinition) -> Bool
    ) -> [AirTTYSessionSnapshot?] {
        var snapshots: [AirTTYSessionSnapshot?] = []
        for tab in terminalSessions {
            for pane in tab.splitContainer.panes where matches(pane.server) {
                switch pane.status {
                case .connected, .connecting, .daemonRestarting: snapshots.append(pane.sessionSnapshot)
                case .preview, .idle, .failed, .ended: break
                }
            }
        }
        for host in states.values where matches(host.server) && !host.isDemo {
            if host.connecting || host.isMonitoring { snapshots.append(host.monitorSession) }
        }
        for sftp in sftpSessions.values where matches(sftp.server) {
            if sftp.status == .connecting || sftp.status == .connected { snapshots.append(sftp.sessionSnapshot) }
        }
        return snapshots
    }

    static func inferAgentKind(from command: String) -> WorkbenchAgentKind? {
        let lower = command.lowercased()
        if lower.contains("claude") { return .claude }
        if lower.contains("codex") { return .codex }
        if lower.contains("gemini") { return .gemini }
        if lower.contains("opencode") { return .opencode }
        if lower == "agy" || lower.hasPrefix("agy ") || lower.contains("antigravity") { return .agy }
        return nil
    }

    private static func mapTurnState(
        _ state: SSHTerminalSession.TabActivityState,
        hasPendingApproval: Bool,
        hasCompletedUnreadTask: Bool
    ) -> WorkbenchTurnState {
        if hasPendingApproval { return .waitingApproval }
        switch state {
        case .waitingApproval:
            return .waitingApproval
        case .connecting, .runningCommand:
            return .working
        case .interactiveIdle:
            return hasCompletedUnreadTask ? .completed : .waitingInput
        case .interactiveTUI:
            return .waitingInput
        case .abnormal:
            return .failed
        case .unstarted, .idlePrompt:
            return hasCompletedUnreadTask ? .completed : .idle
        }
    }
}
