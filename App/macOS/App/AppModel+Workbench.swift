import AppKit
import Foundation
import SSHMonCore

@MainActor
private enum AppModelWorkbenchStorage {
    static let states = NSMapTable<AppModel, WorkbenchState>.weakToStrongObjects()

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
    // MARK: - Unified Workbench State & Node Tree (`This Mac` First-Class)

    var workbenchState: WorkbenchState {
        AppModelWorkbenchStorage.state(for: self)
    }

    var workbenchWindowController: WorkbenchWindowController? {
        workbenchState.windowController
    }

    var activeWorkbenchVisibleHostID: UUID? {
        guard let controller = workbenchState.windowController,
              controller.window.isVisible || controller.window.isMiniaturized else {
            return nil
        }
        let selected = workbenchState.selectedNodeID
        return states[selected] != nil ? selected : nil
    }

    /// Unified execution-node tree with **`This Mac`** always pinned first (`.local`),
    /// followed by remote hosts annotated with `T1 SSH` / `T2 SMLD` / `T3 Mesh`.
    /// Never excludes `This Mac` even when no remote servers are configured.
    var workbenchNodes: [WorkbenchNodeItem] {
        _ = workspaceRevision
        _ = statusRevision
        let wb = workbenchState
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
                isLocalScaffold: session.isLocalScaffold,
                launchCommand: session.launchCommand,
                agentKind: session.agentKind,
                turnState: pending != nil ? .waitingApproval : session.turnState,
                pendingApproval: pending
            )
        }

        let thisMac = WorkbenchNodeItem(
            id: WorkbenchNodeItem.localMacNodeID,
            serverID: nil,
            name: "This Mac",
            subtitle: Host.current().localizedName ?? "localhost",
            tier: .local,
            isLocal: true,
            isOnline: true,
            cpuPercent: nil,
            rttMillis: 0,
            sessions: localSessions
        )

        let remoteNodes = orderedDockServers.map { server -> WorkbenchNodeItem in
            let hostState = states[server.id]
            let tier = Self.workbenchTier(for: server)
            let peer = server.peerNodeID.flatMap { meshController.peer(for: $0) }
            let isOnline = (hostState?.isMonitoring == true)
                || (peer?.node.online == true)
                || (isDemo && hostState?.alertMessage.isEmpty != false)
            let cpu = hostState?.snapshot?.cpu?.overallPercent
            let rtt: Int? = hostState?.liveRTTMillis ?? peer.flatMap { $0.rttMillis > 0 ? Int($0.rttMillis) : nil }

            let mappedSessions = sessions(for: server.id).map { term -> WorkbenchSessionItem in
                let ownedInVisibleWindow = term.isPresented
                    || workspaceWindows.contains(where: { $0.isOpenInDock && $0.hasOpenTab(term.id) })
                let isAlive = term.status == .connected || term.status == .connecting || term.status == .preview
                let pending = approvalsBySession[term.id]?.first
                let inferredAgent = Self.inferAgentKind(from: term.activeCommand)
                let turnState = Self.mapTurnState(term.tabActivityState, hasPendingApproval: pending != nil)
                return WorkbenchSessionItem(
                    id: term.id,
                    nodeID: server.id,
                    title: term.tabInlineContext ?? cleanLabel(server.displayName),
                    directory: term.remoteDirectory,
                    statusText: term.statusText,
                    isConnected: term.status == .connected || term.status == .preview,
                    isDetached: isAlive && !ownedInVisibleWindow,
                    hasUnreadOutput: term.hasUnreadOutput || term.hasCompletedUnreadTask,
                    isLocalScaffold: false,
                    launchCommand: term.activeCommand.isEmpty ? nil : term.activeCommand,
                    agentKind: inferredAgent,
                    turnState: turnState,
                    pendingApproval: pending
                )
            }

            return WorkbenchNodeItem(
                id: server.id,
                serverID: server.id,
                name: cleanLabel(server.displayName),
                subtitle: server.host,
                tier: tier,
                isLocal: false,
                isOnline: isOnline,
                cpuPercent: cpu,
                rttMillis: rtt,
                sessions: mappedSessions
            )
        }

        return [thisMac] + remoteNodes
    }

    /// Combines structured L1/L2 broker approvals with L3 screen-probe `TerminalApprovalRegistry` entries.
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
                    commandPreview: entry.topic.isEmpty ? "等待终端确认 (L3 探针)" : entry.topic,
                    targetPath: nil,
                    riskTier: .tierB,
                    createdAt: entry.updatedAt,
                    expiresAt: entry.updatedAt.addingTimeInterval(300)
                )
            )
        }
        return combined
    }

    static func workbenchTier(for server: ServerDefinition) -> WorkbenchNodeTier {
        if server.peerNodeID != nil || server.isPeerSelfHost || server.usesPeerHostSSH {
            return .tier3Mesh
        }
        let host = server.host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.hasSuffix(".local") {
            return .tier2SMLD
        }
        return .tier1SSH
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
        hasPendingApproval: Bool
    ) -> WorkbenchTurnState {
        if hasPendingApproval { return .waitingApproval }
        switch state {
        case .waitingApproval:
            return .waitingApproval
        case .connecting, .runningCommand:
            return .working
        case .interactiveIdle, .interactiveTUI:
            return .waitingInput
        case .abnormal:
            return .failed
        case .unstarted, .idlePrompt:
            return .idle
        }
    }

    // MARK: - Window & Session Actions

    @discardableResult
    func openPrimaryWorkbenchWindow(selecting hostID: UUID? = nil, focus: Bool = true) -> WorkbenchWindowController {
        let wb = workbenchState
        if let hostID, states[hostID] != nil {
            wb.selectedNodeID = hostID
            wb.expandedNodeIDs.insert(hostID)
            selectedID = hostID
        } else if hostID == WorkbenchNodeItem.localMacNodeID {
            wb.selectedNodeID = WorkbenchNodeItem.localMacNodeID
            wb.expandedNodeIDs.insert(WorkbenchNodeItem.localMacNodeID)
        }
        let controller: WorkbenchWindowController
        if let existing = wb.windowController {
            controller = existing
        } else {
            let created = WorkbenchWindowController(model: self)
            wb.windowController = created
            controller = created
        }
        controller.present(focus: focus)
        return controller
    }

    func selectLocalWorkbenchNode(openWindow: Bool = false) {
        let wb = workbenchState
        wb.selectedNodeID = WorkbenchNodeItem.localMacNodeID
        wb.expandedNodeIDs.insert(WorkbenchNodeItem.localMacNodeID)
        wb.selectedSessionID = wb.localSessions.last?.id
        if openWindow {
            _ = openPrimaryWorkbenchWindow(selecting: WorkbenchNodeItem.localMacNodeID, focus: true)
        }
    }

    func selectWorkbenchNode(_ nodeID: UUID) {
        let wb = workbenchState
        wb.selectedNodeID = nodeID
        wb.expandedNodeIDs.insert(nodeID)
        if nodeID == WorkbenchNodeItem.localMacNodeID {
            wb.selectedSessionID = wb.localSessions.last?.id
        } else if states[nodeID] != nil {
            selectedID = nodeID
            wb.selectedSessionID = existingTerminalSession(for: nodeID)?.id
        }
        refreshDetailVisibility()
    }

    func selectWorkbenchSession(nodeID: UUID, sessionID: UUID) {
        let wb = workbenchState
        wb.selectedNodeID = nodeID
        wb.selectedSessionID = sessionID
        wb.expandedNodeIDs.insert(nodeID)
        if nodeID != WorkbenchNodeItem.localMacNodeID, states[nodeID] != nil {
            selectedID = nodeID
            setActiveTerminalTab(sessionID)
            if let term = session(byTabID: sessionID), let win = wb.windowController?.window {
                term.isPresented = true
                term.activate(in: win, focus: true)
            }
        }
        refreshDetailVisibility()
    }

    func presentWorkbenchQuickLauncher(for nodeID: UUID? = nil) {
        let wb = workbenchState
        wb.quickLauncherNodeID = nodeID ?? WorkbenchNodeItem.localMacNodeID
        wb.quickLauncherPresented = true
    }

    /// Unified `⌘T` launch entry point for both **`This Mac`** and remote SSH / Mesh nodes.
    ///
    /// **M1a Wave 2 plug-in point**: Set `workbenchState.onSpawnLocalPTYSession` to spawn a real
    /// local PTY managed by `airtty-netd` (`c.sock` Multi-Attach) so `This Mac` sessions survive
    /// GUI crashes identically to remote `PEER_PTY` sessions.
    func launchWorkbenchSession(_ request: WorkbenchLaunchRequest) {
        let wb = workbenchState
        wb.selectedNodeID = request.nodeID
        wb.expandedNodeIDs.insert(request.nodeID)

        if request.nodeID == WorkbenchNodeItem.localMacNodeID {
            if let spawnedID = wb.onSpawnLocalPTYSession?(request) {
                wb.selectedSessionID = spawnedID
                wb.lastLaunchNotice = nil
                return
            }
            let dir = request.normalizedDirectory.isEmpty ? "~" : request.normalizedDirectory
            let cmd = request.resolvedCommand
            let item = WorkbenchSessionItem(
                id: UUID(),
                nodeID: WorkbenchNodeItem.localMacNodeID,
                title: cmd ?? "zsh",
                directory: dir,
                statusText: "已就绪（M1a Wave 2 将通过 airtty-netd c.sock 挂载本地持久化 PTY）",
                isConnected: false,
                isDetached: false,
                hasUnreadOutput: false,
                isLocalScaffold: true,
                launchCommand: cmd,
                agentKind: request.preset.agentKind,
                turnState: .idle,
                pendingApproval: nil
            )
            wb.localSessions.append(item)
            wb.selectedSessionID = item.id
            wb.lastLaunchNotice = "已在 This Mac 创建「\(item.title)」工作区会话（目录：\(dir)）。"
            return
        }

        guard states[request.nodeID] != nil,
              let created = createAdditionalTerminalSession(for: request.nodeID) else {
            return
        }
        let dir = request.normalizedDirectory
        if !dir.isEmpty && dir != "~" {
            created.queueInitialDirectory(dir)
        }
        wb.selectedSessionID = created.id
        wb.lastLaunchNotice = nil
        selectedID = request.nodeID
        if let cmd = request.resolvedCommand {
            created.sendShellCommand(cmd, execute: true)
        }
        if let win = wb.windowController?.window {
            created.isPresented = true
            created.activate(in: win, focus: true)
        } else {
            _ = openWorkspaceTerminal(for: request.nodeID, inNewWindow: false)
        }
        notifyWorkspaceSessionsChanged()
    }

    func focusWorkbenchApproval(_ approval: WorkbenchPendingApproval) {
        selectWorkbenchSession(nodeID: approval.nodeID, sessionID: approval.sessionID)
        openPrimaryWorkbenchWindow(selecting: approval.nodeID, focus: true)
    }

    func resolveWorkbenchApproval(_ approval: WorkbenchPendingApproval, decision: WorkbenchApprovalDecision) {
        let wb = workbenchState
        // Hard safety invariant (N8): never grant workspace-wide allow for Tier C high-risk actions.
        let effectiveDecision: WorkbenchApprovalDecision = (decision == .allowWorkspace && !approval.allowsWorkspaceGrant)
            ? .allowOnce
            : decision
        if effectiveDecision == .allowWorkspace {
            wb.workspaceAllowedRules.insert(approval.workspaceRuleKey)
            wb.autoApprovedCount += 1
        }
        wb.pendingApprovals.removeAll { $0.id == approval.id }
        wb.onResolveApproval?(approval, effectiveDecision)
    }
}
