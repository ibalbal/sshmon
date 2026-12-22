import AppKit
import Foundation
import SSHMonCore
import SSHMonSSHMac

extension AppModel {
    // MARK: - Terminal Feature Bridges (Command Palette, SFTP Click-Through, Port Forward, Notifications & Cross-Server Splits)

    func wireTerminalFeatureBridges(for session: SSHTerminalSession, hostID: UUID) {
        installGlobalTerminalFocusHandlersIfNeeded()
        let ownerSessionID = session.id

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
        session.crossServerSessionFactory = { [weak self] targetServer, _, explicitID in
            self?.makeDetachedSplitCompanionSession(for: targetServer.id, explicitID: explicitID)
        }
        session.onRetryForgetRequested = { [weak self, weak session] in
            guard let self, let session else { return }
            Task { @MainActor [weak self, weak session] in
                guard let self, let session else { return }
                await self.retryForgetFailedPane(session)
            }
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
            self?.presentCommandPalette(preferredSession: session)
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

    func makeDetachedSplitCompanionSession(for hostID: UUID, explicitID: UUID? = nil) -> SSHTerminalSession? {
        guard !isShuttingDown, let state = states[hostID] else { return nil }
        let instance = (nextTerminalInstanceByHost[hostID] ?? 0) + 1
        nextTerminalInstanceByHost[hostID] = instance
        let serverDef = state.server
        let companion = SSHTerminalSession(
            id: explicitID ?? UUID(),
            instanceNumber: instance,
            server: serverDef,
            isDemo: isDemo,
            jumpHost: jumpChannel(for: serverDef),
            useSavedCredentials: { [weak state] in state?.useSavedCredentials ?? true },
            connectionService: connectionService,
            ensureMeshDaemonReady: { [weak self] in
                await self?.meshController.ensureDaemonRunningIfNeeded(silent: true) ?? false
            },
            appearanceStore: terminalAppearanceStore,
            checkpoints: terminalCheckpointStore,
            checkpointingProvider: { [weak self] in
                self?.trustedIdentityProvider.checkpointContext(for: serverDef)
            },
            hostingResolverProvider: { [weak self] in
                let isDirect = !(self?.meshController.usesInProcessEngine ?? true)
                return self?.trustedIdentityProvider.hostingResolver(for: serverDef, isDirectDaemon: isDirect)
                    ?? MacTerminalHostingResolver(isDirectDaemon: false, expectedPeerNodeID: serverDef.isPeerSelfHost ? serverDef.peerNodeID : nil)
            },
            closeConfirmation: terminalCloseConfirmation
        )
        companion.didConnect = { [weak self] in
            self?.start(hostID, automatic: true, reveal: false)
        }
        wireTerminalFeatureBridges(for: companion, hostID: hostID)
        return companion
    }

    func presentCommandPalette(
        preferredSession: SSHTerminalSession? = nil,
        activeWorkspace: WorkspaceWindowController? = nil,
        showPanel: Bool = true
    ) {
        TerminalCommandPaletteController.shared.present(
            model: self,
            preferredSession: preferredSession,
            activeWorkspace: activeWorkspace,
            showPanel: showPanel
        )
    }

    // MARK: - Exact Window / Tab / Split-Pane Focus Routing

    func focusTerminalTarget(hostID: UUID?, tabID: UUID?, paneID: UUID?) {
        if let hostID, states[hostID] != nil {
            selectedID = hostID
        }

        // 1. Check standard Workspace windows first (matching exact tabID, paneID, or hostID)
        if let workspace = matchingWorkspaceWindow(hostID: hostID, tabID: tabID, paneID: paneID) {
            let targetTab = resolveTargetTab(in: workspace.openTabs, hostID: hostID, tabID: tabID, paneID: paneID)
            if let targetTab {
                if workspace.terminalSession?.id != targetTab.id {
                    workspace.selectTab(targetTab.id)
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

        // 2. Primary route: focus or open inside `WorkbenchWindow` (zero duplicate legacy windows).
        let resolvedHostID = hostID
            ?? tabID.flatMap { id in terminalSessions.first(where: { $0.id == id || $0.splitContainer.contains(id) })?.server.id }
            ?? paneID.flatMap { id in terminalSessions.first(where: { $0.splitContainer.contains(id) })?.server.id }
        guard let resolvedHostID else { return }

        if resolvedHostID == WorkbenchNodeItem.localMacNodeID {
            let targetSessionID = tabID ?? paneID
            let wb = openPrimaryWorkbenchWindow(selecting: resolvedHostID, focus: true)
            if let targetSessionID {
                selectWorkbenchSession(nodeID: resolvedHostID, sessionID: targetSessionID, in: wb)
            }
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        guard states[resolvedHostID] != nil else { return }

        let targetTab = resolveTargetTab(in: sessions(for: resolvedHostID), hostID: resolvedHostID, tabID: tabID, paneID: paneID)
        let wb: WorkbenchWindowController
        if let targetTab {
            wb = workbenchRouter.ensureWindow(selecting: resolvedHostID, focus: true)
            selectWorkbenchSession(nodeID: resolvedHostID, sessionID: paneID ?? targetTab.id, in: wb)
            let focusPaneID = paneID ?? targetTab.splitContainer.firstWaitingApprovalPane?.id ?? targetTab.splitContainer.focusedSessionID
            targetTab.splitContainer.focus(focusPaneID, makeFirstResponder: true)
            targetTab.splitContainer.displaySession.markRead()
            wb.window.makeFirstResponder(targetTab.splitContainer.displaySession.terminal)
        } else if let opened = workbenchRouter.openTerminal(for: resolvedHostID, focus: true) {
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

    private func matchingWorkspaceWindow(hostID: UUID?, tabID: UUID?, paneID: UUID?) -> WorkspaceWindowController? {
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
        if let hostID {
            return workspaceWindows.last(where: { $0.isOpenInDock && $0.containsHost(hostID) })
                ?? workspaceWindows.last(where: { !$0.hasCleanedUp && $0.containsHost(hostID) })
        }
        return nil
    }

    private func resolveTargetTab(
        in tabs: [SSHTerminalSession],
        hostID: UUID?,
        tabID: UUID?,
        paneID: UUID?
    ) -> SSHTerminalSession? {
        if let tabID, let exact = tabs.first(where: { $0.id == tabID }) {
            return exact
        }
        if let paneID, let owner = tabs.first(where: { $0.splitContainer.contains(paneID) }) {
            return owner
        }
        if let hostID {
            return tabs.first(where: { $0.splitContainer.firstWaitingApprovalPane?.server.id == hostID })
                ?? tabs.first(where: { $0.server.id == hostID })
                ?? tabs.first(where: { $0.splitContainer.allServerIDs.contains(hostID) })
        }
        return tabs.first
    }

}
