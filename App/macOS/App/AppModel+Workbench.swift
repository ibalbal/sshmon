import AppKit
import Foundation
import SSHMonCore
import SSHMonSSHMac

@MainActor
enum AppModelWorkbenchStorage {
    static let states = NSMapTable<AppModel, WorkbenchState>.weakToStrongObjects()

    /// Cached once without calling blocking `Host.current()` mDNS resolution on `@MainActor`.
    static let cachedLocalHostSubtitle: String = {
        let hostName = ProcessInfo.processInfo.hostName.trimmingCharacters(in: .whitespacesAndNewlines)
        return hostName.isEmpty ? "localhost" : hostName
    }()

    static func state(for model: AppModel) -> WorkbenchState {
        if let existing = states.object(forKey: model) {
            return existing
        }
        let created = WorkbenchState()
        states.setObject(created, forKey: model)
        return created
    }
}

extension AppModel {
    // MARK: - Unified Workbench State, Multi-Window Lookup & Node Tree

    var workbenchState: WorkbenchState {
        AppModelWorkbenchStorage.state(for: self)
    }

    var workbenchRouter: WorkbenchCommandRouter {
        WorkbenchCommandRouter(model: self)
    }

    var workbenchWindows: [WorkbenchWindowController] {
        workbenchState.windowControllers
    }

    var workbenchWindowController: WorkbenchWindowController? {
        let wb = workbenchState
        if let primary = wb.windowController, wb.windowControllers.contains(where: { $0 === primary }) {
            return primary
        }
        return wb.windowControllers.last(where: \.isOpenInDock) ?? wb.windowControllers.last ?? wb.windowController
    }

    func workbenchWindow(for window: NSWindow?) -> WorkbenchWindowController? {
        guard let window else { return nil }
        if let match = workbenchState.windowControllers.first(where: { $0.window === window }) {
            return match
        }
        if let primary = workbenchState.windowController, primary.window === window {
            return primary
        }
        return nil
    }

    func workbenchWindow(for state: WorkbenchState) -> WorkbenchWindowController? {
        if let match = workbenchState.windowControllers.first(where: { $0.state === state }) {
            return match
        }
        if let primary = workbenchState.windowController, primary.state === state {
            return primary
        }
        return nil
    }

    var workbenchBrokerCoordinator: WorkbenchBrokerCoordinator {
        let wb = workbenchState
        if let existing = wb.brokerCoordinator {
            return existing
        }
        let ipcClient: any AgentBrokerIPCClientProtocol
        if let conforming = meshController.client as? any AgentBrokerIPCClientProtocol {
            ipcClient = conforming
        } else {
            ipcClient = MeshIPCClient(socketPath: meshController.controlSocketPath)
        }
        let coordinator = WorkbenchBrokerCoordinator(
            client: ipcClient,
            state: wb,
            isDemo: isDemo,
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

    func localPTYSession(for id: UUID) -> LocalPTYSession? {
        workbenchState.localPTYSessions[id]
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
        for controller in workbenchState.windowControllers where controller.isOpenInDock {
            let selected = controller.state.selectedNodeID
            if states[selected] != nil {
                ids.insert(selected)
            }
        }
        if let primary = workbenchState.windowController, primary.isOpenInDock {
            let selected = primary.state.selectedNodeID
            if states[selected] != nil {
                ids.insert(selected)
            }
        }
        return ids
    }

    var activeWorkbenchVisibleHostID: UUID? {
        guard let controller = workbenchWindowController, controller.isOpenInDock else {
            return nil
        }
        let selected = controller.state.selectedNodeID
        return states[selected] != nil ? selected : nil
    }

    /// Single source of truth for what the Workbench main stage currently displays in `state`.
    func resolveWorkbenchStage(in state: WorkbenchState) -> WorkbenchStageContent {
        _ = workspaceRevision
        _ = workbenchState.localPTYRevision
        return WorkbenchStageResolution.resolve(
            state: state,
            bots: workbenchBotStore,
            localSessions: workbenchState.localSessions,
            localPTYSessions: workbenchState.localPTYSessions,
            remoteTabs: terminalSessions,
            validRemoteHostIDs: Set(states.keys)
        )
    }

    /// Resolves the remote root-tab `SSHTerminalSession.id` currently displayed on stage in `state`
    /// via `WorkbenchStageResolution`.
    func activeWorkbenchRemoteSessionID(in state: WorkbenchState) -> UUID? {
        resolveWorkbenchStage(in: state).remoteTabID
    }

    /// Resolves the local `This Mac` session ID currently displayed on stage in `state`
    /// via `WorkbenchStageResolution`.
    func activeWorkbenchLocalSessionID(in state: WorkbenchState) -> UUID? {
        resolveWorkbenchStage(in: state).localSessionID
    }

    /// Unified execution-node directory with **`This Mac`** always pinned first (`.local`),
    /// followed by remote hosts with sprite metadata, link flags, and active sessions.
    var workbenchNodes: [WorkbenchNodeItem] {
        _ = workspaceRevision
        _ = statusRevision
        let wb = workbenchState
        _ = wb.localPTYRevision
        let approvalsBySession = Dictionary(grouping: allWorkbenchPendingApprovals, by: \.sessionID)

        let localSessions = wb.localSessions.map { session in
            let pending = approvalsBySession[session.id]?.first ?? session.pendingApproval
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
            subtitle: AppModelWorkbenchStorage.cachedLocalHostSubtitle,
            isLocal: true,
            isOnline: true,
            cpuPercent: nil,
            sessions: localSessions,
            routeSource: .host(
                sessions: wb.localPTYSessions.values.filter(\.isRunning).map { _ in nil },
                isMesh: false, peerRoute: nil
            )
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
                    || workspaceWindows.contains(where: { $0.isOpenInDock && $0.hasOpenTab(term.id) })
                let isAlive = term.status == .connected || term.status == .connecting || term.status == .preview
                let pending = approvalsBySession[term.id]?.first
                let inferredAgent = Self.inferAgentKind(from: term.activeCommand)
                let completedUnread = term.splitContainer.anyCompletedUnreadTask
                let turnState = Self.mapTurnState(
                    term.tabActivityState,
                    hasPendingApproval: pending != nil,
                    hasCompletedUnreadTask: completedUnread
                )
                let isOffline = !term.isDemo && (term.status == .failed || (term.canvasState.hasStarted && term.status == .ended))
                return WorkbenchSessionItem(
                    id: term.id,
                    nodeID: server.id,
                    title: term.splitContainer.displaySession.tabInlineContext ?? cleanLabel(server.displayName),
                    directory: term.splitContainer.displaySession.remoteDirectory,
                    statusText: term.statusText,
                    isConnected: term.status == .connected || term.status == .preview,
                    isDetached: isAlive && !ownedInVisibleWindow,
                    hasUnreadOutput: term.splitContainer.anyUnreadOutput || completedUnread,
                    launchCommand: term.activeCommand.isEmpty ? nil : term.activeCommand,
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
        var combined = workbenchState.pendingApprovals
        let coveredSessions = Set(combined.map(\.sessionID))
        for entry in TerminalApprovalRegistry.shared.entries where !coveredSessions.contains(entry.paneID) {
            combined.append(
                WorkbenchPendingApproval(
                    id: "probe-\(entry.paneID.uuidString)",
                    sessionID: entry.paneID,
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
