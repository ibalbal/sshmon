import SSHMonCore
import SwiftUI

extension WorkbenchRootView {
    func sidebarView(
        allApprovals: [WorkbenchPendingApproval],
        currentSession: WorkbenchSessionItem?
    ) -> some View {
        WorkbenchSidebarView(
            bots: botStore.activeBots,
            ownedSessionIDs: botStore.ownedSessionIDs,
            globalAutonomyDefaults: botStore.globalDefaults,
            nodes: nodes,
            pendingApprovals: allApprovals,
            selectedBotID: activeBot?.id,
            selectedNodeID: activeNode.id,
            selectedSessionID: currentSession?.id ?? state.selectedSessionID,
            meshController: model.meshController,
            sessionSortMode: $state.sessionSortMode,
            inboxExpanded: $state.inboxExpanded,
            foregroundCommandForBot: foregroundCommand(for:),
            onSelectApproval: { model.focusWorkbenchApproval($0, in: ownerWindow) },
            onCreateBot: { nodeID in
                model.presentCreateBotSheet(
                    for: nodeID ?? activeNode.id,
                    directory: nodeID == nil || nodeID == activeNode.id ? activeWorkingDirectory : "~",
                    in: ownerWindow
                )
            },
            onSelectBot: { botID in
                model.selectWorkbenchBot(botID, in: ownerWindow)
            },
            onRetryBotNow: { botStore.retryBotNow($0) },
            onSwitchBotEngine: { botID, engine in
                if botStore.bot(id: botID)?.status == .pausedQuota && engine != "auto" {
                    botStore.switchBotEngineNow(botID, to: engine)
                } else {
                    botStore.updateActiveEngine(engine, for: botID)
                }
            },
            onChangeBotApprovalMode: { botID, mode in botStore.updateApprovalMode(mode, for: botID) },
            onChangeBotQuotaStrategy: { botID, strategy in botStore.updateQuotaStrategy(strategy, for: botID) },
            onChangeBotSprite: { botID, sprite in botStore.updateSprite(sprite, for: botID) },
            onDetachBotSession: { botID in
                if let bot = botStore.bot(id: botID),
                   let sid = bot.activeSessionID ?? bot.sessionIDs.first {
                    _ = botStore.detachSessionToStandalone(sid, from: botID)
                }
            },
            onRenameBot: { botID in state.botRenameTargetID = botID },
            onArchiveBot: { botID in
                botStore.archiveBot(botID)
                if state.selectedBotID == botID { state.selectedBotID = nil }
            },
            onDeleteBot: { botID in
                botStore.deleteBot(botID)
                if state.selectedBotID == botID { state.selectedBotID = nil }
            },
            onSelectSession: { nodeID, sessionID in
                model.selectWorkbenchSession(nodeID: nodeID, sessionID: sessionID, in: ownerWindow)
            },
            onCloseSession: { nodeID, sessionID in
                closeSession(nodeID: nodeID, sessionID: sessionID)
            },
            onToggleSortMode: {
                state.sessionSortMode = state.sessionSortMode.next
                state.persistSessionSortMode(to: model.defaults, isDemo: model.isDemo)
            },
            onSelectNode: { nodeID in
                model.selectWorkbenchNode(nodeID, in: ownerWindow, connectIfEmpty: true)
            },
            onInstantNewShellForNode: { nodeID in
                model.workbenchRouter.openInstantShell(on: nodeID, in: ownerWindow)
            },
            onOpenSFTPForNode: { nodeID in
                _ = model.workbenchRouter.openSFTP(for: nodeID, in: ownerWindow)
            },
            onEditNode: { nodeID in
                model.selectServer(nodeID)
                model.openSettings?()
            },
            onOpenNodeInNewWindow: { nodeID in
                _ = model.workbenchRouter.openNewWorkbenchWindow(selecting: nodeID, focus: true)
            },
            onAddRemoteServer: {
                model.requestAddServerSheet()
                model.openSettings?()
            },
            onOpenAccount: {
                state.accountSheetPresented = true
            },
            onOpenSettings: {
                model.openSettings?()
            }
        )
    }

    func foregroundCommand(for bot: WorkbenchBot) -> String? {
        guard let sid = bot.activeSessionID ?? bot.sessionIDs.first else { return nil }
        if let remote = model.session(byTabID: sid) {
            let cmd = remote.splitContainer.displaySession.activeCommand.trimmingCharacters(in: .whitespacesAndNewlines)
            return cmd.isEmpty ? nil : cmd
        }
        if let local = sharedState.localSessions.first(where: { $0.id == sid }) {
            let cmd = local.launchCommand?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return cmd.isEmpty ? nil : cmd
        }
        return nil
    }
}
