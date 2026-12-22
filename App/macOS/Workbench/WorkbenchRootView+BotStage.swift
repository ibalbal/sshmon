import SSHMonCore
import SwiftUI

extension WorkbenchRootView {
    func botHeader(for bot: WorkbenchBot, stage: WorkbenchStageContent, canSplit: Bool) -> some View {
        let headerStageMode: WorkbenchBotStageMode = {
            if case .botTerminal(_, let terminal) = stage {
                return .terminal(terminal.tabID)
            }
            return .conversation
        }()
        let isSplitVisible: Bool = {
            if case .botSplit = stage { return true }
            return false
        }()
        return WorkbenchBotHeaderBar(
            bot: bot,
            stageMode: headerStageMode,
            unreadConversationCount: botStore.unreadConversationCount(for: bot.id),
            isSplitVisible: isSplitVisible,
            canSplit: canSplit,
            machineTabs: buildMachineTabs(for: bot, stage: stage),
            availableNodes: nodes,
            detectedCLIsForNode: { botStore.detectedCLIs(for: $0) },
            onProbeNode: { nid in
                Task { @MainActor in await botStore.refreshDiscovery(for: nid) }
            },
            onSelectConversation: {
                model.switchBotToConversation(botID: bot.id, in: ownerWindow)
            },
            onSelectSession: { sid in
                model.switchBotActiveSession(botID: bot.id, sessionID: sid, in: ownerWindow)
            },
            onOpenChildCLI: { draft in
                let targetName = model.nodeName(for: draft.nodeID)
                if let sid = botStore.openChildCLITerminal(
                    for: bot.id,
                    nodeID: draft.nodeID,
                    engine: draft.engine,
                    workingDirectory: draft.workingDirectory,
                    initialPrompt: draft.initialPrompt,
                    resumePrimaryRef: draft.resumePrimaryRef,
                    nodeName: targetName
                ) {
                    model.switchBotActiveSession(botID: bot.id, sessionID: sid, in: ownerWindow)
                }
            },
            onToggleSplit: {
                model.toggleBotSplitTerminal(for: bot.id, in: ownerWindow)
            },
            onOpenStepsGraph: { model.openWorkbenchOrchestration(.dagCanvas, in: ownerWindow) },
            onOpenDiff: {
                model.openWorkbenchCompanionTab(activeNode.isLocal ? .diff : .timeline, in: ownerWindow)
            },
            onRequestEditDirectory: { state.botDirectoryEditTargetID = bot.id },
            onRequestRename: { state.botRenameTargetID = bot.id },
            onArchiveBot: {
                botStore.archiveBot(bot.id)
                if state.selectedBotID == bot.id { state.selectedBotID = nil }
            },
            onRetryNow: { botStore.retryBotNow(bot.id) },
            onSwitchEngine: { botStore.switchBotEngineNow(bot.id, to: $0) },
            onCancelResume: { botStore.cancelResumeTask(bot.id) }
        )
    }

    func botChildTerminalPane(
        bot: WorkbenchBot,
        terminal: WorkbenchStageTerminal,
        isSplitPane: Bool
    ) -> some View {
        let sessionID = terminal.tabID
        let link = bot.terminalLinks.first(where: { $0.sessionID == sessionID })
        let hostID = link?.nodeID ?? model.nodeID(forSessionID: sessionID) ?? bot.primaryNodeID
        let hostName = model.nodeName(for: hostID)
        let engineLabel: String? = link.map { $0.isInteractiveCLI ? WorkbenchBot.engineDisplayName($0.engine) : "Shell" }
        let dir = link?.workingDirectory ?? bot.workingDirectory

        return VStack(spacing: 0) {
            WorkbenchBotSubTerminalBar(
                nodeName: hostName,
                isLocalNode: hostID == WorkbenchNodeItem.localMacNodeID,
                engineName: engineLabel,
                workingDirectory: dir,
                isSplitPane: isSplitPane,
                onReturnToConversation: {
                    if isSplitPane { state.botSplitTerminalVisible = false }
                    model.switchBotToConversation(botID: bot.id, in: ownerWindow)
                },
                onSyncOutputToConversation: {
                    await botStore.syncManualTerminalOutput(botID: bot.id, sessionID: sessionID) != nil
                },
                onPromoteToStandalone: {
                    state.botStageMode = .conversation
                    state.botSplitTerminalVisible = false
                    _ = botStore.detachSessionToStandalone(sessionID, from: bot.id)
                }
            )
            terminalCanvasSlot(for: terminal)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    func buildMachineTabs(for bot: WorkbenchBot, stage: WorkbenchStageContent) -> [WorkbenchBotMachineTab] {
        let selectedID = stage.displayedTabID ?? bot.activeSessionID
        let linksBySession = Dictionary(uniqueKeysWithValues: bot.terminalLinks.map { ($0.sessionID, $0) })
        var orderedIDs = bot.terminalLinks.map(\.sessionID)
        for sid in bot.sessionIDs where linksBySession[sid] == nil { orderedIDs.append(sid) }

        return orderedIDs.compactMap { sid in
            let link = linksBySession[sid]
            guard let nid = link?.nodeID ?? model.nodeID(forSessionID: sid) else { return nil }
            let nodeName = model.nodeName(for: nid)
            let label = (link?.label.isEmpty == false) ? link!.label : (nid == bot.primaryNodeID ? "主·\(nodeName)" : nodeName)
            let engineBadge: String? = link.map { $0.isInteractiveCLI ? $0.engine : "shell" }

            var isRunning = link?.status == .running
            var isCompleted = link?.status == .completed
            var isFailed = link?.status == .failed
            let isPaused = link?.status == .paused
            if let remote = model.session(byTabID: sid) {
                isRunning = remote.tabActivityState == .runningCommand || remote.tabActivityState == .connecting
                isFailed = remote.status == .failed || remote.tabActivityState == .abnormal
                isCompleted = !isRunning && !isFailed && (remote.splitContainer.anyCompletedUnreadTask || remote.status == .connected)
            } else if let local = sharedState.localSessions.first(where: { $0.id == sid }) {
                if local.turnState == .working { isRunning = true; isCompleted = false }
                else if local.turnState == .failed { isFailed = true; isRunning = false }
                else if local.turnState == .completed || local.hasCompletedUnreadTask { isCompleted = true; isRunning = false }
            }
            return WorkbenchBotMachineTab(
                id: sid, nodeID: nid, label: label, engineBadge: engineBadge,
                isRunning: isRunning, isCompleted: isCompleted, isFailed: isFailed,
                isPaused: isPaused, isSelected: sid == selectedID
            )
        }
    }
}
