import AppKit
import Foundation
import SSHMonCore
import SSHMonSSHMac

extension AppModel {
    // MARK: - Hooks, Netd-Hosted Local PTY Lifecycle & Approval Resolution

    func installDefaultWorkbenchHooksIfNeeded() {
        let wb = workbenchApp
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
    func spawnLocalPTYSession(_ request: WorkbenchLaunchRequest) -> TerminalTabID? {
        guard !isDemo else { return nil }
        let session = makeLocalPane(request)
        let tabID = TerminalTabID()
        registerLocalPTYSession(session, as: tabID)
        launchOrRestartLocalPTY(session, restart: false)
        return tabID
    }

    /// Registers a tab under the identity the caller owns: a fresh one for a new tab,
    /// the persisted one on cold restore. A tab's identity never names a pane, because a
    /// pane's ID is also its archive identity and can come back as a new tab after it was
    /// replaced in this one.
    func registerLocalPTYSession(_ session: LocalPTYSession, as tabID: TerminalTabID) {
        let tab = TerminalSplitContainer(
            id: tabID,
            root: session,
            make: { [weak self] source, _ in
                self?.makeLocalPane(.init(nodeID: WorkbenchNodeItem.localMacNodeID,
                                          directory: source.workingDirectory, preset: .loginShell, customCommand: ""))
            },
            install: { [weak self] pane in self?.bindLocalPane(pane, tabID: tabID) },
            launch: { [weak self] pane, source in
                self?.launchOrRestartLocalPTY(pane, restart: false)
                pane.focus(in: source.terminal.window)
            },
            confirmation: terminalCloseConfirmation,
            closeTab: { [weak self] id, window in self?.requestCloseLocalPTYSession(id, in: window) },
            changed: { [weak self] in
                self?.refreshLocalTab(tabID)
                self?.persistWorkspaceLayoutManifest()
            }
        )
        tab.onPaneCommandFinished = { [weak self] in self?.syncBotCommandCompletion($0) }
        workbenchApp.localTabs[tabID] = tab
        bindLocalPane(session, tabID: tabID)
        workbenchApp.localSessions.append(session.toSessionItem(tabID: tabID))
        workbenchApp.localPTYRevision &+= 1
    }

    func refreshLocalTab(_ tabID: TerminalTabID) {
        let state = workbenchApp
        guard let tab = state.localTabs[tabID],
              let idx = state.localSessions.firstIndex(where: { $0.id == tabID }) else { return }
        let updated = tab.displaySession.toSessionItem(
            tabID: tabID,
            pendingApproval: state.localSessions[idx].pendingApproval
        )
        guard state.localSessions[idx] != updated else { return }
        state.localSessions[idx] = updated
        state.localPTYRevision &+= 1
    }

    private func bindLocalPane(_ session: LocalPTYSession, tabID: TerminalTabID) {
        session.tab = workbenchApp.localTabs[tabID]
        session.onStateChanged = { [weak self] in self?.refreshLocalTab(tabID) }
        let owner = { [weak self, weak session] in
            self?.workbenchWindow(for: session?.terminal.window)
        }
        session.onNewTabRequested = { [weak self] in
            guard let controller = owner() else { return }
            self?.workbenchRouter.openInstantShell(on: WorkbenchNodeItem.localMacNodeID, in: controller)
        }
        session.onNewTabInCurrentDirectoryRequested = { [weak self, weak session] in
            guard let controller = owner(), let session else { return }
            self?.workbenchRouter.openInstantShell(
                on: WorkbenchNodeItem.localMacNodeID,
                in: controller,
                directory: session.workingDirectory
            )
        }
        bindManagement(to: session.terminal)
        if session.isSharedGuestSession {
            let paneID = session.id
            session.canTerminateSharedGuest = { [weak self] in
                self?.canTerminateSharedGuestPane(paneID) ?? false
            }
            session.onTerminateSharedGuest = { [weak self, weak session] in
                guard let self, let session else { return }
                self.requestTerminateSharedGuestPane(session.id, in: session.terminal.window)
            }
        }
        session.onSwitchTabByDeltaRequested = { [weak self] delta in
            guard let controller = owner() else { return }
            self?.workbenchRouter.stepActiveSession(by: delta, in: controller)
        }
        session.onSelectTabIndexRequested = { [weak self] digit in
            guard let controller = owner() else { return }
            self?.workbenchRouter.selectSession(atShortcutIndex: digit, in: controller)
        }
        session.onOpenCommandPaletteRequested = { [weak self] in
            guard let controller = owner() else { return }
            self?.presentCommandPalette(in: controller)
        }
        session.onOutputChunk = { [weak self, weak session] text in
            guard let self, let session else { return }
            let botEngine = session.tab.flatMap { self.workbenchApp.botStore?.bot(owningSession: $0.id) }?.canonicalAgentKind
            let kind = botEngine ?? session.agentKind?.canonicalKind ?? .claude
            self.workbenchQuotaCoordinator.ingestTerminalText(text, agentKind: kind, nodeID: "local", paneID: session.id)
        }
    }

    func restartLocalPTYSession(_ sessionID: TerminalPaneID, in controller: WorkbenchWindowController?) {
        guard !isDemo, let session = workbenchApp.localPTYSessions[sessionID] else { return }
        if session.requiresFreshSessionForNewLaunch {
            launchWorkbenchSession(session.launchRequest, in: controller)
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

    /// `⌘W` / close-tab on a local session: requires explicit user confirmation through
    /// `MacTerminalCloseConfirmation` whenever a live attachment exists (`P2-0506-confirm-target`).
    private func requestCloseLocalPTYSession(_ sessionID: TerminalPaneID, in window: NSWindow?) {
        guard let session = workbenchApp.localPTYSessions[sessionID] else {
            return
        }
        if session.isDemo || session.isSharedGuestSession {
            Task { @MainActor [weak self] in
                await session.detach()
                self?.settleLocalPTYForgetOutcome(.forgotten, sessionID: sessionID)
            }
            return
        }
        if let identity = session.currentAttachmentIdentity {
            let preferredWindow = window ?? session.terminal.window ?? NSApp.keyWindow
            let confirmed: @MainActor (MacConfirmedTermination) -> Void = { [weak self] confirmation in
                Task { @MainActor [weak self] in
                    await self?.closeLocalPTYSession(sessionID, confirmation: confirmation)
                }
            }
            terminalCloseConfirmation.confirmCloseLocalSession(title: session.title, sessionID: sessionID,
                identity: identity, in: preferredWindow, onConfirm: confirmed)
            return
        }
        Task { @MainActor [weak self] in
            await self?.closeUnattachedLocalPTYSession(sessionID)
        }
    }

    @discardableResult
    func closeLocalPTYSession(
        _ sessionID: TerminalPaneID,
        confirmation: MacConfirmedTermination
    ) async -> TerminalForgetOutcome {
        guard let session = workbenchApp.localPTYSessions[sessionID] else {
            return .forgotten
        }
        let outcome = await session.terminateAndForget(confirmed: confirmation)
        settleLocalPTYForgetOutcome(outcome, sessionID: sessionID)
        return outcome
    }

    @discardableResult
    func closeUnattachedLocalPTYSession(_ sessionID: TerminalPaneID) async -> TerminalForgetOutcome {
        guard let session = workbenchApp.localPTYSessions[sessionID] else {
            return .forgotten
        }
        let outcome = await session.closeUnattachedPane()
        settleLocalPTYForgetOutcome(outcome, sessionID: sessionID)
        return outcome
    }

    func settleLocalPTYForgetOutcome(_ outcome: TerminalForgetOutcome, sessionID: TerminalPaneID) {
        if outcome == .forgotten {
            guard let tab = workbenchApp.localTab(containingPane: sessionID) else { return }
            if tab.hasSplits {
                tab.removeSettledPane(sessionID)
                return
            }
            workbenchApp.localTabs.removeValue(forKey: tab.id)
            removeLocalPTYTabMetadata(tab.id)
            persistWorkspaceLayoutManifest()
        } else {
            workbenchApp.localPTYRevision &+= 1
        }
    }

    /// App/window teardown MUST save final checkpoints and detach without killing netd-hosted local PTYs.
    func shutdownWorkbenchResourcesAsync() async {
        sessionCatalog.events?.cancel()
        let wb = workbenchApp
        wb.brokerCoordinator?.stop()
        wb.quotaCoordinator?.stop()
        wb.botStore?.shutdownAllTurns()
        await wb.copilotCoordinator?.shutdown()
        let sessions = Array(wb.localPTYSessions.values)
        wb.localTabs.removeAll()
        await withTaskGroup(of: Void.self) { group in
            for session in sessions {
                group.addTask {
                    await session.saveCheckpoint()
                    await session.detach()
                }
            }
        }
        wb.localPTYRevision &+= 1
    }

    func shutdownWorkbenchResources() {
        Task { @MainActor [weak self] in await self?.shutdownWorkbenchResourcesAsync() }
    }

    /// Unified launch entry point for both **`This Mac`** and remote SSH / Direct nodes.
    func launchWorkbenchSession(_ request: WorkbenchLaunchRequest, in controller: WorkbenchWindowController? = nil) {
        installDefaultWorkbenchHooksIfNeeded()
        let resolvedController = controller ?? workbenchRouter.ensureWindow()
        let targetState = resolvedController.state
        targetState.selectedBotID = nil
        targetState.selectedNodeID = request.nodeID
        targetState.expandedNodeIDs.insert(request.nodeID)

        if request.nodeID == WorkbenchNodeItem.localMacNodeID {
            targetState.reconcileCompanionTab(isLocal: true)
            syncWorkbenchPresentedRemoteSession(to: nil, in: targetState)
            syncWorkbenchPresentedSFTP(for: nil, in: targetState)
            guard let spawnedID = workbenchApp.onSpawnLocalPTYSession?(request) ?? spawnDemoSession(request) else {
                targetState.lastLaunchNotice = "无法启动本地终端：本地后台服务未就绪或当前策略不允许。"
                resolvedController.updateWindowTitle()
                return
            }
            targetState.selectedSessionID = spawnedID
            targetState.lastLaunchNotice = nil
            if resolvedController.window.isVisible {
                workbenchApp.localTabs[spawnedID]?.displaySession.focus(in: resolvedController.window)
            }
            resolvedController.updateWindowTitle()
            persistWorkspaceLayoutManifest()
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
        targetState.selectedSessionID = created.tabID
        targetState.lastLaunchNotice = nil
        selectedID = request.nodeID
        if let cmd = request.resolvedCommand {
            created.sendShellCommand(cmd, execute: true)
        }
        if !resolvedController.window.isVisible {
            resolvedController.present(focus: true)
        }
        syncWorkbenchPresentedRemoteSession(to: created.tabID, in: targetState, activateIn: resolvedController.window, focus: true)
        resolvedController.updateWindowTitle()
        persistWorkspaceLayoutManifest()
        notifyWorkspaceSessionsChanged()
    }

    private func spawnDemoSession(_ request: WorkbenchLaunchRequest) -> TerminalTabID? {
        guard isDemo else { return nil }
        let session = makeLocalPane(request)
        let tabID = TerminalTabID()
        registerLocalPTYSession(session, as: tabID)
        session.start()
        return tabID
    }

    // MARK: - Approvals

    func focusWorkbenchApproval(_ approval: WorkbenchPendingApproval, in controller: WorkbenchWindowController? = nil) {
        // An approval belongs to its requester. A Bot's own request opens the Bot's
        // conversation, whose approval bar shows it; a pane's request selects the pane's tab.
        let paneID: TerminalPaneID
        switch approval.requester {
        case .bot(let botID):
            selectWorkbenchBot(botID, stageMode: .conversation, in: workbenchRouter.ensureWindow(preferred: controller))
            return
        case .pane(let id):
            paneID = id
        }
        if focusDisplayedWorkbenchTerminal(tabID: nil, paneID: paneID) { return }
        let target = workbenchRouter.ensureWindow(preferred: controller)
        if let tab = workbenchApp.localTab(containingPane: paneID) {
            tab.focus(paneID, makeFirstResponder: false)
            selectWorkbenchSession(nodeID: WorkbenchNodeItem.localMacNodeID, sessionID: tab.id, in: target)
        } else if let tab = remoteTab(containingPane: paneID) {
            tab.splitContainer.focus(paneID, makeFirstResponder: false)
            selectWorkbenchSession(nodeID: approval.nodeID, sessionID: tab.tabID, in: target)
        }
    }

    @discardableResult
    func enqueueWorkbenchApproval(_ approval: WorkbenchPendingApproval) -> Bool {
        let wb = workbenchApp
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
        workbenchApp.autoApprovedCount += count
    }

    func resolveWorkbenchApproval(_ approval: WorkbenchPendingApproval, decision: WorkbenchApprovalDecision) {
        installDefaultWorkbenchHooksIfNeeded()
        let wb = workbenchApp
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
                || (approval.requester.paneID.map { wb.localTabs[local.id]?.contains($0) == true } == true
                    && local.pendingApproval != nil) {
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
        if approval.id.hasPrefix("probe-"), let paneID = approval.requester.paneID {
            TerminalApprovalRegistry.shared.remove(paneID: paneID)
        }
        wb.onResolveApproval?(approval, effectiveDecision)
    }

    // MARK: - Private Helpers

    private func removeLocalPTYTabMetadata(_ sessionID: TerminalTabID) {
        let wb = workbenchApp
        wb.localSessions.removeAll { $0.id == sessionID }
        wb.botStore?.removeClosedSession(sessionID)
        let owned = wb.botStore?.ownedSessionIDs ?? []
        let fallback = WorkbenchStageResolution.fallbackStandaloneSessionID(
            from: wb.localSessions.map(\.id),
            botOwnedSessionIDs: owned
        )
        for controller in workbenchWindows where controller.state.selectedSessionID == sessionID {
            controller.state.selectedSessionID = fallback
        }
        wb.localPTYRevision &+= 1
    }

    func resolveLocalPTYLauncher() -> any AirTTYLocalPTYLaunching {
        #if SSHMON_MAS
        return AirTTYUnsupportedLocalPTYLauncher()
        #else
        if meshController.usesInProcessEngine {
            return AirTTYUnsupportedLocalPTYLauncher(message: "当前未连接独立本地后台服务，无法托管本机终端。")
        }
        if meshController.usesInjectedIPCClient, let injected = meshController.client as? any AirTTYLocalPTYLaunching {
            return injected
        }
        let socketPath = meshController.controlSocketPath
        let stateDirectory = meshController.stateDirectory.path
        if let cached = sharedLocalPTYClient,
           cached.socketPath == socketPath,
           cached.stateDirectory == stateDirectory {
            return cached
        }
        let client = AirTTYLocalPTYClient(
            socketPath: socketPath,
            stateDirectory: stateDirectory
        )
        sharedLocalPTYClient = client
        return client
        #endif
    }

}
