import AppKit
import Foundation
import SSHMonCore

extension AppModel {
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
            identities: identities,
            jumpChannels: jumpChannels,
            servers: servers,
            defaultPanelPreferences: defaultPanelPreferences,
            dockPreferences: dockPreferences
        )
        return try archive.encoded()
    }

    @discardableResult
    func importConfigurationData(_ data: Data) throws -> (addedServers: Int, addedChannels: Int, addedIdentities: Int) {
        let archive = try SSHMonConfigurationArchive.decode(from: data)
        var addedIdentities = 0
        var identityIDMap: [UUID: UUID] = [:]
        for incoming in archive.identities {
            let sanitized = incoming.sanitized
            if let existing = identities.first(where: {
                $0.id == sanitized.id || (
                    $0.displayName.caseInsensitiveCompare(sanitized.displayName) == .orderedSame
                    && $0.username == sanitized.username
                    && $0.authentication == sanitized.authentication
                )
            }) {
                identityIDMap[sanitized.id] = existing.id
            } else {
                var importedIdentity = sanitized
                importedIdentity.hasSavedPassword = false
                importedIdentity.hasSavedPassphrase = false
                identities.append(importedIdentity)
                identityIDMap[sanitized.id] = importedIdentity.id
                addedIdentities += 1
            }
        }
        persistIdentities()

        var addedChannels = 0
        var channelIDMap: [UUID: UUID] = [:]
        for var incoming in archive.jumpChannels {
            if let oldIdentity = incoming.identityID {
                incoming.identityID = identityIDMap[oldIdentity] ?? oldIdentity
            }
            if let existing = jumpChannels.first(where: {
                $0.id == incoming.id || (
                    $0.host == incoming.host
                    && $0.port == incoming.port
                    && $0.username == incoming.username
                    && $0.identityID == incoming.identityID
                )
            }) {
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
            if let oldIdentity = incoming.identityID {
                incoming.identityID = identityIDMap[oldIdentity] ?? oldIdentity
            }
            let duplicate = servers.contains {
                $0.id == incoming.id || (
                    $0.host == incoming.host
                    && $0.port == incoming.port
                    && $0.username == incoming.username
                    && $0.jumpChannelID == incoming.jumpChannelID
                    && $0.peerNodeID == incoming.peerNodeID
                    && $0.isPeerSelfHost == incoming.isPeerSelfHost
                    && $0.peerRouteMode == incoming.peerRouteMode
                    && $0.identityID == incoming.identityID
                )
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
        return (addedServers, addedChannels, addedIdentities)
    }

    func synchronizeStripIfNeeded() {
        notifyLowFrequencyStateChanged()
        refreshDetailVisibility()
    }

    func exportConfigurationInteractive() {
        guard !isDemo else { backupMessage = "演示模式不导出真实配置。"; return }
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSSavePanel()
        panel.title = "导出 SSH Mon 脱敏配置"
        panel.message = "导出全部服务器、身份凭证与跳板拓扑配置（不含任何密码、私钥或访问令牌）。"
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
                    let idSuffix = self.identities.isEmpty ? "" : "、\(self.identities.count) 项身份凭证"
                    self.backupMessage = "已成功导出 \(self.servers.count) 台服务器、\(self.jumpChannels.count) 条跳板\(idSuffix)配置（不含敏感凭据）。"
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
        picker.message = "合并导入服务器、身份凭证与跳板拓扑（已有同地址连接会自动去重，不会覆盖现有配置）。"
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
                        self.backupMessage = "配置文件过大，已停止导入。"
                        return
                    }
                    let data = try Data(contentsOf: url)
                    let result = try self.importConfigurationData(data)
                    let idSuffix = result.addedIdentities > 0 ? "、\(result.addedIdentities) 项身份凭证" : ""
                    self.backupMessage = "导入完成：新增 \(result.addedServers) 台服务器、\(result.addedChannels) 条跳板通道\(idSuffix)。"
                } catch {
                    self.backupMessage = "导入失败：\(cleanLabel(error.localizedDescription))"
                }
            }
        }
    }

    func persistJumpChannels() {
        if !isDemo, let data = try? JSONEncoder().encode(jumpChannels) {
            defaults.set(data, forKey: "ssh.jump-channels.v1")
        }
    }
}
