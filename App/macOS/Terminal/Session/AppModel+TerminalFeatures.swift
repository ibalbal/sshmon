import AppKit
import Foundation
import SSHMonCore
import SSHMonSSHMac

extension AppModel {
    // MARK: - Terminal Feature Bridges (Command Palette, SFTP Click-Through, Port Forward, Notifications & Cross-Server Splits)

    func wireTerminalFeatureBridges(for session: SSHTerminalSession, hostID: UUID) {
        installGlobalTerminalFocusHandlersIfNeeded()
        let ownerSessionID = session.id.rawValue  // port-forward owner token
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

        session.sftpSessionProvider = { [weak self] in
            self?.sftpSession(for: hostID)
        }
        session.existingBoundLocalPortProvider = { [weak self] remotePort in
            self?.existingActiveBoundLocalPort(for: hostID, remotePort: remotePort)
        }
        session.ephemeralPortForwarder = { [weak self] remotePort, _ in
            guard let self else { throw SSHError.invalidConfiguration("服务器已移除。") }
            return try await self.establishEphemeralLocalPortForward(
                for: hostID,
                ownerSessionID: ownerSessionID,
                remotePort: remotePort
            )
        }
        session.onConnectionPhaseChange = { [weak self] in
            guard let self, let server = self.states[hostID]?.server,
                  !self.portForwards.rules(for: server).isEmpty else { return }
            Task { await self.refreshPortForwardStatuses(for: hostID) }
        }
        session.onCleanupEphemeralPortForwards = { [weak self] in
            _ = self?.cleanupEphemeralLocalPortForwards(for: hostID, ownerSessionID: ownerSessionID)
        }
        session.crossServerSessionFactory = { [weak self] targetServer, _, explicitID, isSharedGuest in
            self?.makeDetachedSplitCompanionSession(
                for: targetServer.id, explicitID: explicitID, isSharedGuestSession: isSharedGuest
            )
        }
        session.onTerminalNotification = { [weak self] payload in
            guard let self else { return }
            Task { @MainActor [weak self] in
                await self?.services.options.deliverTerminalNotification(payload)
            }
        }
        session.onActivityStateChanged = { [weak self] in
            self?.notifyWorkspaceSessionsChanged()
        }
        session.onOpenCommandPalette = { [weak self, weak session] in
            guard let self, let window = session?.terminal.window else { return }
            self.presentCommandPalette(in: workbenchWindow(for: window), activeWorkspace: workspaceWindow(for: window))
        }
    }

    func installGlobalTerminalFocusHandlersIfNeeded() {
        services.options.onSelectTerminalNotification = { [weak self] hostID, tabID, paneID in
            self?.focusTerminalTarget(hostID: hostID, tabID: tabID, paneID: paneID)
        }
        TerminalApprovalRegistry.shared.onFocusEntry = { [weak self] entry in
            self?.focusTerminalTarget(hostID: entry.serverID, tabID: entry.rootTabID, paneID: entry.paneID)
        }
    }

    func makeDetachedSplitCompanionSession(
        for hostID: UUID,
        explicitID: TerminalPaneID? = nil,
        isSharedGuestSession: Bool = false
    ) -> SSHTerminalSession? {
        guard !isShuttingDown, let state = states[hostID] else { return nil }
        let instance = (nextTerminalInstanceByHost[hostID] ?? 0) + 1
        nextTerminalInstanceByHost[hostID] = instance
        let serverDef = state.server
        let companion = SSHTerminalSession(
            id: explicitID ?? TerminalPaneID(),
            instanceNumber: instance,
            server: serverDef,
            isDemo: isDemo,
            jumpHost: jumpChannel(for: serverDef),
            useSavedCredentials: { [weak state] in state?.useSavedCredentials ?? true },
            connectionService: connectionService,
            ensureMeshDaemonReady: { [weak self] in
                await self?.meshController.requireDaemon(silent: true) ?? false
            },
            appearanceStore: terminalAppearanceStore,
            checkpoints: terminalCheckpointStore,
            checkpointingProvider: { [weak self] in
                isSharedGuestSession ? nil : self?.trustedIdentityProvider.checkpointContext(for: serverDef)
            },
            hostingResolverProvider: { [weak self] in
                let isDirect = !(self?.meshController.usesInProcessEngine ?? true)
                return self?.trustedIdentityProvider.hostingResolver(for: serverDef, isDirectDaemon: isDirect)
                    ?? MacTerminalHostingResolver(isDirectDaemon: false, expectedPeerNodeID: serverDef.isPeerSelfHost ? serverDef.peerNodeID : nil)
            },
            closeConfirmation: terminalCloseConfirmation,
            isSharedGuestSession: isSharedGuestSession
        )
        companion.didConnect = { [weak self] in
            self?.start(hostID, automatic: true, reveal: false)
        }
        wireTerminalFeatureBridges(for: companion, hostID: hostID)
        return companion
    }

    func presentCommandPalette(
        in workbench: WorkbenchWindowController? = nil,
        activeWorkspace: WorkspaceWindowController? = nil,
        showPanel: Bool = true
    ) {
        TerminalCommandPaletteController.shared.present(
            model: self,
            in: workbench,
            activeWorkspace: activeWorkspace,
            showPanel: showPanel
        )
    }

    // MARK: - Exact Window / Tab / Split-Pane Focus Routing

    /// Raise a stage already showing this session without reselecting its node or resetting Bot mode.
    @discardableResult
    func focusDisplayedWorkbenchTerminal(tabID: TerminalTabID?, paneID: TerminalPaneID?) -> Bool {
        let root = tabID.flatMap(session(byTabID:)) ?? paneID.flatMap(remoteTab(containingPane:))
        let local = tabID.flatMap { workbenchApp.localTabs[$0] } ?? paneID.flatMap(workbenchApp.localTab(containingPane:))
        guard let shownTabID = root?.tabID ?? local?.id else { return false }
        let mounted = root?.splitContainer.displaySession.terminal.window ?? local?.displaySession.terminal.window
        let candidates = workbenchWindows.filter { resolveWorkbenchStage(in: $0.state).displayedTabID == shownTabID }
        guard let owner = candidates.first(where: { $0.window === mounted })
                ?? NSApp.orderedWindows.lazy.compactMap({ window in candidates.first { $0.window === window } }).first
                ?? candidates.first else { return false }
        owner.bringToFront()
        if let root {
            let split = root.splitContainer
            let target = paneID ?? split.firstWaitingApprovalPane?.id ?? split.focusedSessionID
            split.focus(target, makeFirstResponder: true)
            split.displaySession.markRead()
            owner.window.makeFirstResponder(split.displaySession.terminal)
        } else if let local {
            if let paneID { local.focus(paneID, makeFirstResponder: false) }
            local.displaySession.focus(in: owner.window)
        }
        NSApp.activate(ignoringOtherApps: true)
        return true
    }

    func focusTerminalTarget(hostID: UUID?, tabID: TerminalTabID?, paneID: TerminalPaneID?, in preferred: WorkbenchWindowController? = nil) {
        if let hostID, states[hostID] != nil {
            selectedID = hostID
        }

        if focusDisplayedWorkbenchTerminal(tabID: tabID, paneID: paneID) { return }
        if let workspace = matchingWorkspaceWindow(hostID: hostID, tabID: tabID, paneID: paneID) {
            let targetTab = resolveTargetTab(in: workspace.openTabs, hostID: hostID, tabID: tabID, paneID: paneID)
            if let targetTab {
                if workspace.terminalSession?.tabID != targetTab.tabID {
                    workspace.selectTab(targetTab.tabID)
                }
                let targetPaneID = paneID ?? targetTab.splitContainer.firstWaitingApprovalPane?.id ?? targetTab.splitContainer.focusedSessionID
                targetTab.splitContainer.focus(targetPaneID, makeFirstResponder: false)
            }
            workspace.bringToFront()
            if let activeTab = workspace.terminalSession {
                let targetPane = activeTab.splitContainer.displaySession
                targetPane.markRead()
                workspace.window.makeFirstResponder(targetPane.terminal)
            }
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let resolvedHostID = hostID
            ?? tabID.flatMap { session(byTabID: $0)?.server.id }
            ?? paneID.flatMap { remoteTab(containingPane: $0)?.server.id }
        guard let resolvedHostID else { return }

        if resolvedHostID == WorkbenchNodeItem.localMacNodeID {
            let tab = tabID.flatMap { workbenchApp.localTabs[$0] } ?? paneID.flatMap(workbenchApp.localTab(containingPane:))
            let wb = workbenchRouter.ensureWindow(selecting: resolvedHostID, preferred: preferred, focus: true)
            if let tab {
                if let paneID { tab.focus(paneID, makeFirstResponder: false) }
                selectWorkbenchSession(nodeID: resolvedHostID, sessionID: tab.id, in: wb)
            }
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        guard states[resolvedHostID] != nil else { return }

        // Every tab is searched: a pane on host B can live in a tab host A holds, so the
        // tab is found by its identity or its pane before any host-only fallback.
        let targetTab = resolveTargetTab(in: terminalSessions, hostID: resolvedHostID, tabID: tabID, paneID: paneID)
        let wb: WorkbenchWindowController
        if let targetTab {
            wb = workbenchRouter.ensureWindow(selecting: resolvedHostID, preferred: preferred, focus: true)
            selectWorkbenchSession(nodeID: resolvedHostID, sessionID: targetTab.tabID, in: wb)
            let focusPaneID = paneID ?? targetTab.splitContainer.firstWaitingApprovalPane?.id ?? targetTab.splitContainer.focusedSessionID
            targetTab.splitContainer.focus(focusPaneID, makeFirstResponder: true)
            targetTab.splitContainer.displaySession.markRead()
            wb.window.makeFirstResponder(targetTab.splitContainer.displaySession.terminal)
        } else if let opened = workbenchRouter.openTerminal(for: resolvedHostID, in: preferred, focus: true) {
            wb = opened
            if let paneID,
               let activeID = resolveWorkbenchStage(in: wb.state).remoteTabID,
               let activeTab = session(byTabID: activeID),
               activeTab.splitContainer.contains(paneID) {
                activeTab.splitContainer.focus(paneID, makeFirstResponder: true)
            }
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    private func matchingWorkspaceWindow(hostID: UUID?, tabID: TerminalTabID?, paneID: TerminalPaneID?) -> WorkspaceWindowController? {
        if let tabID {
            if let exact = workspaceWindows.last(where: { $0.isOpenInDock && $0.hasOpenTab(tabID) })
                ?? workspaceWindows.last(where: { !$0.hasCleanedUp && $0.hasOpenTab(tabID) }) {
                return exact
            }
        }
        if let paneID {
            if let exact = workspaceWindows.last(where: { ws in
                ws.isOpenInDock && ws.openTabs.contains { $0.splitContainer.contains(paneID) }
            }) ?? workspaceWindows.last(where: { ws in
                !ws.hasCleanedUp && ws.openTabs.contains { $0.splitContainer.contains(paneID) }
            }) {
                return exact
            }
        }
        if tabID == nil, paneID == nil, let hostID {
            return workspaceWindows.last(where: { $0.isOpenInDock && $0.containsHost(hostID) })
                ?? workspaceWindows.last(where: { !$0.hasCleanedUp && $0.containsHost(hostID) })
        }
        return nil
    }

    private func resolveTargetTab(
        in tabs: [SSHTerminalSession],
        hostID: UUID?,
        tabID: TerminalTabID?,
        paneID: TerminalPaneID?
    ) -> SSHTerminalSession? {
        if let tabID, let exact = tabs.first(where: { $0.tabID == tabID }) {
            return exact
        }
        if let paneID, let owner = tabs.first(where: { $0.splitContainer.contains(paneID) }) {
            return owner
        }
        if tabID != nil || paneID != nil { return nil }
        if let hostID {
            return tabs.first(where: { $0.splitContainer.firstWaitingApprovalPane?.server.id == hostID })
                ?? tabs.first(where: { $0.server.id == hostID })
                ?? tabs.first(where: { $0.splitContainer.allServerIDs.contains(hostID) })
        }
        return tabs.first
    }

}
