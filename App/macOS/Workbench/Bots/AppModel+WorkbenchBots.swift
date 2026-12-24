import AppKit
import Foundation
import SSHMonCore
import SSHMonSSHMac

extension AppModel {
    // MARK: - First-Class Bot Store & Dual-Window Quota Coordinator

    /// Lazy shared `WorkbenchBotStore` persisted atomically (`0600`) under App Support `workbench_bots.json`.
    var workbenchBotStore: WorkbenchBotStore {
        let wb = workbenchApp
        if let existing = wb.botStore { return existing }
        let persistence = dataRoot.persistenceDirectory.map {
            WorkbenchBotPersistence(fileURL: $0.appendingPathComponent(WorkbenchBotPersistence.defaultFileName))
        }
        let autonomyIPC: (any AutonomyIPCClientProtocol)? = {
            #if SSHMON_MAS
            return nil
            #else
            guard !isDemo else { return nil }
            if let conforming = meshController.client as? any AutonomyIPCClientProtocol { return conforming }
            if !meshController.usesInProcessEngine {
                return MeshIPCClient(socketPath: meshController.controlSocketPath, stateDirectory: meshController.stateDirectory.path)
            }
            return nil
            #endif
        }()
        let store = WorkbenchBotStore(
            persistence: persistence,
            defaults: isDemo ? nil : defaults,
            ipcClient: autonomyIPC,
            isDemo: isDemo
        )
        wireBotStoreCallbacks(store)
        wb.botStore = store
        return store
    }

    private func wireBotStoreCallbacks(_ store: WorkbenchBotStore) {
        store.onBotRemoved = { [weak self] id in
            guard let self else { return }
            for window in workbenchWindows where window.state.selectedBotID == id {
                window.state.selectedBotID = nil
                reconcileStagePresentation(in: window.state)
            }
        }
        store.onEnsureSession = { [weak self] nodeID, directory in
            self?.spawnOwnedBotSession(on: nodeID, directory: directory)
        }
        store.onSpawnChildTerminal = { [weak self] nodeID, directory, engine, command in
            self?.spawnOwnedBotSession(on: nodeID, directory: directory, engine: engine, command: command)
        }
        store.onRunRemoteShell = { [weak self] nodeID, shellCommand in
            guard let self else { throw SSHError.localPreparationFailed("应用上下文已释放。") }
            return try await self.executeBotRemoteShell(on: nodeID, script: shellCommand, timeout: 300)
        }
        store.onRunRemoteProbe = { [weak self] nodeID, probeCommand in
            guard let self else { throw SSHError.localPreparationFailed("应用上下文已释放。") }
            let result = try await self.executeBotRemoteShell(on: nodeID, script: probeCommand, timeout: 12)
            return result.stdout
        }
        store.onFetchBrokerEnv = { [weak self] sessionID, workspaceRoot in
            guard let self, !self.isDemo, !self.meshController.usesInProcessEngine else { return [:] }
            return await self.workbenchBrokerCoordinator.fetchSessionEnv(
                sessionID: sessionID, workspaceRoot: workspaceRoot, timeout: 0.2
            )
        }
        store.onCaptureTerminalExcerpt = { [weak self] sessionID in
            await self?.captureSanitizedTerminalExcerpt(for: sessionID)
        }
        store.onIsViewingConversation = { [weak self] botID in
            guard let self else { return false }
            let states = self.workbenchWindows.map(\.state)
            return states.contains {
                let stage = self.resolveWorkbenchStage(in: $0)
                return stage.botID == botID && stage.isShowingBotConversation
            }
        }
        store.onHealthyEngines = { [weak self] excluded in
            self?.workbenchQuotaCoordinator.healthyEngines(excluding: excluded) ?? []
        }
    }

    func promoteBotSession(_ sessionID: TerminalTabID, from botID: UUID, in controller: WorkbenchWindowController?) {
        guard workbenchBotStore.detachSessionToStandalone(sessionID, from: botID) else { return }
        if let nodeID = nodeID(forSessionID: sessionID), let controller {
            selectWorkbenchSession(nodeID: nodeID, sessionID: sessionID, in: controller)
        }
        notifyWorkspaceSessionsChanged()
    }

    /// Lazy shared `WorkbenchQuotaCoordinator` (60s local Codex JSONL + daemon IPC + passive parser).
    var workbenchQuotaCoordinator: WorkbenchQuotaCoordinator {
        let wb = workbenchApp
        if let existing = wb.quotaCoordinator { return existing }
        let daemonClient: MeshIPCClient? = {
            #if SSHMON_MAS
            return nil
            #else
            guard !isDemo else { return nil }
            if let ipc = meshController.client as? MeshIPCClient { return ipc }
            if !meshController.usesInProcessEngine {
                return MeshIPCClient(socketPath: meshController.controlSocketPath, stateDirectory: meshController.stateDirectory.path)
            }
            return nil
            #endif
        }()
        let coordinator = WorkbenchQuotaCoordinator(isDemo: isDemo, daemonClient: daemonClient)
        // Quota is tab-level: the pane's tab, found through its owner, decides which Bot relays.
        coordinator.onQuotaExhausted = { [weak self] paneID, snapshot, healthyEngines in
            guard let self, let tabID = self.tabID(containingPane: paneID) else { return }
            _ = self.workbenchBotStore.handleQuotaExhausted(
                tabID: tabID, snapshot: snapshot, healthyEngines: healthyEngines
            )
            self.notifyWorkspaceSessionsChanged()
        }
        if isDemo { coordinator.seedDemoSnapshots() }
        wb.quotaCoordinator = coordinator
        return coordinator
    }

    func nodeID(forSessionID sessionID: TerminalTabID) -> UUID? {
        if workbenchApp.localSessions.contains(where: { $0.id == sessionID }) {
            return WorkbenchNodeItem.localMacNodeID
        }
        return session(byTabID: sessionID)?.server.id
    }

    func nodeName(for nodeID: UUID) -> String {
        if nodeID == WorkbenchNodeItem.localMacNodeID { return "This Mac" }
        return states[nodeID]?.server.name ?? servers.first(where: { $0.id == nodeID })?.name ?? "远端节点"
    }

    // MARK: - Navigation, Sheet Trigger & Hybrid Stage Mode

    func presentCreateBotSheet(
        for nodeID: UUID? = nil,
        directory: String? = nil,
        in controller: WorkbenchWindowController? = nil
    ) {
        let resolvedController = controller ?? workbenchRouter.ensureWindow()
        let wb = resolvedController.state
        let targetNode = nodeID ?? wb.selectedNodeID
        let cleanDir = directory?.trimmingCharacters(in: .whitespacesAndNewlines)
        wb.createBotInitialNodeID = targetNode
        wb.createBotInitialDirectory = (cleanDir?.isEmpty == false) ? cleanDir! : "~"
        wb.createBotSheetPresented = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.workbenchBotStore.refreshDiscovery(for: WorkbenchNodeItem.localMacNodeID)
            if targetNode != WorkbenchNodeItem.localMacNodeID {
                await self.workbenchBotStore.refreshDiscovery(for: targetNode)
            }
        }
    }

    func selectWorkbenchBot(
        _ botID: UUID,
        stageMode: WorkbenchBotStageMode = .conversation,
        in controller: WorkbenchWindowController? = nil
    ) {
        let resolvedController = controller ?? workbenchRouter.ensureWindow()
        let wb = resolvedController.state
        let store = workbenchBotStore
        guard let bot = store.bot(id: botID) else { return }

        wb.selectedBotID = botID
        wb.botStageMode = stageMode
        wb.botComposerVisible = true
        wb.terminalCmdKBarVisible = false

        if stageMode.isConversation {
            store.markRead(botID)
        }

        let visibleWin = resolvedController.window.isVisible ? resolvedController.window : nil
        let stage = resolveWorkbenchStage(in: wb)
        if let terminal = stage.terminal, let hostNodeID = nodeID(forSessionID: terminal.tabID) {
            wb.selectedNodeID = hostNodeID
            wb.selectedSessionID = terminal.tabID
            let isLocal = terminal.isLocal
            wb.reconcileCompanionTab(isLocal: isLocal)
            if isLocal {
                syncWorkbenchPresentedRemoteSession(to: nil, in: wb)
                syncWorkbenchPresentedSFTP(for: nil, in: wb)
                if !stage.isShowingBotConversation { workbenchApp.localTabs[terminal.tabID]?.displaySession.focus(in: visibleWin) }
            } else {
                selectedID = hostNodeID
                setActiveTerminalTab(terminal.tabID)
                syncWorkbenchPresentedRemoteSession(
                    to: visibleWin != nil ? terminal.tabID : nil, in: wb,
                    activateIn: visibleWin, focus: !stage.isShowingBotConversation
                )
            }
        } else {
            let primary = bot.primaryNodeID
            wb.selectedNodeID = primary
            wb.selectedSessionID = bot.sessionForDisplay(selected: wb.selectedSessionID)
            wb.reconcileCompanionTab(isLocal: primary == WorkbenchNodeItem.localMacNodeID)
            syncWorkbenchPresentedRemoteSession(to: nil, in: wb)
        }
        resolvedController.updateWindowTitle()
        refreshDetailVisibility()
    }

    func switchBotToConversation(botID: UUID, in controller: WorkbenchWindowController? = nil) {
        selectWorkbenchBot(botID, stageMode: .conversation, in: controller)
    }

    func switchBotActiveSession(botID: UUID, sessionID: TerminalTabID, in controller: WorkbenchWindowController? = nil) {
        selectWorkbenchBot(botID, stageMode: .terminal(sessionID), in: controller)
    }

    func openOrFocusBotChildCLI(
        botID: UUID,
        preferredSessionID: TerminalTabID? = nil,
        openInSplit: Bool = false,
        in controller: WorkbenchWindowController? = nil
    ) {
        let resolvedController = controller ?? workbenchRouter.ensureWindow()
        let wb = resolvedController.state
        let store = workbenchBotStore
        guard let bot = store.bot(id: botID) else { return }

        let targetSessionID: TerminalTabID?
        if let preferred = preferredSessionID, bot.sessionIDs.contains(preferred) {
            targetSessionID = preferred
        } else if let existing = bot.sessionForDisplay(selected: wb.selectedSessionID) ?? bot.sessionIDs.first {
            targetSessionID = existing
        } else {
            let primaryName = nodeName(for: bot.primaryNodeID)
            targetSessionID = store.openChildCLITerminal(
                for: bot.id,
                nodeID: bot.primaryNodeID,
                engine: bot.activeEngine,
                workingDirectory: bot.workingDirectory,
                resumePrimaryRef: bot.primaryCLISessionRef != nil,
                nodeName: primaryName
            )
        }
        guard let sid = targetSessionID else { return }
        wb.selectedSessionID = sid
        if openInSplit {
            wb.botSplitTerminalVisible = true
            selectWorkbenchBot(bot.id, stageMode: .conversation, in: resolvedController)
        } else {
            selectWorkbenchBot(bot.id, stageMode: .terminal(sid), in: resolvedController)
        }
    }

    func toggleBotSplitTerminal(for botID: UUID, in controller: WorkbenchWindowController? = nil) {
        let resolvedController = controller ?? workbenchRouter.ensureWindow()
        let wb = resolvedController.state
        if wb.botSplitTerminalVisible {
            wb.botSplitTerminalVisible = false
            selectWorkbenchBot(botID, stageMode: .conversation, in: resolvedController)
        } else {
            openOrFocusBotChildCLI(botID: botID, openInSplit: true, in: resolvedController)
        }
    }

    @discardableResult
    func createAndSelectWorkbenchBot(
        name: String = "",
        targetNodeID: UUID? = nil,
        workingDirectory: String = "~",
        engine: String = "auto",
        spriteID: PixelSpriteID? = nil,
        approvalMode: ApprovalMode? = nil,
        quotaStrategy: QuotaExhaustedStrategy? = nil,
        goal: String = "",
        in controller: WorkbenchWindowController? = nil
    ) -> WorkbenchBot {
        let resolvedController = controller ?? workbenchRouter.ensureWindow()
        let wb = resolvedController.state
        let node = targetNodeID ?? wb.selectedNodeID
        let bot = workbenchBotStore.createBot(
            name: name, goal: goal, primaryNodeID: node, workingDirectory: workingDirectory,
            engine: engine, approvalMode: approvalMode, quotaStrategy: quotaStrategy, spriteID: spriteID
        )
        selectWorkbenchBot(bot.id, stageMode: .conversation, in: resolvedController)
        if !goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            _ = workbenchBotStore.sendConversationMessage(goal, for: bot.id)
        }
        wb.botComposerFocusRevision &+= 1
        return workbenchBotStore.bot(id: bot.id) ?? bot
    }

    func toggleWorkbenchCommandBar(in controller: WorkbenchWindowController? = nil) {
        let resolvedController = controller ?? workbenchRouter.ensureWindow()
        let wb = resolvedController.state
        if let botID = wb.selectedBotID {
            if !wb.botStageMode.isConversation {
                switchBotToConversation(botID: botID, in: resolvedController)
            }
            wb.botComposerVisible = true
            wb.botComposerFocusRevision &+= 1
        } else if wb.pinTerminalAIBar {
            wb.terminalCmdKBarVisible = true
            wb.botComposerFocusRevision &+= 1
        } else {
            wb.terminalCmdKBarVisible.toggle()
            if wb.terminalCmdKBarVisible { wb.botComposerFocusRevision &+= 1 }
        }
    }

    @discardableResult
    func summonWorkbenchBotFromTerminal(
        goal: String,
        nodeID: UUID,
        directory: String?,
        existingSessionID: TerminalTabID? = nil,
        in controller: WorkbenchWindowController? = nil
    ) -> WorkbenchBot? {
        let trimmed = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let resolvedController = controller ?? workbenchRouter.ensureWindow()
        let wb = resolvedController.state
        let bot = workbenchBotStore.summonBot(
            goal: trimmed, nodeID: nodeID, directory: directory, existingSessionID: existingSessionID
        )
        wb.terminalCmdKBarVisible = false
        selectWorkbenchBot(bot.id, stageMode: .conversation, in: resolvedController)
        return bot
    }

    func latestStandaloneSessionID(for nodeID: UUID) -> TerminalTabID? {
        let owned = workbenchApp.botStore?.ownedSessionIDs ?? []
        if nodeID == WorkbenchNodeItem.localMacNodeID {
            return WorkbenchStageResolution.fallbackStandaloneSessionID(
                from: workbenchApp.localSessions.map(\.id),
                botOwnedSessionIDs: owned
            )
        }
        return WorkbenchStageResolution.fallbackStandaloneSessionID(
            from: sessions(for: nodeID).map(\.tabID),
            botOwnedSessionIDs: owned
        )
    }

    func standaloneSessionCount(for nodeID: UUID) -> Int {
        if nodeID == WorkbenchNodeItem.localMacNodeID {
            let owned = workbenchApp.botStore?.ownedSessionIDs ?? []
            return workbenchApp.localSessions.filter {
                WorkbenchStageResolution.isStandaloneSession($0.id, botOwnedSessionIDs: owned)
            }.count
        }
        return standaloneSessions(for: nodeID).count
    }

    /// The requesters whose approvals belong to a Bot: every pane of its tabs, local or
    /// remote, and the Bot itself.
    func requesters(boundTo bot: WorkbenchBot) -> Set<WorkbenchAgentRequester> {
        let panes = bot.sessionIDs.flatMap { tabID in
            workbenchApp.localTabs[tabID]?.leafIDs ?? session(byTabID: tabID)?.splitContainer.leafIDs ?? []
        }
        return Set(panes.map(WorkbenchAgentRequester.pane) + [.bot(bot.id)])
    }

    /// The Bot behind an agent request: the Bot itself, or the Bot owning the asking pane's tab.
    func bot(requesting requester: WorkbenchAgentRequester) -> WorkbenchBot? {
        switch requester {
        case .bot(let id): workbenchBotStore.bot(id: id)
        case .pane(let paneID): tabID(containingPane: paneID).flatMap { workbenchBotStore.bot(owningSession: $0) }
        }
    }

    func enableBotAutonomousAndApprove(_ approval: WorkbenchPendingApproval) {
        guard approval.allowsWorkspaceGrant else {
            resolveWorkbenchApproval(approval, decision: .allowOnce)
            return
        }
        if let bot = bot(requesting: approval.requester) {
            workbenchBotStore.updateApprovalMode(.autonomous, for: bot.id)
        }
        resolveWorkbenchApproval(approval, decision: .allowWorkspace)
    }
}
