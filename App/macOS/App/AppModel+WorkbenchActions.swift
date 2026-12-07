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
           let previous = existingSFTPSession(for: previousHostID),
           !isSFTPPresentedOutsideWorkbench(hostID: previousHostID) {
            previous.isPresented = false
        }
        wb.presentedSFTPHostID = nextHostID
        if let nextHostID, let next = existingSFTPSession(for: nextHostID) {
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
            let visibleWin = (wb.windowController?.window.isVisible == true) ? wb.windowController?.window : nil
            localPTYSession(for: sessionID)?.focus(in: visibleWin)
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

    func presentWorkbenchAuditSheet() {
        let wb = workbenchState
        wb.auditSheetPresented = true
        guard !isDemo else { return }
        Task { @MainActor [weak self] in
            await self?.workbenchBrokerCoordinator.refreshAudit()
        }
    }

    /// Wires default live local PTY spawn & Go Broker approval resolution hooks for non-demo runs.
    /// Existing caller/test-injected hooks are preserved without overwriting.
    func installDefaultWorkbenchHooksIfNeeded() {
        let wb = workbenchState
        guard !isDemo, !wb.defaultHooksInstalled else { return }
        wb.defaultHooksInstalled = true
        if wb.onSpawnLocalPTYSession == nil {
            wb.onSpawnLocalPTYSession = { [weak self] request in
                self?.spawnLocalPTYSession(request)
            }
        }
        if wb.onResolveApproval == nil {
            wb.onResolveApproval = { [weak self] approval, decision in
                guard let self else { return }
                Task { @MainActor [weak self] in
                    _ = await self?.workbenchBrokerCoordinator.resolve(approval: approval, decision: decision)
                }
            }
        }
    }

    /// Spawns a live local `This Mac` PTY session backed by the shared Metal `SSHShellView`.
    /// Never runs a real local shell when `isDemo == true`.
    @discardableResult
    func spawnLocalPTYSession(_ request: WorkbenchLaunchRequest) -> UUID? {
        guard !isDemo else { return nil }
        let wb = workbenchState
        let session = LocalPTYSession(
            request: request,
            isDemo: false,
            isDark: resolvedWorkbenchIsDark,
            defaults: defaults
        )
        let sessionID = session.id
        session.onStateChanged = { [weak self, weak session] in
            guard let self, let session else { return }
            let state = self.workbenchState
            if let idx = state.localSessions.firstIndex(where: { $0.id == session.id }) {
                let pending = state.localSessions[idx].pendingApproval
                state.localSessions[idx] = session.toSessionItem(pendingApproval: pending)
            }
            state.localPTYRevision &+= 1
        }
        session.onNewTabRequested = { [weak self] in
            self?.presentWorkbenchQuickLauncher(for: WorkbenchNodeItem.localMacNodeID)
        }
        session.onCloseRequested = { [weak self] in
            self?.requestCloseLocalPTYSession(sessionID)
        }
        wb.localPTYSessions[sessionID] = session
        wb.localSessions.append(session.toSessionItem())
        wb.selectedSessionID = sessionID
        wb.localPTYRevision &+= 1

        launchOrRestartLocalPTY(session, restart: false)
        session.focus(in: wb.windowController?.window)
        return sessionID
    }

    func restartLocalPTYSession(_ sessionID: UUID) {
        guard !isDemo, let session = workbenchState.localPTYSessions[sessionID] else { return }
        launchOrRestartLocalPTY(session, restart: true)
    }

    private func launchOrRestartLocalPTY(_ session: LocalPTYSession, restart: Bool) {
        let sessionID = session.id
        let coordinator = workbenchBrokerCoordinator
        guard !meshController.usesInProcessEngine, coordinator.brokerStatus?.enabled != false else {
            if restart { session.restart() } else { _ = session.start() }
            return
        }
        let root = LocalPTYSession.resolveWorkingDirectory(session.directory)
        let timeout: TimeInterval = coordinator.brokerStatus?.enabled == true ? 0.35 : 0.2
        Task { @MainActor [weak self, weak session] in
            guard let self, let session, self.workbenchState.localPTYSessions[sessionID] === session else { return }
            let hookEnv = await coordinator.fetchSessionEnv(sessionID: sessionID, workspaceRoot: root, timeout: timeout)
            guard self.workbenchState.localPTYSessions[sessionID] === session else { return }
            if restart { session.restart(additionalEnv: hookEnv) } else { _ = session.start(additionalEnv: hookEnv) }
        }
    }

    func requestCloseLocalPTYSession(_ sessionID: UUID) {
        guard let session = workbenchState.localPTYSessions[sessionID],
              session.isRunning,
              let window = workbenchState.windowController?.window,
              window.isVisible else {
            closeLocalPTYSession(sessionID)
            return
        }
        let lang = AppLanguageStore.shared
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = lang.trFormat("停止并关闭本地会话「%@」？", session.title)
        alert.informativeText = lang.tr("关闭此标签会终止当前本地终端进程；直接关闭窗口则仅分离界面并保持后台运行。")
        let stopBtn = alert.addButton(withTitle: lang.tr("停止并关闭"))
        stopBtn.hasDestructiveAction = true
        alert.addButton(withTitle: lang.tr("取消"))
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            self.closeLocalPTYSession(sessionID)
        }
    }

    func closeLocalPTYSession(_ sessionID: UUID) {
        let wb = workbenchState
        wb.localPTYSessions.removeValue(forKey: sessionID)?.stop()
        wb.localSessions.removeAll { $0.id == sessionID }
        if wb.selectedSessionID == sessionID {
            wb.selectedSessionID = wb.localSessions.last?.id
        }
        wb.localPTYRevision &+= 1
    }

    func shutdownWorkbenchResources() {
        let wb = workbenchState
        wb.brokerCoordinator?.stop()
        let sessions = Array(wb.localPTYSessions.values)
        wb.localPTYSessions.removeAll()
        for session in sessions { session.stop() }
        wb.localPTYRevision &+= 1
    }

    /// Unified `⌘T` launch entry point for both **`This Mac`** and remote SSH / Mesh nodes.
    func launchWorkbenchSession(_ request: WorkbenchLaunchRequest) {
        installDefaultWorkbenchHooksIfNeeded()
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
        // When Go Broker is connected (`isBrokerAuthoritative`), PolicyEngine is the sole authority
        // for silent auto-approvals and `autoApprovedCount` (Wave-2 #80 fix).
        if !wb.isBrokerAuthoritative,
           approval.allowsWorkspaceGrant,
           wb.workspaceAllowedRules.contains(approval.workspaceRuleKey) {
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
        installDefaultWorkbenchHooksIfNeeded()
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
