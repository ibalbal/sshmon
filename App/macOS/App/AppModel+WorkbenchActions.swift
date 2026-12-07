import AppKit
import Foundation
import SSHMonCore

extension AppModel {
    // MARK: - Window, Session Presentation & Approval Actions

    @discardableResult
    func openPrimaryWorkbenchWindow(selecting hostID: UUID? = nil, focus: Bool = true) -> WorkbenchWindowController {
        let wb = workbenchState
        if let hostID, states[hostID] != nil {
            let switchedNode = (wb.selectedNodeID != hostID)
            wb.selectedNodeID = hostID
            wb.expandedNodeIDs.insert(hostID)
            selectedID = hostID
            if switchedNode {
                wb.selectedSessionID = activeWorkbenchRemoteSessionID
            }
        } else if hostID == WorkbenchNodeItem.localMacNodeID {
            let switchedNode = (wb.selectedNodeID != WorkbenchNodeItem.localMacNodeID)
            wb.selectedNodeID = WorkbenchNodeItem.localMacNodeID
            wb.expandedNodeIDs.insert(WorkbenchNodeItem.localMacNodeID)
            if switchedNode {
                wb.selectedSessionID = wb.localSessions.last?.id
            }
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

    func isSessionPresentedOutsideWorkbench(_ sessionID: UUID) -> Bool {
        if workspaceWindows.contains(where: { $0.isOpenInDock && $0.terminalSession?.id == sessionID }) {
            return true
        }
        if let strip, strip.session.terminalExpanded, strip.session.activeTerminalTabID == sessionID {
            return true
        }
        return false
    }

    func isSFTPPresentedOutsideWorkbench(hostID: UUID) -> Bool {
        if workspaceWindows.contains(where: { $0.isOpenInDock && $0.sftpSession?.server.id == hostID }) {
            return true
        }
        if let strip, strip.session.sftpExpanded, strip.session.previewID == hostID {
            return true
        }
        return false
    }

    /// Atomically updates `SSHTerminalSession.isPresented` for the session hosted in `WorkbenchWindow`
    /// without clearing `isPresented` on sessions simultaneously hosted in a `WorkspaceWindow` or strip.
    func syncWorkbenchPresentedRemoteSession(
        to nextSessionID: UUID?,
        activateIn window: NSWindow? = nil,
        focus: Bool = false
    ) {
        let wb = workbenchState
        let previousID = wb.presentedRemoteSessionID
        var changed = (previousID != nextSessionID)
        if let previousID, previousID != nextSessionID,
           let previous = session(byTabID: previousID),
           !isSessionPresentedOutsideWorkbench(previousID) {
            previous.isPresented = false
            previous.inputFocused = false
            previous.splitContainer.syncInputFocus(windowIsKey: false)
        }
        wb.presentedRemoteSessionID = nextSessionID
        if let nextSessionID, let next = session(byTabID: nextSessionID) {
            if !next.isPresented {
                next.isPresented = true
                changed = true
            }
            if let window {
                next.activate(in: window, focus: focus)
            }
        }
        if changed {
            notifyWorkspaceSessionsChanged()
        }
    }

    func syncWorkbenchPresentedSFTP(for nextHostID: UUID?) {
        let wb = workbenchState
        let previousHostID = wb.presentedSFTPHostID
        if let previousHostID, previousHostID != nextHostID,
           let previous = sftpSessions[previousHostID],
           !isSFTPPresentedOutsideWorkbench(hostID: previousHostID) {
            previous.isPresented = false
        }
        wb.presentedSFTPHostID = nextHostID
        if let nextHostID, let next = sftpSessions[nextHostID] {
            next.isPresented = true
        }
    }

    /// Safe post-render entry point (invoked from `.task`) to lazily create & activate SFTP in `CompanionDrawer`.
    func ensureWorkbenchSFTPSessionPresented(for hostID: UUID) {
        guard states[hostID] != nil, let sftp = sftpSession(for: hostID) else {
            syncWorkbenchPresentedSFTP(for: nil)
            return
        }
        syncWorkbenchPresentedSFTP(for: hostID)
        sftp.activate()
    }

    func selectLocalWorkbenchNode(openWindow: Bool = false) {
        let wb = workbenchState
        wb.selectedNodeID = WorkbenchNodeItem.localMacNodeID
        wb.expandedNodeIDs.insert(WorkbenchNodeItem.localMacNodeID)
        wb.selectedSessionID = wb.localSessions.last?.id
        syncWorkbenchPresentedRemoteSession(to: nil)
        syncWorkbenchPresentedSFTP(for: nil)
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
            syncWorkbenchPresentedRemoteSession(to: nil)
            syncWorkbenchPresentedSFTP(for: nil)
        } else if states[nodeID] != nil {
            selectedID = nodeID
            let nextID = existingTerminalSession(for: nodeID)?.id
            wb.selectedSessionID = nextID
            let visibleWin = (wb.windowController?.window.isVisible == true) ? wb.windowController?.window : nil
            syncWorkbenchPresentedRemoteSession(to: visibleWin != nil ? nextID : nil, activateIn: visibleWin, focus: false)
        }
        refreshDetailVisibility()
    }

    func selectWorkbenchSession(nodeID: UUID, sessionID: UUID) {
        let wb = workbenchState
        wb.selectedNodeID = nodeID
        wb.expandedNodeIDs.insert(nodeID)
        if nodeID == WorkbenchNodeItem.localMacNodeID {
            wb.selectedSessionID = sessionID
            syncWorkbenchPresentedRemoteSession(to: nil)
            syncWorkbenchPresentedSFTP(for: nil)
        } else if states[nodeID] != nil {
            selectedID = nodeID
            let resolvedRoot = terminalSessions.first(where: { $0.id == sessionID || $0.splitContainer.contains(sessionID) })
            let rootTabID = resolvedRoot?.id ?? sessionID
            wb.selectedSessionID = rootTabID
            setActiveTerminalTab(rootTabID)
            if let resolvedRoot, resolvedRoot.id != sessionID {
                resolvedRoot.splitContainer.focus(sessionID, makeFirstResponder: false)
            }
            let visibleWin = (wb.windowController?.window.isVisible == true) ? wb.windowController?.window : nil
            syncWorkbenchPresentedRemoteSession(to: visibleWin != nil ? rootTabID : nil, activateIn: visibleWin, focus: true)
        }
        refreshDetailVisibility()
    }

    /// Prompts before stopping an active remote terminal tab inside `WorkbenchWindow`.
    func requestCloseWorkbenchRemoteTab(_ tabID: UUID) {
        guard let target = session(byTabID: tabID) else { return }
        let activeCount = target.splitContainer.activeConnectionCount
        guard activeCount > 0,
              let window = workbenchState.windowController?.window,
              window.isVisible else {
            closeWorkbenchRemoteTab(tabID)
            return
        }
        let lang = AppLanguageStore.shared
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = lang.trFormat("停止并关闭「%@」？", target.tabServerTitle)
        alert.informativeText = activeCount > 1
            ? lang.trFormat("该标签包含 %lld 个活跃终端分屏。关闭标签会终止这些会话；直接关闭窗口则仅分离界面并保持后台运行。", activeCount)
            : lang.tr("关闭此标签会终止当前终端会话；直接关闭窗口则仅分离界面并保持后台运行。")
        let stopButton = alert.addButton(withTitle: lang.tr("停止并关闭"))
        stopButton.hasDestructiveAction = true
        alert.addButton(withTitle: lang.tr("取消"))
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            self.closeWorkbenchRemoteTab(tabID)
        }
    }

    /// Stops and removes a single remote terminal tab across both `WorkbenchWindow` and any owning `WorkspaceWindow`.
    func closeWorkbenchRemoteTab(_ tabID: UUID) {
        let hostID = session(byTabID: tabID)?.server.id
        let wb = workbenchState
        if wb.presentedRemoteSessionID == tabID {
            syncWorkbenchPresentedRemoteSession(to: nil)
        }
        if let ownerWorkspace = workspaceWindows.first(where: { $0.hasOpenTab(tabID) }) {
            ownerWorkspace.closeTab(tabID)
        } else {
            removeIdleDuplicateSessionIfUnused(tabID)
        }
        if wb.selectedSessionID == tabID {
            let fallbackID = hostID.flatMap { sessions(for: $0).last?.id }
            wb.selectedSessionID = fallbackID
            let visibleWin = (wb.windowController?.window.isVisible == true) ? wb.windowController?.window : nil
            syncWorkbenchPresentedRemoteSession(to: visibleWin != nil ? fallbackID : nil, activateIn: visibleWin, focus: false)
        }
        notifyWorkspaceSessionsChanged()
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
            syncWorkbenchPresentedRemoteSession(to: nil)
            syncWorkbenchPresentedSFTP(for: nil)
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
        if let win = wb.windowController?.window, win.isVisible {
            syncWorkbenchPresentedRemoteSession(to: created.id, activateIn: win, focus: true)
        } else {
            _ = openWorkspaceTerminal(for: request.nodeID, inNewWindow: false)
        }
        notifyWorkspaceSessionsChanged()
    }

    func focusWorkbenchApproval(_ approval: WorkbenchPendingApproval) {
        selectWorkbenchSession(nodeID: approval.nodeID, sessionID: approval.sessionID)
        _ = openPrimaryWorkbenchWindow(selecting: approval.nodeID, focus: true)
    }

    /// Enqueues an incoming approval or silently auto-approves it when permitted by a non-Tier-C workspace grant.
    /// Hard safety invariant (N8): Tier C is NEVER auto-approved even if a matching rule exists.
    @discardableResult
    func enqueueWorkbenchApproval(_ approval: WorkbenchPendingApproval) -> Bool {
        let wb = workbenchState
        if approval.allowsWorkspaceGrant && wb.workspaceAllowedRules.contains(approval.workspaceRuleKey) {
            recordSilentAutoApproval()
            wb.onResolveApproval?(approval, .allowWorkspace)
            return false
        }
        if !wb.pendingApprovals.contains(where: { $0.id == approval.id }) {
            wb.pendingApprovals.append(approval)
        }
        return true
    }

    func recordSilentAutoApproval(count: Int = 1) {
        guard count > 0 else { return }
        workbenchState.autoApprovedCount += count
    }

    func resolveWorkbenchApproval(_ approval: WorkbenchPendingApproval, decision: WorkbenchApprovalDecision) {
        let wb = workbenchState
        // Hard safety invariant (N8): never grant workspace-wide allow for Tier C high-risk actions.
        let effectiveDecision: WorkbenchApprovalDecision = (decision == .allowWorkspace && !approval.allowsWorkspaceGrant)
            ? .allowOnce
            : decision
        if effectiveDecision == .allowWorkspace {
            // Manual click stores the grant for future silent auto-approvals without inflating `autoApprovedCount`.
            wb.workspaceAllowedRules.insert(approval.workspaceRuleKey)
        }
        wb.pendingApprovals.removeAll { $0.id == approval.id }
        for idx in wb.localSessions.indices {
            let local = wb.localSessions[idx]
            if local.pendingApproval?.id == approval.id
                || (local.id == approval.sessionID && local.pendingApproval != nil) {
                wb.localSessions[idx] = WorkbenchSessionItem(
                    id: local.id,
                    nodeID: local.nodeID,
                    title: local.title,
                    directory: local.directory,
                    statusText: local.statusText,
                    isConnected: local.isConnected,
                    isDetached: local.isDetached,
                    hasUnreadOutput: local.hasUnreadOutput,
                    isLocalScaffold: local.isLocalScaffold,
                    launchCommand: local.launchCommand,
                    agentKind: local.agentKind,
                    turnState: local.turnState == .waitingApproval ? .idle : local.turnState,
                    pendingApproval: nil
                )
            }
        }
        if approval.id.hasPrefix("probe-") {
            TerminalApprovalRegistry.shared.remove(paneID: approval.sessionID)
        }
        wb.onResolveApproval?(approval, effectiveDecision)
    }
}
