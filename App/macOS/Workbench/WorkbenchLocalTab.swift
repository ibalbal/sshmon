import AppKit
import SSHMonCore

extension AppModel {
    func makeLocalPane(_ request: WorkbenchLaunchRequest, id: TerminalPaneID = TerminalPaneID()) -> LocalPTYSession {
        LocalPTYSession(
            id: id, request: request, isDemo: isDemo, isDark: resolvedWorkbenchIsDark,
            defaults: defaults, appearanceStore: terminalAppearanceStore,
            connectionService: isDemo ? nil : connectionService,
            localPTYLauncher: isDemo ? nil : resolveLocalPTYLauncher(),
            checkpoints: terminalCheckpointStore,
            checkpointing: isDemo ? nil : trustedIdentityProvider.localCheckpointContext(),
            isDirectDaemon: !isDemo && !meshController.usesInProcessEngine
        )
    }
}

extension LocalPTYSession: TerminalSplitPane {
    var splitTitle: String { title }

    func closePreviewOrIdlePane() -> Bool {
        guard isDemo else { return false }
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

extension TerminalSplitContainer where Pane == LocalPTYSession {
    /// Persisted with its own identity, so bots and window selections that name the
    /// tab still find it after a cold restore.
    var layoutRecord: MacWorkspaceLayoutManifest.TabRecord {
        let node = WorkbenchNodeItem.localMacNodeID
        return .init(
            tabID: id,
            serverID: node, isLocal: true, splitTree: splitTree,
            leaves: panes.map {
                .init(sessionID: $0.id, serverID: node, isLocal: true,
                      ptySessionID: $0.hostedPTYSessionID, localDirectory: $0.workingDirectory)
            }
        )
    }
}
