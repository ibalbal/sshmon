import AppKit
import Foundation
import SSHMonCore
import SSHMonSSHMac

extension AppModel {
    // MARK: - First-Class Bot Store & Dual-Window Quota Coordinator

    /// Lazy shared `WorkbenchBotStore` persisted atomically (`0600`) under App Support `workbench_bots.json`.
    var workbenchBotStore: WorkbenchBotStore {
        let wb = workbenchState
        if let existing = wb.botStore { return existing }
        let persistence: WorkbenchBotPersistence? = isDemo
            ? nil
            : WorkbenchBotPersistence.defaultURL().map { WorkbenchBotPersistence(fileURL: $0) }
        let autonomyIPC: (any AutonomyIPCClientProtocol)? = {
            #if SSHMON_MAS
            return nil
            #else
            guard !isDemo else { return nil }
            if let conforming = meshController.client as? any AutonomyIPCClientProtocol {
                return conforming
            }
            if !meshController.usesInProcessEngine {
                return MeshIPCClient(socketPath: meshController.controlSocketPath)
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
        store.onEnsureSession = { [weak self] nodeID, directory in
            self?.spawnOwnedBotSession(on: nodeID, directory: directory)
        }
        store.onDeliverInstruction = { [weak self] sessionID, instruction in
            self?.deliverInstruction(instruction, toSessionID: sessionID) ?? false
        }
        store.onDidPromoteSession = { [weak self] sessionID in
            guard let self else { return }
            if let nodeID = self.nodeID(forSessionID: sessionID) {
                self.selectWorkbenchSession(nodeID: nodeID, sessionID: sessionID)
            }
            self.notifyWorkspaceSessionsChanged()
        }
        wb.botStore = store
        return store
    }

    /// Lazy shared `WorkbenchQuotaCoordinator` (60s local Codex JSONL + daemon IPC + passive parser).
    /// Seeds realistic sample dual-window snapshots ONLY when `isDemo == true`.
    var workbenchQuotaCoordinator: WorkbenchQuotaCoordinator {
        let wb = workbenchState
        if let existing = wb.quotaCoordinator { return existing }
        let daemonClient: MeshIPCClient? = {
            #if SSHMON_MAS
            return nil
            #else
            guard !isDemo else { return nil }
            if let ipc = meshController.client as? MeshIPCClient {
                return ipc
            }
            if !meshController.usesInProcessEngine {
                return MeshIPCClient(socketPath: meshController.controlSocketPath)
            }
            return nil
            #endif
        }()
        let coordinator = WorkbenchQuotaCoordinator(isDemo: isDemo, daemonClient: daemonClient)
        coordinator.onQuotaExhausted = { [weak self] sessionID, snapshot, healthyEngines in
            guard let self else { return }
            _ = self.workbenchBotStore.handleQuotaExhausted(
                sessionID: sessionID,
                snapshot: snapshot,
                healthyEngines: healthyEngines
            )
            self.notifyWorkspaceSessionsChanged()
        }
        if isDemo {
            coordinator.seedDemoSnapshots()
        }
        wb.quotaCoordinator = coordinator
        return coordinator
    }

    /// Looks up the execution node hosting a given terminal session UUID (local or remote).
    func nodeID(forSessionID sessionID: UUID) -> UUID? {
        if workbenchState.localSessions.contains(where: { $0.id == sessionID }) {
            return WorkbenchNodeItem.localMacNodeID
        }
        if let remote = session(byTabID: sessionID) {
            return remote.server.id
        }
        return nil
    }

    /// Spawns a real PTY session scoped inside a Bot (without clearing `selectedBotID`).
    @discardableResult
    func spawnOwnedBotSession(on nodeID: UUID, directory: String? = nil) -> UUID? {
        installDefaultWorkbenchHooksIfNeeded()
        let dir = directory?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedDir = (dir?.isEmpty == false) ? dir! : "~"
        let request = WorkbenchLaunchRequest(
            nodeID: nodeID,
            directory: resolvedDir,
            preset: .loginShell,
            customCommand: ""
        )
        let shared = workbenchState
        if nodeID == WorkbenchNodeItem.localMacNodeID {
            if let spawnedID = shared.onSpawnLocalPTYSession?(request) {
                return spawnedID
            }
            let item = WorkbenchSessionItem(
                id: UUID(),
                nodeID: WorkbenchNodeItem.localMacNodeID,
                title: "zsh",
                directory: resolvedDir,
                statusText: isDemo ? "演示模式（本地终端预览）" : "本地终端已就绪",
                isConnected: true,
                isDetached: false,
                hasUnreadOutput: false,
                isLocalScaffold: true,
                launchCommand: nil,
                agentKind: nil,
                turnState: .idle,
                pendingApproval: nil
            )
            shared.localSessions.append(item)
            shared.localPTYRevision &+= 1
            return item.id
        }
        guard states[nodeID] != nil,
              let created = createAdditionalTerminalSession(for: nodeID) else {
            return nil
        }
        if resolvedDir != "~" {
            created.queueInitialDirectory(resolvedDir)
        }
        if isDemo {
            created.showPreview()
        }
        notifyWorkspaceSessionsChanged()
        return created.id
    }

    /// Sends a sanitized single/multi-line instruction string into a specific Bot terminal session.
    @discardableResult
    func deliverInstruction(_ rawText: String, toSessionID sessionID: UUID) -> Bool {
        let safe = DiffAgentNoteFormatter.sanitizeForTerminal(rawText, allowNewlines: false)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !safe.isEmpty else { return false }
        if let pty = localPTYSession(for: sessionID), pty.isRunning, pty.isConnected, !pty.isDemo,
           pty.terminal.acceptsShellInput {
            return WorkbenchReviewPaste.deliver(safe, to: pty.terminal)
        }
        if let remote = session(byTabID: sessionID) {
            let target = remote.splitContainer.displaySession
            guard target.status == .connected, !target.isDemo, target.terminal.acceptsShellInput else {
                return false
            }
            return WorkbenchReviewPaste.deliver(safe, to: target.terminal)
        }
        return false
    }

    // MARK: - Navigation & Unified Actions

    func selectWorkbenchBot(_ botID: UUID, in controller: WorkbenchWindowController? = nil) {
        let resolvedController = controller ?? workbenchWindowController
        let wb = resolvedController?.state ?? workbenchState
        let store = workbenchBotStore
        guard let bot = store.bot(id: botID) else { return }

        store.markRead(botID)
        wb.selectedBotID = botID
        wb.botComposerVisible = true
        wb.terminalCmdKBarVisible = false

        let visibleWin = (resolvedController?.window.isVisible == true) ? resolvedController?.window : nil
        if let sid = bot.activeSessionID ?? bot.sessionIDs.first,
           let hostNodeID = nodeID(forSessionID: sid) {
            wb.selectedNodeID = hostNodeID
            wb.selectedSessionID = sid
            let isLocal = (hostNodeID == WorkbenchNodeItem.localMacNodeID)
            wb.reconcileCompanionTab(isLocal: isLocal)
            if isLocal {
                syncWorkbenchPresentedRemoteSession(to: nil, in: wb)
                syncWorkbenchPresentedSFTP(for: nil, in: wb)
            } else {
                selectedID = hostNodeID
                setActiveTerminalTab(sid)
                syncWorkbenchPresentedRemoteSession(
                    to: visibleWin != nil ? sid : nil,
                    in: wb,
                    activateIn: visibleWin,
                    focus: false
                )
            }
        } else if let targetNode = bot.targetNodeIDs.first {
            wb.selectedNodeID = targetNode
            wb.selectedSessionID = nil
            wb.reconcileCompanionTab(isLocal: targetNode == WorkbenchNodeItem.localMacNodeID)
            syncWorkbenchPresentedRemoteSession(to: nil, in: wb)
        }
        resolvedController?.updateWindowTitle()
        refreshDetailVisibility()
    }

    func switchBotActiveSession(botID: UUID, sessionID: UUID, in controller: WorkbenchWindowController? = nil) {
        workbenchBotStore.selectBotSession(sessionID, in: botID)
        selectWorkbenchBot(botID, in: controller)
    }

    @discardableResult
    func createAndSelectWorkbenchBot(
        targetNodeID: UUID? = nil,
        goal: String = "",
        in controller: WorkbenchWindowController? = nil
    ) -> WorkbenchBot {
        let resolvedController = controller ?? workbenchWindowController
        let wb = resolvedController?.state ?? workbenchState
        let node = targetNodeID ?? wb.selectedNodeID
        let bot = workbenchBotStore.createBot(goal: goal, targetNodeIDs: [node])
        if !goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            _ = workbenchBotStore.dispatchInstruction(goal, for: bot.id, preferredNodeID: node)
        }
        selectWorkbenchBot(bot.id, in: resolvedController)
        wb.botComposerFocusRevision &+= 1
        return workbenchBotStore.bot(id: bot.id) ?? bot
    }

    /// `⌘K` handler: inside a Bot stage toggles/focuses the 36pt Bot instruction bar;
    /// inside a pure `终端` stage toggles/focuses the sleek `"召唤 Bot 接手当前目录"` inline bar.
    func toggleWorkbenchCommandBar(in controller: WorkbenchWindowController? = nil) {
        let resolvedController = controller ?? workbenchWindowController
        let wb = resolvedController?.state ?? workbenchState
        if wb.selectedBotID != nil {
            wb.botComposerVisible = true
            wb.botComposerFocusRevision &+= 1
        } else {
            if wb.pinTerminalAIBar {
                wb.terminalCmdKBarVisible = true
                wb.botComposerFocusRevision &+= 1
            } else {
                wb.terminalCmdKBarVisible.toggle()
                if wb.terminalCmdKBarVisible {
                    wb.botComposerFocusRevision &+= 1
                }
            }
        }
    }

    @discardableResult
    func summonWorkbenchBotFromTerminal(
        goal: String,
        nodeID: UUID,
        directory: String?,
        in controller: WorkbenchWindowController? = nil
    ) -> WorkbenchBot? {
        let trimmed = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let resolvedController = controller ?? workbenchWindowController
        let wb = resolvedController?.state ?? workbenchState
        let bot = workbenchBotStore.summonBot(
            goal: trimmed,
            nodeID: nodeID,
            directory: directory,
            existingSessionID: nil
        )
        wb.terminalCmdKBarVisible = false
        selectWorkbenchBot(bot.id, in: resolvedController)
        return bot
    }

    /// Latest standalone session ID on `nodeID` (strictly excluding Bot-owned sessions).
    func latestStandaloneSessionID(for nodeID: UUID) -> UUID? {
        let owned = workbenchBotStore.ownedSessionIDs
        if nodeID == WorkbenchNodeItem.localMacNodeID {
            return workbenchState.localSessions.last(where: { !owned.contains($0.id) })?.id
        }
        return sessions(for: nodeID).last(where: { !owned.contains($0.id) })?.id
    }

    /// Standalone (non-Bot-owned) session count on `nodeID` for the calm `节点` sidebar badge.
    func standaloneSessionCount(for nodeID: UUID) -> Int {
        let owned = workbenchBotStore.ownedSessionIDs
        if nodeID == WorkbenchNodeItem.localMacNodeID {
            return workbenchState.localSessions.filter { !owned.contains($0.id) }.count
        }
        return sessions(for: nodeID).filter { !owned.contains($0.id) }.count
    }

    /// Enables `.autonomous` ("本 Bot 放手跑") for the Bot owning an approval without weakening Tier C,
    /// then resolves the pending non-Tier-C approval immediately.
    func enableBotAutonomousAndApprove(_ approval: WorkbenchPendingApproval) {
        guard approval.allowsWorkspaceGrant else {
            resolveWorkbenchApproval(approval, decision: .allowOnce)
            return
        }
        if let bot = workbenchBotStore.bot(owningSession: approval.sessionID) {
            workbenchBotStore.updateApprovalMode(.autonomous, for: bot.id)
        }
        resolveWorkbenchApproval(approval, decision: .allowWorkspace)
    }
}
