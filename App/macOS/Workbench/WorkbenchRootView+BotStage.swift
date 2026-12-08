import SSHMonCore
import SwiftUI

extension WorkbenchRootView {
    func botChildTerminalPane(bot: WorkbenchBot, sessionID: UUID, isSplitPane: Bool) -> some View {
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
                    botStore.syncManualTerminalOutput(botID: bot.id, sessionID: sessionID) != nil
                },
                onPromoteToStandalone: {
                    state.botStageMode = .conversation
                    state.botSplitTerminalVisible = false
                    _ = botStore.detachSessionToStandalone(sessionID, from: bot.id)
                }
            )
            if let localScaffold = sharedState.localSessions.first(where: { $0.id == sessionID && $0.isLocalScaffold }),
               model.localPTYSession(for: sessionID) == nil {
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: "[Preview] \(hostName) · \(localScaffold.title) · \(localScaffold.directory)")
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(MonitorColor.mint)
                    Text(verbatim: localScaffold.statusText)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(MonitorColor.secondary)
                    Spacer()
                }
                .padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(AirTTYPalette.Surface.canvas)
            } else {
                terminalCanvasSlot(sessionID: sessionID)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    func buildMachineTabs(for bot: WorkbenchBot) -> [WorkbenchBotMachineTab] {
        let selectedID = state.botStageMode.terminalSessionID ?? bot.activeSessionID ?? bot.sessionIDs.first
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
