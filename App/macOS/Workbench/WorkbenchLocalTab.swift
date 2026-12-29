import AppKit
import SSHMonCore

extension AppModel {
    func makeLocalPane(
        _ request: WorkbenchLaunchRequest,
        id: TerminalPaneID = TerminalPaneID(),
        isSharedGuestSession: Bool = false
    ) -> LocalPTYSession {
        LocalPTYSession(
            id: id, request: request, isDemo: isDemo, isDark: resolvedWorkbenchIsDark,
            defaults: defaults, appearanceStore: terminalAppearanceStore,
            connectionService: isDemo ? nil : connectionService,
            localPTYLauncher: isDemo ? nil : resolveLocalPTYLauncher(),
            checkpoints: terminalCheckpointStore,
            checkpointing: (isDemo || isSharedGuestSession) ? nil : trustedIdentityProvider.localCheckpointContext(),
            isDirectDaemon: !isDemo && !meshController.usesInProcessEngine,
            isSharedGuestSession: isSharedGuestSession
        )
    }
}

extension LocalPTYSession: TerminalSplitPane {
    var splitTitle: String { title }

    func closePreviewOrIdlePane() -> Bool {
        guard isDemo || isSharedGuestSession else { return false }
        Task { await detach() }
        return true
    }

    func markRead() { hasUnreadOutput = false }
    func refreshDimensions() { terminal.recomputeLayoutAndCommitIfNeeded() }
    func didLeaveSplit() {
        unbindPresentedSurface()
        tab = nil
    }
    func syncSplitFocus(windowIsKey: Bool) {
        if windowIsKey && terminal.ownsInputResponder { markRead() }
    }
}

extension MacWorkspaceLayoutManifest.TabRecord {
    /// Single unified layout serializer shared by local and remote tabs: prunes any excluded leaves
    /// (such as ephemeral shared-guest watch panes) from `splitTree` and returns `nil` when empty.
    static func persisting(
        tabID: TerminalTabID,
        splitTree: TerminalSplitTree,
        leaves: [MacWorkspaceLayoutManifest.LeafRecord]
    ) -> Self? {
        guard let host = leaves.first else { return nil }
        let keepIDs = Set(leaves.map(\.sessionID))
        var tree = splitTree
        for leafID in tree.leaves where !keepIDs.contains(leafID) { tree.remove(leafID) }
        if tree.leaves.isEmpty { tree = TerminalSplitTree(leaf: host.sessionID) }
        return .init(
            tabID: tabID,
            serverID: host.serverID,
            isLocal: host.isLocal,
            splitTree: tree,
            leaves: leaves
        )
    }
}

extension TerminalSplitContainer where Pane == LocalPTYSession {
    /// Persisted layout record excluding ephemeral shared-guest watch panes (nil when no persistent leaves remain).
    var layoutRecord: MacWorkspaceLayoutManifest.TabRecord? {
        let node = WorkbenchNodeItem.localMacNodeID
        let persistentLeaves = panes
            .filter { !$0.isSharedGuestSession }
            .map {
                MacWorkspaceLayoutManifest.LeafRecord(
                    sessionID: $0.id, serverID: node, isLocal: true,
                    ptySessionID: $0.hostedPTYSessionID, localDirectory: $0.workingDirectory
                )
            }
        return .persisting(tabID: id, splitTree: splitTree, leaves: persistentLeaves)
    }
}
