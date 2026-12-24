import Foundation
import SSHMonCore

extension AppModel {
    /// Remove the displays synchronously, so a new layout cannot include a retiring
    /// host. Only that host's leaves detach. A mixed tab keeps its identity and its
    /// first surviving leaf hosts it.
    func removeTerminalHost(_ serverID: UUID) -> Task<Void, Error> {
        let account = trustedIdentityProvider.activeAccountID
        let login = trustedIdentityProvider.activeLogin
        let retiring = terminalSessions.flatMap { $0.splitContainer.panes }.filter { $0.server.id == serverID }
        for root in terminalSessions {
            let split = root.splitContainer
            let survivors = split.panes.filter { $0.server.id != serverID }
            guard let promoted = survivors.first else {
                if split.allServerIDs.contains(serverID) { removeSettledRemoteTab(root.tabID) }
                continue
            }
            var tree = split.splitTree
            for pane in split.panes where pane.server.id == serverID { tree.remove(pane.id) }
            if root.server.id == serverID {
                let tabID = root.tabID
                let owner = workspaceWindows.first { $0.hasOpenTab(tabID) }
                terminalSessions.removeAll { $0 === root }
                promoted.hostTab(tabID)
                registerRemoteTab(promoted)
                promoted.splitContainer.restoreSplitLayout(tree: tree, companions: Array(survivors.dropFirst()))
                if let owner, let index = owner.openTabs.firstIndex(where: { $0 === root }) {
                    owner.openTabs[index] = promoted
                    if owner.terminalSession === root { owner.selectTab(tabID) }
                }
            } else if survivors.count != split.paneCount {
                split.restoreSplitLayout(tree: tree, companions: survivors.filter { $0 !== root })
            }
        }
        for controller in workbenchWindows {
            let state = controller.state
            state.expandedNodeIDs.remove(serverID)
            if state.selectedNodeID == serverID {
                state.selectedNodeID = WorkbenchNodeItem.localMacNodeID
                state.selectedSessionID = nil
            }
        }
        discardTerminal(for: serverID)
        return Task {
            for pane in retiring { await pane.detachSinglePane() }
            guard let account, trustedIdentityProvider.activeLogin == login else { return }
            try saveSessionLayout()
            try await terminalCheckpointStore.removeAll(accountID: account, serverID: serverID.uuidString)
            guard trustedIdentityProvider.activeLogin == login else { return }
            sessionCatalog.pending = sessionCatalog.pending.filter { $0.value.serverID != serverID.uuidString }
            await readSessionArchives()
        }
    }
}
