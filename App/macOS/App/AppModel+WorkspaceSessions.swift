import AppKit
import Foundation
import SSHMonCore

extension AppModel {
    // MARK: - Terminal, SFTP & Workspace Window Orchestration

    func sessions(for id: UUID) -> [SSHTerminalSession] {
        terminalSessions.filter { $0.server.id == id }
    }

    /// Standalone remote terminal sessions for `id` (excluding Bot-owned sessions via the
    /// single shared `WorkbenchStageResolution.isStandaloneSession` predicate).
    func standaloneSessions(for id: UUID) -> [SSHTerminalSession] {
        let owned = workbenchApp.botStore?.ownedSessionIDs ?? []
        return terminalSessions.filter {
            $0.server.id == id
                && WorkbenchStageResolution.isStandaloneSession($0.tabID, botOwnedSessionIDs: owned)
        }
    }

    func session(byTabID tabID: TerminalTabID) -> SSHTerminalSession? {
        terminalSessions.first { $0.tabID == tabID }
    }

    /// The remote tab holding a pane. Tabs are looked up by their own identity in
    /// `session(byTabID:)`; a tab ID never names one of its panes.
    func remoteTab(containingPane paneID: TerminalPaneID) -> SSHTerminalSession? {
        terminalSessions.first { $0.splitContainer.contains(paneID) }
    }

    /// The tab holding a pane, local or remote. Pane-level reports (quota, approvals,
    /// events) reach tab-level owners only through this lookup; a pane in no tab has none.
    func tabID(containingPane paneID: TerminalPaneID) -> TerminalTabID? {
        workbenchApp.localTab(containingPane: paneID)?.id ?? remoteTab(containingPane: paneID)?.tabID
    }

    func setActiveTerminalTab(_ tabID: TerminalTabID) {
        guard let session = session(byTabID: tabID) else { return }
        let hostID = session.server.id
        let changed = (activeTerminalByHost[hostID] != tabID)
        activeTerminalByHost[hostID] = tabID
        if changed, let sftp = existingSFTPSession(for: hostID), sftp.isLiveFollowingActive {
            sftp.followTerminalPath(silentIfUnavailable: true)
        }
    }

    func removeIdleDuplicateSessionIfUnused(_ tabID: TerminalTabID) {
        guard let idx = terminalSessions.firstIndex(where: { $0.tabID == tabID }) else { return }
        let target = terminalSessions[idx]
        target.stop()
        terminalSessions.remove(at: idx)
        discardSFTPSessions(forSessionID: tabID)
        if activeTerminalByHost[target.server.id] == tabID {
            activeTerminalByHost[target.server.id] = standaloneSessions(for: target.server.id).last?.tabID
        }
    }

    func openTabInCurrentDirectory(from sourceTabID: TerminalTabID) {
        guard let source = session(byTabID: sourceTabID) else { return }
        if let ownerWorkspace = workspaceWindows.first(where: { $0.hasOpenTab(sourceTabID) }) {
            ownerWorkspace.openTabInCurrentDirectory(from: sourceTabID)
            return
        }
        if let ownerWorkbench = workbenchWindow(for: source.splitContainer.displaySession.terminal.window)
            ?? workbenchWindow(for: NSApp.keyWindow) {
            workbenchRouter.openTabInCurrentDirectory(in: ownerWorkbench, fromSessionID: sourceTabID)
            return
        }
        if let strip {
            strip.session.openTabInCurrentDirectory(from: sourceTabID)
            return
        }
        workbenchRouter.openTabInCurrentDirectory(fromSessionID: sourceTabID)
    }

    func notifyWorkspaceSessionsChanged() {
        workspaceRevision &+= 1
        notifyLowFrequencyStateChanged()
    }

    func workspaceWindow(for window: NSWindow?) -> WorkspaceWindowController? {
        guard let window else { return nil }
        return workspaceWindows.first { $0.window === window }
    }

    func handleHostNotificationSelection(_ hostID: UUID) {
        guard states[hostID] != nil else { return }
        selectedID = hostID
        if let workspace = workspaceWindows.last(where: { $0.isOpenInDock && $0.containsHost(hostID) }) {
            if workspace.currentHostID != hostID,
               let matchingTab = workspace.openTabs.first(where: { $0.tabID == activeTerminalByHost[hostID] && $0.server.id == hostID })
                ?? workspace.openTabs.first(where: { $0.server.id == hostID }) {
                workspace.selectTab(matchingTab.tabID)
            }
            workspace.bringToFront()
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        workbenchRouter.ensureWindow(selecting: hostID, focus: true)
        NSApp.activate(ignoringOtherApps: true)
    }

    func obtainTerminalSessionForWorkspace(hostID: UUID, in target: WorkspaceWindowController) -> SSHTerminalSession? {
        if let existing = existingTerminalSession(for: hostID) {
            let ownedElsewhere = workspaceWindows.contains { $0 !== target && $0.hasOpenTab(existing.tabID) }
            if !ownedElsewhere {
                return existing
            }
        }
        return createAdditionalTerminalSession(for: hostID)
    }

    func registerWorkspaceWindow(_ controller: WorkspaceWindowController) {
        controller.onDidClose = { [weak self] closed in
            guard let self else { return }
            self.workspaceWindows.removeAll { $0 === closed }
            self.persistWorkspaceLayoutManifest()
            self.workspaceRevision &+= 1
            self.notifyLowFrequencyStateChanged()
            self.standardWindowsDidChange?(false)
        }
        controller.onWindowStateChanged = { [weak self] activate in
            guard let self else { return }
            self.workspaceRevision &+= 1
            self.notifyLowFrequencyStateChanged()
            self.standardWindowsDidChange?(activate)
        }
        workspaceWindows.append(controller)
        workspaceRevision &+= 1
    }

    @discardableResult
    func openWorkspaceTerminal(for id: UUID, inNewWindow: Bool = false) -> WorkspaceWindowController? {
        guard !isUpdatingServers, !isShuttingDown, states[id] != nil else { return nil }
        strip?.closePreview()

        let controller: WorkspaceWindowController
        if !inNewWindow,
           let existing = workspaceWindows.first(where: { $0.isOpenInDock && $0.openTerminalHostIDs.contains(id) })
            ?? primaryWorkspaceWindow {
            controller = existing
        } else {
            let offset = CGFloat(workspaceWindows.count % 6) * 28
            let created = WorkspaceWindowController(model: self, initialHostID: id, cascadeOffset: offset)
            registerWorkspaceWindow(created)
            controller = created
        }
        controller.openTerminal(for: id, focus: true)
        workspaceRevision &+= 1
        return controller
    }

    @discardableResult
    func openWorkspaceSFTP(for id: UUID, inNewWindow: Bool = false) -> WorkspaceWindowController? {
        guard !isUpdatingServers, !isShuttingDown, states[id] != nil else { return nil }
        strip?.closePreview()

        let controller: WorkspaceWindowController
        if !inNewWindow,
           let existing = workspaceWindows.first(where: { $0.isOpenInDock && $0.containsHost(id) })
            ?? primaryWorkspaceWindow {
            controller = existing
        } else {
            let offset = CGFloat(workspaceWindows.count % 6) * 28
            let created = WorkspaceWindowController(model: self, initialHostID: id, cascadeOffset: offset)
            registerWorkspaceWindow(created)
            controller = created
        }
        controller.openSFTP(for: id, focus: true)
        workspaceRevision &+= 1
        return controller
    }

    func makeTerminalSession(
        for id: UUID,
        explicitID: TerminalPaneID? = nil,
        tabID: TerminalTabID = TerminalTabID(),
        instanceNumber explicitInstance: Int? = nil,
        isSharedGuestSession: Bool = false
    ) -> SSHTerminalSession? {
        guard !isShuttingDown, let state = states[id] else { return nil }
        let instance: Int
        if let explicitInstance {
            instance = max(1, explicitInstance)
            nextTerminalInstanceByHost[id] = max(nextTerminalInstanceByHost[id] ?? 0, instance)
        } else {
            instance = (nextTerminalInstanceByHost[id] ?? 0) + 1
            nextTerminalInstanceByHost[id] = instance
        }
        let serverDef = state.server
        let session = SSHTerminalSession(
            id: explicitID ?? TerminalPaneID(),
            tabID: tabID,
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
        registerRemoteTab(session)
        return session
    }

    func registerRemoteTab(_ session: SSHTerminalSession) {
        let id = session.server.id
        session.splitContainer.onPaneCommandFinished = { [weak self] in self?.syncBotCommandCompletion($0) }
        session.onOpenTabInCurrentDirectory = { [weak self, weak session] in
            guard let self, let session else { return }
            self.openTabInCurrentDirectory(from: session.tabID)
        }
        session.onLayoutChanged = { [weak self] in
            self?.persistWorkspaceLayoutManifest()
        }
        session.didConnect = { [weak self, weak session] in
            guard let self else { return }
            self.start(id, automatic: true, reveal: false)
            if let tabID = session?.tabID {
                for scoped in self.existingSFTPSessions(forHost: id, sessionID: tabID) where scoped.isLiveFollowingActive {
                    scoped.followTerminalPath(silentIfUnavailable: true)
                }
            }
            if let sftp = self.existingSFTPSession(for: id), sftp.isLiveFollowingActive {
                sftp.followTerminalPath(silentIfUnavailable: true)
            }
        }
        session.shouldLiveSyncDirectory = { [weak self, weak session] in
            guard let self, let session else { return false }
            if self.existingSFTPSessions(forHost: id, sessionID: session.tabID).contains(where: \.isLiveFollowingActive) {
                return true
            }
            return self.existingTerminalSession(for: id) === session
                && self.existingSFTPSession(for: id)?.isLiveFollowingActive == true
        }
        session.onRemoteDirectoryChanged = { [weak self, weak session] dir in
            guard let self, let session else { return }
            for scoped in self.existingSFTPSessions(forHost: id, sessionID: session.tabID) {
                scoped.handleTerminalDirectoryChanged(dir, verified: true)
            }
            if self.existingTerminalSession(for: id) === session {
                self.existingSFTPSession(for: id)?.handleTerminalDirectoryChanged(dir, verified: true)
            }
        }
        session.onHeuristicDirectoryChanged = { [weak self, weak session] dir in
            guard let self, let session else { return }
            for scoped in self.existingSFTPSessions(forHost: id, sessionID: session.tabID) {
                scoped.handleTerminalDirectoryChanged(dir, verified: false)
            }
            if self.existingTerminalSession(for: id) === session {
                self.existingSFTPSession(for: id)?.handleTerminalDirectoryChanged(dir, verified: false)
            }
        }
        wireTerminalFeatureBridges(for: session, hostID: id)
        if let lastSameHostIndex = terminalSessions.lastIndex(where: { $0.server.id == id }) {
            terminalSessions.insert(session, at: lastSameHostIndex + 1)
        } else {
            terminalSessions.append(session)
        }
        activeTerminalByHost[id] = session.tabID
    }

    /// Returns an existing standalone remote session for `id`, or creates a fresh standalone
    /// session when none exist (never reuses Bot-owned sessions).
    func terminalSession(for id: UUID) -> SSHTerminalSession? {
        if let existing = existingTerminalSession(for: id) { return existing }
        return makeTerminalSession(for: id)
    }

    @discardableResult
    func createAdditionalTerminalSession(for id: UUID) -> SSHTerminalSession? {
        makeTerminalSession(for: id)
    }

    /// Returns an existing standalone remote session for `id` using the same
    /// `WorkbenchStageResolution.isStandaloneSession` predicate as stage resolution.
    func existingTerminalSession(for id: UUID) -> SSHTerminalSession? {
        let standalone = standaloneSessions(for: id)
        if let activeID = activeTerminalByHost[id],
           let match = standalone.first(where: { $0.tabID == activeID }) {
            return match
        }
        return standalone.first
    }

    func prepareSharedTerminal(for id: UUID) -> SSHTerminalSession? {
        terminalSession(for: id)
    }

    func existingSFTPSession(for key: SFTPSessionKey) -> SSHSFTPSession? {
        sftpSessions[key]
    }

    func existingSFTPSession(for id: UUID) -> SSHSFTPSession? {
        sftpSessions[.host(id)]
    }

    func existingSFTPSession(for id: UUID, workspaceID: UUID?, sessionID: TerminalTabID? = nil) -> SSHSFTPSession? {
        sftpSessions[SFTPSessionKey(hostID: id, workspaceID: workspaceID, sessionID: sessionID)]
    }

    func existingSFTPSessions(forHost hostID: UUID) -> [SSHSFTPSession] {
        sftpSessions.compactMap { $0.key.hostID == hostID ? $0.value : nil }
    }

    func existingSFTPSessions(forHost hostID: UUID, sessionID: TerminalTabID) -> [SSHSFTPSession] {
        sftpSessions.compactMap { ($0.key.hostID == hostID && $0.key.sessionID == sessionID) ? $0.value : nil }
    }

    func discardSFTPSessions(forSessionID sessionID: TerminalTabID) {
        let keys = sftpSessions.keys.filter { $0.sessionID == sessionID }
        for key in keys {
            sftpSessions.removeValue(forKey: key)?.stop()
        }
    }

    func sftpSession(for id: UUID) -> SSHSFTPSession? {
        sftpSession(for: .host(id))
    }

    func sftpSession(
        for id: UUID,
        workspaceID: UUID?,
        sessionID: TerminalTabID? = nil,
        rootAnchorPath: String? = nil,
        isLockedToRoot: Bool = false
    ) -> SSHSFTPSession? {
        sftpSession(
            for: SFTPSessionKey(hostID: id, workspaceID: workspaceID, sessionID: sessionID),
            rootAnchorPath: rootAnchorPath,
            isLockedToRoot: isLockedToRoot
        )
    }

    func sftpSession(
        for key: SFTPSessionKey,
        rootAnchorPath: String? = nil,
        isLockedToRoot: Bool = false
    ) -> SSHSFTPSession? {
        if let existing = sftpSessions[key] {
            if let rootAnchorPath {
                existing.rootAnchorPath = SFTPPath.normalize(rootAnchorPath)
            }
            if isLockedToRoot {
                existing.isLockedToRoot = true
            }
            return existing
        }
        let hostID = key.hostID
        guard !isShuttingDown, let state = states[hostID] else { return nil }
        let created = SSHSFTPSession(
            defaults: defaults,
            sessionKey: key,
            server: state.server,
            isDemo: isDemo,
            connectionService: connectionService,
            jumpHost: jumpChannel(for: state.server),
            rootAnchorPath: rootAnchorPath,
            isLockedToRoot: isLockedToRoot,
            useSavedCredentials: { [weak state] in state?.useSavedCredentials ?? true }
        )
        created.didConnect = { [weak self] in self?.start(hostID, automatic: true, reveal: false) }
        created.activeTerminalProvider = { [weak self] in
            if let tabID = key.sessionID, let matched = self?.session(byTabID: tabID) {
                return matched
            }
            return self?.existingTerminalSession(for: hostID)
        }
        created.openTerminalAction = { [weak self] in
            self?.openTerminal(for: hostID, toggle: false)
        }
        sftpSessions[key] = created
        return created
    }

    func discardSFTPSession(for key: SFTPSessionKey) {
        if let sftp = sftpSessions.removeValue(forKey: key) {
            sftp.stop()
            workspaceRevision &+= 1
        }
    }

    func prepareSharedSFTP(for id: UUID) -> SSHSFTPSession? {
        sftpSession(for: id)
    }

    func openSFTP(for id: UUID, toggle: Bool = true) {
        _ = workbenchRouter.openSFTP(for: id, toggleIfAlreadyShowing: toggle, focus: true)
    }

    func detachWorkspace(for id: UUID, expandTerminal: Bool, expandSFTP: Bool) {
        guard !isUpdatingServers, states[id] != nil else { return }
        strip?.handoffTerminalPreview(for: id)
        if expandTerminal {
            let controller = workbenchRouter.openTerminal(for: id, focus: true)
            if expandSFTP, let controller {
                _ = workbenchRouter.openSFTP(for: id, in: controller, focus: true)
            }
            refreshDetailVisibility()
            return
        }
        if expandSFTP {
            _ = workbenchRouter.openSFTP(for: id, focus: true)
            refreshDetailVisibility()
            return
        }
        workbenchRouter.ensureWindow(selecting: id, focus: true)
        refreshDetailVisibility()
    }

    func openTerminal(for id: UUID, toggle: Bool = true) {
        _ = toggle
        _ = workbenchRouter.openTerminal(for: id, focus: true)
    }

    func runTerminalCommand(for id: UUID, command: String, execute: Bool = true) {
        guard !isUpdatingServers else { return }
        workbenchRouter.runTerminalCommand(for: id, command: command, execute: execute)
    }

    func discardTerminal(for id: UUID) {
        for workspace in workspaceWindows {
            workspace.removeHostSessions(id)
        }
        strip?.collapseTerminal(for: id)
        strip?.collapseSFTP(for: id)
        let matching = terminalSessions.filter { $0.server.id == id }
        terminalSessions.removeAll { $0.server.id == id }
        activeTerminalByHost.removeValue(forKey: id)
        nextTerminalInstanceByHost.removeValue(forKey: id)
        for session in matching { session.stop() }
        let keysToRemove = sftpSessions.keys.filter { $0.hostID == id }
        for key in keysToRemove {
            sftpSessions.removeValue(forKey: key)?.stop()
        }
        workspaceRevision &+= 1
    }

    func showTerminalPreview() {
        guard isDemo, let id = selectedID else { return }
        _ = workbenchRouter.openTerminal(for: id, focus: true)
    }

    // MARK: - Mesh Direct Upgrade Coordination

    func performPeerDirectUpgrade(nodeID: String) async -> (isDirect: Bool, rttMillis: Int?, fallbackReason: String?) {
        let outcome = await meshController.performDirectUpgrade(nodeID: nodeID)
        let updatedPeer = meshController.peer(for: nodeID)
        let resolvedRTT: Int? = outcome.rttMillis ?? {
            guard let ms = updatedPeer?.route?.rttMs, ms >= 0 else { return nil }
            return Int(ms)
        }()
        if outcome.isDirect || updatedPeer?.route?.kind == .lan || updatedPeer?.route?.kind == .meshDirect {
            return (true, resolvedRTT, nil)
        }
        let reason = outcome.message.map { AppLanguageStore.shared.tr($0) }
            ?? AppLanguageStore.shared.tr(updatedPeer?.route?.kind == .meshRelay ? "当前网络暂不支持直连，已保持稳定中继" : "已断开")
        return (false, resolvedRTT, reason)
    }
}
