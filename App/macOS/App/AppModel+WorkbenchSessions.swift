import AppKit
import Foundation
import SSHMonCore
import SSHMonSSHMac

extension AppModel {
    // MARK: - Hooks, Netd-Hosted Local PTY Lifecycle & Approval Resolution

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
            appearanceStore: terminalAppearanceStore,
            connectionService: connectionService,
            localPTYLauncher: resolveLocalPTYLauncher(),
            checkpoints: makeLocalPTYCheckpointStore(),
            checkpointing: nil,
            isDirectDaemon: !meshController.usesInProcessEngine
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
                directory: session?.workingDirectory ?? "~"
            )
        }
        session.onCloseRequested = { [weak self] in
            self?.requestCloseLocalPTYSession(sessionID)
        }
        session.onRetryForgetRequested = { [weak self] in
            guard let self else { return }
            Task { @MainActor [weak self] in
                _ = await self?.forgetLocalPTYSession(sessionID, terminating: false)
            }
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
        if session.requiresFreshSessionForNewLaunch {
            _ = spawnLocalPTYSession(session.launchRequest)
            return
        }
        launchOrRestartLocalPTY(session, restart: true)
    }

    private func launchOrRestartLocalPTY(_ session: LocalPTYSession, restart: Bool) {
        // Delegate secret hook token/endpoint/sessionId to netd (`injectHookEnv`) so broker tokens
        // never cross App memory, while passing non-secret `AIRTTY_WORKSPACE_ROOT` so Tier C
        // out-of-workspace write escalation (`mesh/agent/policy.go:385`) remains enforced.
        let shouldInjectHookEnv = !meshController.usesInProcessEngine
            && workbenchBrokerCoordinator.brokerStatus?.enabled != false
        let workspaceEnv: [String: String] = shouldInjectHookEnv
            ? ["AIRTTY_WORKSPACE_ROOT": LocalPTYSession.resolveWorkingDirectory(session.directory)]
            : [:]
        if restart {
            session.restart(additionalEnv: workspaceEnv, injectHookEnv: shouldInjectHookEnv)
        } else {
            session.start(additionalEnv: workspaceEnv, injectHookEnv: shouldInjectHookEnv)
        }
    }

    /// `⌘W` / close-tab on a local session: requests host termination when running (confirming first
    /// with a non-default destructive button per HIG `alerts.md`), and only removes the tab after
    /// `forget(terminating: true)` settles `.forgotten` (§13.8.2).
    func requestCloseLocalPTYSession(_ sessionID: UUID, in controller: WorkbenchWindowController? = nil) {
        guard let session = workbenchState.localPTYSessions[sessionID],
              session.isRunning,
              let window = (controller ?? workbenchWindowController)?.window,
              window.isVisible else {
            Task { @MainActor [weak self] in
                await self?.closeLocalPTYSession(sessionID)
            }
            return
        }
        let lang = AppLanguageStore.shared
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = lang.trFormat("结束并关闭本地会话「%@」？", session.title)
        alert.informativeText = lang.tr("进程将被结束且无法恢复；如需保持后台运行，请改用「分离标签」。")
        let stopBtn = alert.addButton(withTitle: lang.tr("结束进程"))
        stopBtn.hasDestructiveAction = true
        stopBtn.keyEquivalent = ""
        let cancelBtn = alert.addButton(withTitle: lang.tr("取消"))
        cancelBtn.keyEquivalent = "\u{1b}"
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            Task { @MainActor [weak self] in
                await self?.closeLocalPTYSession(sessionID)
            }
        }
    }

    @discardableResult
    func closeLocalPTYSession(_ sessionID: UUID) async -> TerminalForgetOutcome {
        guard let session = workbenchState.localPTYSessions[sessionID] else {
            removeLocalPTYTabMetadata(sessionID)
            return .forgotten
        }
        let outcome = await session.forget(terminating: true)
        if outcome == .forgotten {
            workbenchState.localPTYSessions.removeValue(forKey: sessionID)
            removeLocalPTYTabMetadata(sessionID)
        } else {
            workbenchState.localPTYRevision &+= 1
        }
        return outcome
    }

    /// Detaches the UI tab while keeping the netd-hosted background process alive (non-destructive).
    func detachLocalPTYSession(_ sessionID: UUID) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let session = self.workbenchState.localPTYSessions.removeValue(forKey: sessionID) {
                await session.detach()
            }
            self.removeLocalPTYTabMetadata(sessionID)
        }
    }

    /// Explicit "忘记会话" action: defaults to history-only removal on active sessions, with
    /// non-default destructive termination option (User Ruling D / 2026-12-22 ruling).
    func requestForgetLocalPTYSession(_ sessionID: UUID, in controller: WorkbenchWindowController? = nil) {
        guard let session = workbenchState.localPTYSessions[sessionID],
              let window = (controller ?? workbenchWindowController)?.window,
              window.isVisible else {
            Task { @MainActor [weak self] in
                _ = await self?.forgetLocalPTYSession(sessionID, terminating: false)
            }
            return
        }
        let lang = AppLanguageStore.shared
        let alert = NSAlert()
        alert.alertStyle = .warning
        if session.isRunning {
            alert.messageText = lang.trFormat("忘记本地会话「%@」？", session.title)
            alert.informativeText = lang.tr("历史画面将被删除；可选择仅删除历史并保留后台进程，或同时结束正在运行的进程。")
            _ = alert.addButton(withTitle: lang.tr("仅删除历史"))
            let killBtn = alert.addButton(withTitle: lang.tr("结束进程并删除"))
            killBtn.hasDestructiveAction = true
            killBtn.keyEquivalent = ""
            let cancelBtn = alert.addButton(withTitle: lang.tr("取消"))
            cancelBtn.keyEquivalent = "\u{1b}"
            alert.beginSheetModal(for: window) { [weak self] response in
                guard let self else { return }
                switch response {
                case .alertFirstButtonReturn:
                    Task { @MainActor [weak self] in _ = await self?.forgetLocalPTYSession(sessionID, terminating: false) }
                case .alertSecondButtonReturn:
                    Task { @MainActor [weak self] in _ = await self?.forgetLocalPTYSession(sessionID, terminating: true) }
                default:
                    break
                }
            }
        } else {
            alert.messageText = lang.trFormat("删除本地会话「%@」的历史记录？", session.title)
            alert.informativeText = lang.tr("历史画面将被删除且无法恢复。")
            let deleteBtn = alert.addButton(withTitle: lang.tr("删除历史"))
            deleteBtn.hasDestructiveAction = true
            deleteBtn.keyEquivalent = ""
            let cancelBtn = alert.addButton(withTitle: lang.tr("取消"))
            cancelBtn.keyEquivalent = "\u{1b}"
            alert.beginSheetModal(for: window) { [weak self] response in
                guard let self, response == .alertFirstButtonReturn else { return }
                Task { @MainActor [weak self] in _ = await self?.forgetLocalPTYSession(sessionID, terminating: false) }
            }
        }
    }

    @discardableResult
    func forgetLocalPTYSession(_ sessionID: UUID, terminating: Bool) async -> TerminalForgetOutcome {
        guard let session = workbenchState.localPTYSessions[sessionID] else {
            removeLocalPTYTabMetadata(sessionID)
            return .forgotten
        }
        let outcome = await session.forget(terminating: terminating)
        if outcome == .forgotten {
            workbenchState.localPTYSessions.removeValue(forKey: sessionID)
            removeLocalPTYTabMetadata(sessionID)
        } else {
            workbenchState.localPTYRevision &+= 1
        }
        return outcome
    }

    /// App/window teardown MUST detach without killing netd-hosted local PTY processes.
    func shutdownWorkbenchResources() {
        let wb = workbenchState
        wb.brokerCoordinator?.stop()
        wb.quotaCoordinator?.stop()
        wb.botStore?.shutdownAllTurns()
        let sessions = Array(wb.localPTYSessions.values)
        wb.localPTYSessions.removeAll()
        for session in sessions {
            Task { @MainActor in await session.detach() }
        }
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
            if isDemo {
                let demoSession = LocalPTYSession(
                    request: request,
                    isDemo: true,
                    isDark: resolvedWorkbenchIsDark,
                    defaults: defaults,
                    appearanceStore: terminalAppearanceStore,
                    connectionService: nil,
                    localPTYLauncher: nil,
                    checkpoints: makeLocalPTYCheckpointStore(),
                    checkpointing: nil,
                    isDirectDaemon: false
                )
                demoSession.start()
                shared.localPTYSessions[demoSession.id] = demoSession
                shared.localSessions.append(demoSession.toSessionItem())
                targetState.selectedSessionID = demoSession.id
                shared.selectedSessionID = (targetState === shared) ? demoSession.id : shared.selectedSessionID
                targetState.lastLaunchNotice = nil
                shared.localPTYRevision &+= 1
                resolvedController?.updateWindowTitle()
                return
            }
            let failureNotice = "无法启动本地终端：本地后台服务未就绪或当前策略不允许。"
            targetState.lastLaunchNotice = failureNotice
            shared.lastLaunchNotice = failureNotice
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
                    launchCommand: local.launchCommand,
                    agentKind: local.agentKind,
                    turnState: local.turnState == .waitingApproval ? .idle : local.turnState,
                    pendingApproval: nil,
                    hasCompletedUnreadTask: local.hasCompletedUnreadTask,
                    isOffline: local.isOffline,
                    isDemoPreview: local.isDemoPreview
                )
            }
        }
        if approval.id.hasPrefix("probe-") {
            TerminalApprovalRegistry.shared.remove(paneID: approval.sessionID)
        }
        wb.onResolveApproval?(approval, effectiveDecision)
    }

    // MARK: - Private Helpers

    private func removeLocalPTYTabMetadata(_ sessionID: UUID) {
        let wb = workbenchState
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

    private func resolveLocalPTYLauncher() -> any AirTTYLocalPTYLaunching {
        #if SSHMON_MAS
        return AirTTYUnsupportedLocalPTYLauncher()
        #else
        if meshController.usesInProcessEngine {
            return AirTTYUnsupportedLocalPTYLauncher(message: "当前未连接独立本地后台服务，无法托管本机终端。")
        }
        if meshController.usesInjectedIPCClient, let injected = meshController.client as? any AirTTYLocalPTYLaunching {
            return injected
        }
        return AirTTYLocalPTYClient(
            socketPath: meshController.controlSocketPath,
            stateDirectory: meshController.stateDirectory.path
        )
        #endif
    }

    private func makeLocalPTYCheckpointStore() -> TerminalCheckpointStore {
        let dir = isDemo
            ? FileManager.default.temporaryDirectory.appendingPathComponent("airtty-demo-checkpoints", isDirectory: true)
            : meshController.stateDirectory.appendingPathComponent("checkpoints", isDirectory: true)
        return TerminalCheckpointStore(directory: dir)
    }
}
