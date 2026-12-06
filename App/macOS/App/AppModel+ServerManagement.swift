import Foundation
import SSHMonCore
import SSHMonSSHMac

extension AppModel {
    // MARK: - Server, Credential & Jump Channel Management

    func startSelected() {
        if let id = selectedID { start(id) }
    }

    func start(_ id: UUID, automatic: Bool = false, password: PasswordSubmission? = nil, reveal: Bool = true) {
        guard !isUpdatingServers, !isShuttingDown, !isDemo, let state = states[id],
              !state.connecting, !state.isMonitoring, !state.isShuttingDown else { return }
        if let password {
            pendingPasswords.set(password, for: id)
            pendingPasswordsRevision &+= 1
        }
        let submission = automatic ? nil : pendingPasswords.take(for: id)
        if submission != nil {
            pendingPasswordsRevision &+= 1
        }
        connections[id]?.connect(automatic: automatic, password: submission)
        if !automatic && reveal { showSidebarHandle(focus: id) }
        notifyLowFrequencyStateChanged()
    }

    func setRestoreAtLaunch(hostID: UUID, enabled: Bool) {
        guard !isDemo, states[hostID] != nil else { return }
        if enabled { restoreHostIDs.insert(hostID) } else { restoreHostIDs.remove(hostID) }
        defaults.set(restoreHostIDs.map(\.uuidString).sorted(), forKey: "monitoring.restore-hosts.v1")
    }

    func stop(_ id: UUID) {
        connections[id]?.disconnect()
    }

    func disconnect() {
        if let id = selectedID { stop(id) }
    }

    func save(server: ServerDefinition, connect: Bool = false, password: PasswordSubmission? = nil, reveal: Bool = true) {
        guard !isUpdatingServers, !isShuttingDown else { return }
        if (server.isPeerSelfHost || server.usesPeerHostSSH), let peerID = server.peerNodeID, isSelfPeerNodeID(peerID) {
            return
        }
        if (server.isPeerSelfHost || server.usesPeerHostSSH), let peerID = server.peerNodeID {
            clearPeerDismissedFromAutoSync(peerID)
        }
        pendingPeerNodeIDForNewServer = nil
        isUpdatingServers = true
        Task {
            discardTerminal(for: server.id)
            if let existing = connections[server.id] { await existing.shutdown() }
            guard !isShuttingDown else { isUpdatingServers = false; return }
            if let previous = states[server.id]?.server, !previous.hasSameAuthenticationTarget(as: server) {
                pendingPasswords.discard(for: server.id)
                pendingPasswordsRevision &+= 1
            }
            if let password {
                pendingPasswords.set(password, for: server.id)
                pendingPasswordsRevision &+= 1
            }
            if let state = states[server.id] { state.updateServer(server) }
            else { createSession(server) }
            services.resetHost(hostID: server.id, name: server.name)
            if let index = servers.firstIndex(where: { $0.id == server.id }) { servers[index] = server }
            else { servers.append(server) }
            selectedID = server.id
            persist()
            isUpdatingServers = false
            meshController.notifyServerStateChanged()
            if reveal { showSidebarHandle(focus: server.id) }
            if connect { start(server.id) }
        }
    }

    func delete(server: ServerDefinition) {
        guard !isUpdatingServers, !isShuttingDown else { return }
        if (server.isPeerSelfHost || server.usesPeerHostSSH), let peerID = server.peerNodeID {
            markPeerDismissedFromAutoSync(peerID)
        }
        pendingPasswords.discard(for: server.id)
        pendingPasswordsRevision &+= 1
        isUpdatingServers = true
        Task {
            discardTerminal(for: server.id)
            if let connection = connections[server.id] {
                await connection.shutdown()
                let result = await connection.deleteCredentials()
                credentialMessage = result.message
                guard result.success else {
                    states[server.id]?.isShuttingDown = isShuttingDown
                    isUpdatingServers = false
                    return
                }
            }
            guard await services.removeHost(hostID: server.id) else {
                states[server.id]?.isShuttingDown = isShuttingDown
                credentialMessage = "凭据已清理，但脱敏快照清理失败；已保留服务器，请检查本地目录权限后重试。"
                isUpdatingServers = false
                return
            }
            panels.removeValue(forKey: server.id)?.hide()
            if !isDemo {
                try? CredentialsStore(allowInteraction: false).deleteSSHPrivateKey(for: server.id)
                clearCachedKeychainPublicKey(for: server.id)
            }
            states[server.id]?.connectionState.onLowFrequencyChange = nil
            connections.removeValue(forKey: server.id)
            states.removeValue(forKey: server.id)
            servers.removeAll { $0.id == server.id }
            detachedHostIDs.remove(server.id)
            persistDetachedPanels()
            updateDockPreferences {
                $0.favorites.remove(server.id)
                $0.rotationExcluded.remove(server.id)
                $0.order.removeAll { $0 == server.id }
                if $0.selectedHostID == server.id { $0.selectedHostID = nil }
            }
            restoreHostIDs.remove(server.id)
            if !isDemo {
                defaults.set(restoreHostIDs.map(\.uuidString).sorted(), forKey: "monitoring.restore-hosts.v1")
            }
            if selectedID == server.id { selectedID = servers.first?.id }
            panelPreferences.remove(hostID: server.id)
            panelPreferencesRevision &+= 1
            if !isDemo {
                defaults.removeObject(forKey: "panel.frame.\(server.id).v1")
                defaults.removeObject(forKey: "panel.visible.\(server.id)")
            }
            persist()
            isUpdatingServers = false
            meshController.notifyServerStateChanged()
        }
    }

    func forget(for server: ServerDefinition) {
        guard !isUpdatingServers, !isShuttingDown, let connection = connections[server.id] else { return }
        pendingPasswords.discard(for: server.id)
        pendingPasswordsRevision &+= 1
        discardTerminal(for: server.id)
        isUpdatingServers = true
        Task {
            credentialMessage = await connection.deleteCredentials().message
            isUpdatingServers = false
        }
    }

    func resetHostTrust(for server: ServerDefinition) {
        guard !isUpdatingServers, !isShuttingDown, let connection = connections[server.id] else { return }
        discardTerminal(for: server.id)
        isUpdatingServers = true
        Task {
            credentialMessage = await connection.resetHostTrust().message
            isUpdatingServers = false
        }
    }

    func resetJumpChannelHostTrust(_ channel: SSHJumpChannel) {
        guard !isUpdatingServers, !isShuttingDown else { return }
        isUpdatingServers = true
        Task {
            let attached = serversUsingJumpChannel(channel.id)
            for server in attached {
                discardTerminal(for: server.id)
                await connections[server.id]?.shutdown()
            }
            guard !isShuttingDown else { isUpdatingServers = false; return }
            for server in attached { states[server.id]?.isShuttingDown = false }
            do {
                let store = SSHCoordinator(helperURL: SSHAppSupport.helperURL() ?? Bundle.main.bundleURL)
                try await store.resetHostTrust(configuration: channel.configuration(useSavedCredentials: false))
                channelMessage = "已清除跳板「\(cleanLabel(channel.displayName))」的旧主机指纹记录，下次连接或测试时将提示重新核对。"
            } catch {
                channelMessage = "无法清除跳板指纹记录：\(cleanLabel(error.localizedDescription))"
            }
            isUpdatingServers = false
        }
    }

    func persist() {
        if !isDemo, let data = try? JSONEncoder().encode(servers) {
            defaults.set(data, forKey: "servers.v1")
        }
    }

    func jumpChannel(for server: ServerDefinition) -> SSHJumpChannel? {
        jumpChannels.first { $0.id == server.jumpChannelID }
    }

    func channelUseCount(_ id: UUID) -> Int {
        serversUsingJumpChannel(id).count
    }

    private func serversUsingJumpChannel(_ id: UUID) -> [ServerDefinition] {
        servers.filter { server in
            guard let leafID = server.jumpChannelID else { return false }
            if leafID == id { return true }
            let chain = try? SSHJumpChannel.resolveChain(leafID: leafID, channels: jumpChannels)
            return chain?.contains { $0.id == id } == true
        }
    }

    func saveJumpChannel(_ channel: SSHJumpChannel) {
        guard !isUpdatingServers, !isShuttingDown else { return }
        if let error = channel.validationMessage { channelMessage = error; return }
        isUpdatingServers = true
        Task {
            let attached = serversUsingJumpChannel(channel.id)
            for server in attached {
                pendingPasswords.discard(for: server.id)
                pendingPasswordsRevision &+= 1
                discardTerminal(for: server.id)
                await connections[server.id]?.shutdown()
            }
            guard !isShuttingDown else { isUpdatingServers = false; return }
            if let index = jumpChannels.firstIndex(where: { $0.id == channel.id }) { jumpChannels[index] = channel }
            else { jumpChannels.append(channel) }
            for server in attached {
                states[server.id]?.isShuttingDown = false
                states[server.id]?.diagnostic = "跳板通道已更新，请重新连接。"
            }
            persistJumpChannels()
            channelMessage = attached.isEmpty ? "通道已保存，可在服务器连接配置中选择。" : "通道已更新，关联服务器已断开，请重新连接。"
            isUpdatingServers = false
        }
    }

    func forgetJumpChannelCredentials(_ channel: SSHJumpChannel) {
        guard !isUpdatingServers, !isShuttingDown else { return }
        isUpdatingServers = true
        Task {
            let attached = serversUsingJumpChannel(channel.id)
            for server in attached {
                discardTerminal(for: server.id)
                await connections[server.id]?.shutdown()
            }
            guard !isShuttingDown else { isUpdatingServers = false; return }
            for server in attached { states[server.id]?.isShuttingDown = false }
            do {
                let store = SSHCoordinator(helperURL: SSHAppSupport.helperURL() ?? Bundle.main.bundleURL)
                try await store.forgetSavedCredentials(configuration: channel.configuration(useSavedCredentials: false))
                channelMessage = "已删除“\(cleanLabel(channel.displayName))”保存的跳板凭据。下次连接需重新输入。"
            } catch {
                channelMessage = "无法删除“\(cleanLabel(channel.displayName))”的凭据，请在钥匙串访问中检查权限后重试。"
            }
            isUpdatingServers = false
        }
    }

    func deleteJumpChannel(_ channel: SSHJumpChannel) {
        guard !isUpdatingServers, !isShuttingDown else { return }
        guard !jumpChannels.contains(where: { $0.parentJumpChannelID == channel.id }) else {
            channelMessage = "请先为依赖此通道的跳板改选上级跳板，再删除。"
            return
        }
        guard channelUseCount(channel.id) == 0 else {
            channelMessage = "请先为关联服务器改选其他通道，再删除。"
            return
        }
        isUpdatingServers = true
        Task {
            do {
                let store = SSHCoordinator(helperURL: SSHAppSupport.helperURL() ?? Bundle.main.bundleURL)
                try await store.forgetSavedCredentials(configuration: channel.configuration())
                jumpChannels.removeAll { $0.id == channel.id }
                persistJumpChannels()
                channelMessage = "通道及其保存的凭据已删除。"
            } catch {
                channelMessage = "无法清理通道凭据，已保留通道，请重试。"
            }
            isUpdatingServers = false
        }
    }
}
