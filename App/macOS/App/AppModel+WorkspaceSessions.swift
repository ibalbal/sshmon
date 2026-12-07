import AppKit
import Foundation
import SSHMonCore

extension AppModel {
    // MARK: - Terminal, SFTP & Workspace Window Orchestration

    func sessions(for id: UUID) -> [SSHTerminalSession] {
        terminalSessions.filter { $0.server.id == id }
    }

    func session(byTabID tabID: UUID) -> SSHTerminalSession? {
        terminalSessions.first { $0.id == tabID }
    }

    func setActiveTerminalTab(_ tabID: UUID) {
        guard let session = session(byTabID: tabID) else { return }
        let hostID = session.server.id
        let changed = (activeTerminalByHost[hostID] != tabID)
        activeTerminalByHost[hostID] = tabID
        if changed, let sftp = existingSFTPSession(for: hostID), sftp.isLiveFollowingActive {
            sftp.followTerminalPath(silentIfUnavailable: true)
        }
    }

    func removeIdleDuplicateSessionIfUnused(_ tabID: UUID) {
        guard let idx = terminalSessions.firstIndex(where: { $0.id == tabID }) else { return }
        let target = terminalSessions[idx]
        target.stop()
        terminalSessions.remove(at: idx)
        discardSFTPSessions(forSessionID: tabID)
        if activeTerminalByHost[target.server.id] == tabID {
            activeTerminalByHost[target.server.id] = sessions(for: target.server.id).last?.id
        }
    }

    func openTabInCurrentDirectory(from sourceTabID: UUID) {
        guard session(byTabID: sourceTabID) != nil else { return }
        if let ownerWorkspace = workspaceWindows.first(where: { $0.hasOpenTab(sourceTabID) }) {
            ownerWorkspace.openTabInCurrentDirectory(from: sourceTabID)
            return
        }
        if let ownerWorkbench = workbenchWindows.first(where: {
            $0.state.presentedRemoteSessionID == sourceTabID || $0.state.selectedSessionID == sourceTabID
        }) ?? workbenchWindowController {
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
               let matchingTab = workspace.openTabs.first(where: { $0.id == activeTerminalByHost[hostID] && $0.server.id == hostID })
                ?? workspace.openTabs.first(where: { $0.server.id == hostID }) {
                workspace.selectTab(matchingTab.id)
            }
            workspace.bringToFront()
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        openPrimaryWorkbenchWindow(selecting: hostID, focus: true)
        NSApp.activate(ignoringOtherApps: true)
    }

    func obtainTerminalSessionForWorkspace(hostID: UUID, in target: WorkspaceWindowController) -> SSHTerminalSession? {
        if let existing = existingTerminalSession(for: hostID) {
            let ownedElsewhere = workspaceWindows.contains { $0 !== target && $0.hasOpenTab(existing.id) }
            if !ownedElsewhere {
                return existing
            }
        }
        return createAdditionalTerminalSession(for: hostID)
    }

    private func registerWorkspaceWindow(_ controller: WorkspaceWindowController) {
        controller.onDidClose = { [weak self] closed in
            guard let self else { return }
            self.workspaceWindows.removeAll { $0 === closed }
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

    private func makeTerminalSession(for id: UUID) -> SSHTerminalSession? {
        guard !isShuttingDown, let state = states[id] else { return nil }
        let instance = (nextTerminalInstanceByHost[id] ?? 0) + 1
        nextTerminalInstanceByHost[id] = instance
        let session = SSHTerminalSession(
            instanceNumber: instance,
            server: state.server,
            isDemo: isDemo,
            presenter: presenter,
            jumpHost: jumpChannel(for: state.server),
            useSavedCredentials: { [weak state] in state?.useSavedCredentials ?? true },
            netdURLProvider: { SSHAppSupport.netdURL() },
            meshControlSocketProvider: { [weak self] in self?.meshController.controlSocketPath },
            ensureMeshDaemonReady: { [weak self] in
                await self?.meshController.ensureDaemonRunningIfNeeded(silent: true) ?? false
            },
            selfMeshNodeIDProvider: { [weak self] in
                self?.meshController.status.selfNodeId
            }
        )
        session.onOpenTabInCurrentDirectory = { [weak self, weak session] in
            guard let self, let session else { return }
            self.openTabInCurrentDirectory(from: session.id)
        }
        if let peerNodeID = state.server.peerNodeID {
            if let livePeer = meshController.peer(for: peerNodeID),
               livePeer.node.online,
               livePeer.linkType != .disconnected {
                session.meshLinkType = livePeer.linkType
                if livePeer.rttMillis > 0 {
                    session.latencyMilliseconds = Int(livePeer.rttMillis)
                }
            }
            session.onPerformDirectUpgrade = { [weak self] in
                guard let self else {
                    return (false, nil, AppLanguageStore.shared.tr("暂无法升级直连，已继续保持当前连接"))
                }
                return await self.performPeerDirectUpgrade(nodeID: peerNodeID)
            }
        }
        session.didConnect = { [weak self, weak session] in
            guard let self else { return }
            self.start(id, automatic: true, reveal: false)
            if let tabID = session?.id {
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
            if self.existingSFTPSessions(forHost: id, sessionID: session.id).contains(where: \.isLiveFollowingActive) {
                return true
            }
            return self.existingTerminalSession(for: id)?.id == session.id
                && self.existingSFTPSession(for: id)?.isLiveFollowingActive == true
        }
        session.onRemoteDirectoryChanged = { [weak self, weak session] dir in
            guard let self, let session else { return }
            for scoped in self.existingSFTPSessions(forHost: id, sessionID: session.id) {
                scoped.handleTerminalDirectoryChanged(dir, verified: true)
            }
            if self.existingTerminalSession(for: id)?.id == session.id {
                self.existingSFTPSession(for: id)?.handleTerminalDirectoryChanged(dir, verified: true)
            }
        }
        session.onHeuristicDirectoryChanged = { [weak self, weak session] dir in
            guard let self, let session else { return }
            for scoped in self.existingSFTPSessions(forHost: id, sessionID: session.id) {
                scoped.handleTerminalDirectoryChanged(dir, verified: false)
            }
            if self.existingTerminalSession(for: id)?.id == session.id {
                self.existingSFTPSession(for: id)?.handleTerminalDirectoryChanged(dir, verified: false)
            }
        }
        wireTerminalFeatureBridges(for: session, hostID: id)
        if let lastSameHostIndex = terminalSessions.lastIndex(where: { $0.server.id == id }) {
            terminalSessions.insert(session, at: lastSameHostIndex + 1)
        } else {
            terminalSessions.append(session)
        }
        activeTerminalByHost[id] = session.id
        return session
    }

    func terminalSession(for id: UUID) -> SSHTerminalSession? {
        if let existing = existingTerminalSession(for: id) { return existing }
        return makeTerminalSession(for: id)
    }

    @discardableResult
    func createAdditionalTerminalSession(for id: UUID) -> SSHTerminalSession? {
        makeTerminalSession(for: id)
    }

    func existingTerminalSession(for id: UUID) -> SSHTerminalSession? {
        if let activeID = activeTerminalByHost[id],
           let match = terminalSessions.first(where: { $0.id == activeID && $0.server.id == id }) {
            return match
        }
        return terminalSessions.first { $0.server.id == id }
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

    func existingSFTPSession(for id: UUID, workspaceID: UUID?, sessionID: UUID? = nil) -> SSHSFTPSession? {
        sftpSessions[SFTPSessionKey(hostID: id, workspaceID: workspaceID, sessionID: sessionID)]
    }

    func existingSFTPSessions(forHost hostID: UUID) -> [SSHSFTPSession] {
        sftpSessions.compactMap { $0.key.hostID == hostID ? $0.value : nil }
    }

    func existingSFTPSessions(forHost hostID: UUID, sessionID: UUID) -> [SSHSFTPSession] {
        sftpSessions.compactMap { ($0.key.hostID == hostID && $0.key.sessionID == sessionID) ? $0.value : nil }
    }

    func discardSFTPSessions(forSessionID sessionID: UUID) {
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
        sessionID: UUID? = nil,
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
            sessionKey: key,
            server: state.server,
            isDemo: isDemo,
            presenter: presenter,
            jumpHost: jumpChannel(for: state.server),
            rootAnchorPath: rootAnchorPath,
            isLockedToRoot: isLockedToRoot,
            useSavedCredentials: { [weak state] in state?.useSavedCredentials ?? true },
            netdURLProvider: { SSHAppSupport.netdURL() },
            meshControlSocketProvider: { [weak self] in self?.meshController.controlSocketPath },
            ensureMeshDaemonReady: { [weak self] in
                await self?.meshController.ensureDaemonRunningIfNeeded(silent: true) ?? false
            },
            restartMeshDaemon: { [weak self] in
                await self?.meshController.restartDaemonForBridgeUpgrade() ?? false
            }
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
        openPrimaryWorkbenchWindow(selecting: id, focus: true)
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
        EphemeralPortForwardRegistry.shared.clearServer(id, model: self)
        let removedMeshForwards = EphemeralPortForwardRegistry.shared.clearServerMeshForwards(id, model: self)
        if !removedMeshForwards.isEmpty && !isShuttingDown {
            stopTrackedMeshDirectPortForwards(removedMeshForwards)
        }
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
            guard let ms = updatedPeer?.rttMillis, ms > 0 else { return nil }
            return Int(ms)
        }()
        if let updatedPeer {
            syncMeshLinkStatusToTerminalSessions(
                peerNodeID: nodeID,
                linkType: updatedPeer.linkType,
                rttMillis: resolvedRTT
            )
        }
        if outcome.isDirect || updatedPeer?.linkType == .direct {
            return (true, resolvedRTT, nil)
        }
        let reason = outcome.message.map { AppLanguageStore.shared.tr($0) }
            ?? AppLanguageStore.shared.tr("当前网络暂不支持直连，已保持稳定中继")
        return (false, resolvedRTT, reason)
    }

    func syncMeshLinkStatusToTerminalSessions(
        peerNodeID: String,
        linkType: MeshLinkType,
        rttMillis: Int?
    ) {
        var visited = Set<ObjectIdentifier>()
        func visit(_ session: SSHTerminalSession) {
            let oid = ObjectIdentifier(session)
            guard visited.insert(oid).inserted else { return }
            if session.server.peerNodeID == peerNodeID,
               session.status == .connected || session.status == .preview {
                session.meshLinkType = linkType
                if let rttMillis, rttMillis > 0 {
                    session.latencyMilliseconds = rttMillis
                }
            }
            if let companions = session._splitContainer?.companions {
                for companion in companions {
                    visit(companion)
                }
            }
        }

        for session in terminalSessions {
            visit(session)
        }
        for workspace in workspaceWindows {
            for tab in workspace.openTabs {
                visit(tab)
            }
        }
    }
}
