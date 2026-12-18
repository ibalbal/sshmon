import AppKit
import Foundation
import SSHMonCore

extension AppModel {
    // MARK: - Hooks, Local PTY Lifecycle & Approval Resolution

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

    @discardableResult
    func spawnLocalPTYSession(_ request: WorkbenchLaunchRequest) -> UUID? {
        guard !isDemo else { return nil }
        let wb = workbenchState
        let session = LocalPTYSession(
            request: request,
            isDemo: false,
            isDark: resolvedWorkbenchIsDark,
            defaults: defaults,
            appearanceStore: terminalAppearanceStore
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
            self?.workbenchRouter.openInstantShell(on: WorkbenchNodeItem.localMacNodeID)
        }
        session.onNewTabInCurrentDirectoryRequested = { [weak self, weak session] in
            guard let self else { return }
            self.workbenchRouter.openInstantShell(
                on: WorkbenchNodeItem.localMacNodeID,
                directory: session?.directory ?? "~"
            )
        }
        session.onCloseRequested = { [weak self] in
            self?.requestCloseLocalPTYSession(sessionID)
        }
        session.onSwitchTabByDeltaRequested = { [weak self] delta in
            self?.workbenchRouter.stepActiveSession(by: delta)
        }
        session.onSelectTabIndexRequested = { [weak self] digit in
            self?.workbenchRouter.selectSession(atShortcutIndex: digit)
        }
        session.onOpenCommandPaletteRequested = { [weak self] in
            self?.presentCommandPalette(preferredSession: nil)
        }
        session.onOutputChunk = { [weak self, weak session] text in
            guard let self, let session else { return }
            let botEngine = self.workbenchState.botStore?.bot(owningSession: sessionID)?.canonicalAgentKind
            let kind = botEngine ?? session.agentKind?.canonicalKind ?? .claude
            self.workbenchQuotaCoordinator.ingestTerminalText(
                text,
                agentKind: kind,
                nodeID: "local",
                sessionID: sessionID
            )
        }
        wb.localPTYSessions[sessionID] = session
        wb.localSessions.append(session.toSessionItem())
        wb.selectedSessionID = sessionID
        wb.localPTYRevision &+= 1

        launchOrRestartLocalPTY(session, restart: false)
        session.focus(in: workbenchWindowController?.window)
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

    func requestCloseLocalPTYSession(_ sessionID: UUID, in controller: WorkbenchWindowController? = nil) {
        guard let session = workbenchState.localPTYSessions[sessionID],
              session.isRunning,
              let window = (controller ?? workbenchWindowController)?.window,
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
        wb.botStore?.removeClosedSession(sessionID)
        let fallback = wb.localSessions.last?.id
        if wb.selectedSessionID == sessionID {
            wb.selectedSessionID = fallback
        }
        for controller in wb.windowControllers where controller.state.selectedSessionID == sessionID {
            controller.state.selectedSessionID = fallback
        }
        wb.localPTYRevision &+= 1
    }

    func shutdownWorkbenchResources() {
        let wb = workbenchState
        wb.brokerCoordinator?.stop()
        wb.quotaCoordinator?.stop()
        wb.botStore?.shutdownAllTurns()
        let sessions = Array(wb.localPTYSessions.values)
        wb.localPTYSessions.removeAll()
        for session in sessions { session.stop() }
        wb.localPTYRevision &+= 1
    }

    /// Unified launch entry point for both **`This Mac`** and remote SSH / Direct nodes.
    func launchWorkbenchSession(_ request: WorkbenchLaunchRequest, in controller: WorkbenchWindowController? = nil) {
        installDefaultWorkbenchHooksIfNeeded()
        let resolvedController = controller ?? workbenchWindowController
        let targetState = resolvedController?.state ?? workbenchState
        let shared = workbenchState
        targetState.selectedBotID = nil
        targetState.selectedNodeID = request.nodeID
        targetState.expandedNodeIDs.insert(request.nodeID)

        if request.nodeID == WorkbenchNodeItem.localMacNodeID {
            targetState.reconcileCompanionTab(isLocal: true)
            syncWorkbenchPresentedRemoteSession(to: nil, in: targetState)
            syncWorkbenchPresentedSFTP(for: nil, in: targetState)
            if let spawnedID = shared.onSpawnLocalPTYSession?(request) {
                targetState.selectedSessionID = spawnedID
                targetState.lastLaunchNotice = nil
                shared.lastLaunchNotice = nil
                if let win = resolvedController?.window, win.isVisible {
                    localPTYSession(for: spawnedID)?.focus(in: win)
                }
                resolvedController?.updateWindowTitle()
                return
            }
            let dir = request.normalizedDirectory.isEmpty ? "~" : request.normalizedDirectory
            let cmd = request.resolvedCommand
            let item = WorkbenchSessionItem(
                id: UUID(),
                nodeID: WorkbenchNodeItem.localMacNodeID,
                title: cmd ?? "zsh",
                directory: dir,
                statusText: isDemo ? "演示模式（本地终端预览）" : "本地终端已就绪",
                isConnected: isDemo,
                isDetached: false,
                hasUnreadOutput: false,
                isLocalScaffold: true,
                launchCommand: cmd,
                agentKind: request.preset.agentKind,
                turnState: .idle,
                pendingApproval: nil
            )
            shared.localSessions.append(item)
            targetState.selectedSessionID = item.id
            shared.selectedSessionID = (targetState === shared) ? item.id : shared.selectedSessionID
            targetState.lastLaunchNotice = "已在 This Mac 创建「\(item.title)」会话（\(dir)）。"
            shared.localPTYRevision &+= 1
            resolvedController?.updateWindowTitle()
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
        targetState.reconcileCompanionTab(isLocal: false)
        targetState.selectedSessionID = created.id
        targetState.lastLaunchNotice = nil
        selectedID = request.nodeID
        if let cmd = request.resolvedCommand {
            created.sendShellCommand(cmd, execute: true)
        }
        if let win = resolvedController?.window, win.isVisible {
            syncWorkbenchPresentedRemoteSession(to: created.id, in: targetState, activateIn: win, focus: true)
            resolvedController?.updateWindowTitle()
        } else {
            let opened = openPrimaryWorkbenchWindow(selecting: request.nodeID, focus: true)
            opened.state.selectedSessionID = created.id
            syncWorkbenchPresentedRemoteSession(to: created.id, in: opened.state, activateIn: opened.window, focus: true)
            opened.updateWindowTitle()
        }
        notifyWorkspaceSessionsChanged()
    }

    // MARK: - Approvals

    func focusWorkbenchApproval(_ approval: WorkbenchPendingApproval, in controller: WorkbenchWindowController? = nil) {
        let target = controller ?? openPrimaryWorkbenchWindow(selecting: approval.nodeID, focus: true)
        selectWorkbenchSession(nodeID: approval.nodeID, sessionID: approval.sessionID, in: target)
        target.present(focus: true)
    }

    @discardableResult
    func enqueueWorkbenchApproval(_ approval: WorkbenchPendingApproval) -> Bool {
        let wb = workbenchState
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
        let effectiveDecision: WorkbenchApprovalDecision = (decision == .allowWorkspace && !approval.allowsWorkspaceGrant)
            ? .allowOnce
            : decision
        if effectiveDecision == .allowWorkspace {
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
                    pendingApproval: nil,
                    hasCompletedUnreadTask: local.hasCompletedUnreadTask,
                    isOffline: local.isOffline
                )
            }
        }
        if approval.id.hasPrefix("probe-") {
            TerminalApprovalRegistry.shared.remove(paneID: approval.sessionID)
        }
        wb.onResolveApproval?(approval, effectiveDecision)
    }
}
