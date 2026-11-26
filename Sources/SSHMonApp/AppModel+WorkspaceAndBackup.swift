import AppKit
import Foundation
import SSHMonCore

extension AppModel {
    // MARK: - Terminal, SFTP & Dock Workspace Orchestration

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
        if changed, let sftp = sftpSessions[hostID], sftp.isLiveFollowingActive {
            sftp.followTerminalPath(silentIfUnavailable: true)
        }
    }

    func removeIdleDuplicateSessionIfUnused(_ tabID: UUID) {
        guard let idx = terminalSessions.firstIndex(where: { $0.id == tabID }) else { return }
        let target = terminalSessions[idx]
        target.stop()
        terminalSessions.remove(at: idx)
        if activeTerminalByHost[target.server.id] == tabID {
            activeTerminalByHost[target.server.id] = sessions(for: target.server.id).last?.id
        }
    }

    func openTabInCurrentDirectory(from sourceTabID: UUID) {
        guard let source = session(byTabID: sourceTabID) else { return }
        if let ownerWorkspace = workspaceWindows.first(where: { $0.hasOpenTab(sourceTabID) }) {
            ownerWorkspace.openTabInCurrentDirectory(from: sourceTabID)
            return
        }
        if let ownerPanel = panels.values.first(where: { $0.hasOpenTab(sourceTabID) }) {
            ownerPanel.openTabInCurrentDirectory(from: sourceTabID)
            return
        }
        if let strip {
            strip.session.openTabInCurrentDirectory(from: sourceTabID)
            return
        }
        panels[source.server.id]?.openTabInCurrentDirectory(from: sourceTabID)
    }

    func notifyWorkspaceSessionsChanged() {
        objectWillChange.send()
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
        if let panel = panels[hostID], panel.panel.isVisible {
            panel.panel.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        showPanel(for: hostID)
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
            self.objectWillChange.send()
            self.standardWindowsDidChange?(false)
        }
        controller.onWindowStateChanged = { [weak self] activate in
            guard let self else { return }
            self.objectWillChange.send()
            self.standardWindowsDidChange?(activate)
        }
        workspaceWindows.append(controller)
    }

    @discardableResult
    func openWorkspaceTerminal(for id: UUID, inNewWindow: Bool = false) -> WorkspaceWindowController? {
        guard !isUpdatingServers, !isShuttingDown, states[id] != nil else { return nil }
        strip?.closePreview()
        panels[id]?.collapseTerminal()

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
        return controller
    }

    @discardableResult
    func openWorkspaceSFTP(for id: UUID, inNewWindow: Bool = false) -> WorkspaceWindowController? {
        guard !isUpdatingServers, !isShuttingDown, states[id] != nil else { return nil }
        strip?.closePreview()
        panels[id]?.collapseSFTP()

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
            }
        )
        session.onOpenTabInCurrentDirectory = { [weak self, weak session] in
            guard let self, let session else { return }
            self.openTabInCurrentDirectory(from: session.id)
        }
        if let peerNodeID = state.server.peerNodeID {
            session.onUpgradePeerDirect = { [weak self] in
                guard let self else { return }
                Task { await self.meshController.upgradePeerDirect(nodeID: peerNodeID) }
            }
        }
        session.didConnect = { [weak self] in
            guard let self else { return }
            self.start(id, automatic: true, reveal: false)
            if let sftp = self.sftpSessions[id], sftp.isLiveFollowingActive {
                sftp.followTerminalPath(silentIfUnavailable: true)
            }
        }
        session.shouldLiveSyncDirectory = { [weak self, weak session] in
            guard let self, let session else { return false }
            return self.existingTerminalSession(for: id)?.id == session.id
                && self.sftpSessions[id]?.isLiveFollowingActive == true
        }
        session.onRemoteDirectoryChanged = { [weak self, weak session] dir in
            guard let self, let session, self.existingTerminalSession(for: id)?.id == session.id else { return }
            self.sftpSessions[id]?.handleTerminalDirectoryChanged(dir, verified: true)
        }
        session.onHeuristicDirectoryChanged = { [weak self, weak session] dir in
            guard let self, let session, self.existingTerminalSession(for: id)?.id == session.id else { return }
            self.sftpSessions[id]?.handleTerminalDirectoryChanged(dir, verified: false)
        }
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
        panels[id]?.collapseTerminal()
        return terminalSession(for: id)
    }

    func existingSFTPSession(for id: UUID) -> SSHSFTPSession? {
        sftpSessions[id]
    }

    func sftpSession(for id: UUID) -> SSHSFTPSession? {
        if let existing = sftpSessions[id] { return existing }
        guard !isShuttingDown, let state = states[id] else { return nil }
        let created = SSHSFTPSession(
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
            restartMeshDaemon: { [weak self] in
                await self?.meshController.restartDaemonForBridgeUpgrade() ?? false
            }
        )
        created.didConnect = { [weak self] in self?.start(id, automatic: true, reveal: false) }
        created.activeTerminalProvider = { [weak self] in
            self?.existingTerminalSession(for: id)
        }
        created.openTerminalAction = { [weak self] in
            self?.openTerminal(for: id, toggle: false)
        }
        sftpSessions[id] = created
        return created
    }

    func prepareSharedSFTP(for id: UUID) -> SSHSFTPSession? {
        panels[id]?.collapseSFTP()
        return sftpSession(for: id)
    }

    func openSFTP(for id: UUID, toggle: Bool = true) {
        _ = openWorkspaceSFTP(for: id, inNewWindow: false)
    }

    func detachWorkspace(for id: UUID, expandTerminal: Bool, expandSFTP: Bool) {
        guard !isUpdatingServers, let panel = panels[id] else { return }
        strip?.handoffTerminalPreview(for: id)
        if expandTerminal || expandSFTP {
            if expandTerminal {
                _ = openWorkspaceTerminal(for: id, inNewWindow: false)
            }
            if expandSFTP {
                _ = openWorkspaceSFTP(for: id, inNewWindow: false)
            }
            return
        }
        detachedHostIDs.insert(id)
        panel.show()
        panel.panel.makeKeyAndOrderFront(nil)
        persistDetachedPanels()
        refreshDetailVisibility()
    }

    func openTerminal(for id: UUID, toggle: Bool = true) {
        _ = openWorkspaceTerminal(for: id, inNewWindow: false)
    }

    func runTerminalCommand(for id: UUID, command: String, execute: Bool = true) {
        guard !isUpdatingServers else { return }
        if let controller = openWorkspaceTerminal(for: id, inNewWindow: false) {
            controller.terminalSession?.sendShellCommand(command, execute: execute)
        }
    }

    func discardTerminal(for id: UUID) {
        for workspace in workspaceWindows {
            workspace.removeHostSessions(id)
        }
        panels[id]?.collapseTerminal()
        panels[id]?.collapseSFTP()
        strip?.collapseTerminal(for: id)
        strip?.collapseSFTP(for: id)
        let matching = terminalSessions.filter { $0.server.id == id }
        terminalSessions.removeAll { $0.server.id == id }
        activeTerminalByHost.removeValue(forKey: id)
        nextTerminalInstanceByHost.removeValue(forKey: id)
        for session in matching { session.stop() }
        if let sftp = sftpSessions.removeValue(forKey: id) {
            sftp.stop()
        }
    }

    func showTerminalPreview() {
        guard isDemo, let id = selectedID else { return }
        showStrip()
        _ = openWorkspaceTerminal(for: id)
    }

    func persistDetachedPanels() {
        if !isDemo { defaults.set(detachedHostIDs.map(\.uuidString).sorted(), forKey: "panel.detached.v2") }
    }

    var orderedDockServers: [ServerDefinition] {
        let indexed = Dictionary(servers.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return dockPreferences.orderedIDs(servers.map(\.id)).compactMap { indexed[$0] }
    }

    func updateDockPreferences(_ update: (inout MonitorDockPreferences) -> Void) {
        var value = dockPreferences; update(&value); value.sanitize()
        guard value != dockPreferences else { return }
        dockPreferences = value
        if !isDemo, let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: "dock.preferences.v1") }
    }

    func showDock(focus id: UUID? = nil) {
        if let id { updateDockPreferences { $0.selectedHostID = id } }
        stripVisible = true
        if !isDemo { defaults.set(true, forKey: "strip.visible.v1") }
        showStrip()
    }

    func collectPanels() {
        strip?.closePreview()
        for panel in panels.values { panel.hide() }
        detachedHostIDs.removeAll(); persistDetachedPanels(); showDock()
        refreshDetailVisibility()
    }

    func moveDockServer(_ id: UUID, by offset: Int) {
        var ids = orderedDockServers.map(\.id)
        guard let index = ids.firstIndex(of: id), ids.indices.contains(index + offset) else { return }
        guard dockPreferences.favorites.contains(id) == dockPreferences.favorites.contains(ids[index + offset]) else { return }
        ids.swapAt(index, index + offset)
        updateDockPreferences { $0.order = ids }
    }

    func reorderDockServer(fromID: UUID, toID: UUID) {
        guard fromID != toID else { return }
        var ids = orderedDockServers.map(\.id)
        guard let fromIdx = ids.firstIndex(of: fromID),
              let toIdx = ids.firstIndex(of: toID),
              dockPreferences.favorites.contains(fromID) == dockPreferences.favorites.contains(toID) else { return }
        let moved = ids.remove(at: fromIdx)
        ids.insert(moved, at: toIdx)
        updateDockPreferences { $0.order = ids }
    }

    // MARK: - Power / Network Recovery & Configuration Backup

    func checkTerminalsAfterNetworkOrWake() {
        for terminal in terminalSessions { terminal.handleNetworkOrWakeChange() }
    }

    func triggerTerminalAutoReconnectAfterNetworkRecovery() {
        for terminal in terminalSessions { terminal.triggerAutoReconnectIfNeeded() }
    }

    func checkSFTPAfterNetworkOrWake() {
        for sftp in sftpSessions.values { sftp.handleNetworkOrWakeChange() }
    }

    func suspendAll() {
        strip?.setSuspended(true)
        for connection in connections.values { connection.suspend() }
    }

    func resumeAll() {
        strip?.setSuspended(false)
        for connection in connections.values { connection.resume() }
        checkTerminalsAfterNetworkOrWake()
        checkSFTPAfterNetworkOrWake()
        Task { await meshController.notifyNetworkChanged() }
    }

    func handleNetworkRouteChanged() {
        for connection in connections.values { connection.handleNetworkRouteChange() }
        checkTerminalsAfterNetworkOrWake()
        checkSFTPAfterNetworkOrWake()
        Task { await meshController.notifyNetworkChanged() }
    }

    func exportConfigurationData() throws -> Data {
        let archive = SSHMonConfigurationArchive(
            jumpChannels: jumpChannels,
            servers: servers,
            defaultPanelPreferences: defaultPanelPreferences,
            dockPreferences: dockPreferences
        )
        return try archive.encoded()
    }

    @discardableResult
    func importConfigurationData(_ data: Data) throws -> (addedServers: Int, addedChannels: Int) {
        let archive = try SSHMonConfigurationArchive.decode(from: data)
        var addedChannels = 0
        var channelIDMap: [UUID: UUID] = [:]
        for incoming in archive.jumpChannels {
            if let existing = jumpChannels.first(where: { $0.id == incoming.id || ($0.host == incoming.host && $0.port == incoming.port && $0.username == incoming.username) }) {
                channelIDMap[incoming.id] = existing.id
            } else {
                jumpChannels.append(incoming)
                channelIDMap[incoming.id] = incoming.id
                addedChannels += 1
            }
        }
        persistJumpChannels()

        var addedServers = 0
        for var incoming in archive.servers {
            if let oldJump = incoming.jumpChannelID {
                incoming.jumpChannelID = channelIDMap[oldJump] ?? oldJump
            }
            let duplicate = servers.contains {
                $0.id == incoming.id || ($0.host == incoming.host && $0.port == incoming.port && $0.username == incoming.username && $0.jumpChannelID == incoming.jumpChannelID && $0.peerNodeID == incoming.peerNodeID && $0.isPeerSelfHost == incoming.isPeerSelfHost)
            }
            guard !duplicate else { continue }
            createSession(incoming)
            servers.append(incoming)
            addedServers += 1
        }
        if selectedID == nil { selectedID = servers.first?.id }
        persist()
        synchronizeStripIfNeeded()
        if addedServers > 0 {
            meshController.notifyServerStateChanged()
        }
        return (addedServers, addedChannels)
    }

    func synchronizeStripIfNeeded() {
        objectWillChange.send()
        refreshDetailVisibility()
    }

    func exportConfigurationInteractive() {
        guard !isDemo else { backupMessage = "演示模式不导出真实配置。"; return }
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSSavePanel()
        panel.title = "导出 SSH Mon 脱敏配置"
        panel.message = "导出全部服务器与跳板拓扑配置（不含任何密码、私钥或访问令牌）。"
        panel.nameFieldStringValue = "ssh-mon-config.json"
        panel.canCreateDirectories = true
        panel.level = .modalPanel
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let data = try self.exportConfigurationData()
                    try data.write(to: url, options: .atomic)
                    self.backupMessage = "已成功导出 \(self.servers.count) 台服务器与 \(self.jumpChannels.count) 条跳板配置（不含敏感凭据）。"
                } catch {
                    self.backupMessage = "导出失败：\(cleanLabel(error.localizedDescription))"
                }
            }
        }
    }

    func importConfigurationInteractive() {
        guard !isDemo, !isUpdatingServers, !isShuttingDown else { return }
        NSApp.activate(ignoringOtherApps: true)
        let picker = NSOpenPanel()
        picker.title = "导入 SSH Mon 配置文件"
        picker.message = "合并导入服务器与跳板拓扑（已有同地址连接会自动去重，不会覆盖现有配置）。"
        picker.canChooseDirectories = false
        picker.allowsMultipleSelection = false
        picker.level = .modalPanel
        picker.begin { [weak self] response in
            guard response == .OK, let url = picker.url else { return }
            Task { @MainActor [weak self] in
                guard let self, !self.isUpdatingServers, !self.isShuttingDown else { return }
                do {
                    let values = try url.resourceValues(forKeys: [.fileSizeKey, .isSymbolicLinkKey])
                    guard values.isSymbolicLink != true else { self.backupMessage = "拒绝导入符号链接文件。"; return }
                    if let size = values.fileSize, size > SSHMonConfigurationArchive.maximumBytes {
                        self.backupMessage = "配置文件过大，已停止导入。"; return
                    }
                    let data = try Data(contentsOf: url)
                    let result = try self.importConfigurationData(data)
                    self.backupMessage = "导入完成：新增 \(result.addedServers) 台服务器、\(result.addedChannels) 条跳板通道。"
                } catch {
                    self.backupMessage = "导入失败：\(cleanLabel(error.localizedDescription))"
                }
            }
        }
    }

    func persistJumpChannels() {
        if !isDemo, let data = try? JSONEncoder().encode(jumpChannels) { defaults.set(data, forKey: "ssh.jump-channels.v1") }
    }
}
