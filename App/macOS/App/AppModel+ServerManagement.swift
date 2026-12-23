import Foundation
import Observation
import SSHMonCore
import SSHMonSSHMac

@MainActor
@Observable
final class SettingsPresentationState {
    /// Explicit boolean intent to open `ServerEditorSheet` for creating a host (independent of `servers.isEmpty`).
    var presentAddServer = false
    /// Monotonic trigger incremented on every add-server request, even when `selectedID` is already `nil`.
    var addServerRequestRevision = 0
    /// Guards the `selectedID -> nil` transition caused by deleting the last server so the fleet stays on its empty state.
    var suppressAutoEditorAfterDelete = false
    /// Tracks whether the most recently viewed Settings pane has already been restored for this `AppModel`.
    var didRestoreLastPane = false
}

@MainActor
private enum AppModelSettingsPresentationStorage {
    static let states = NSMapTable<AppModel, SettingsPresentationState>.weakToStrongObjects()

    static func state(for model: AppModel) -> SettingsPresentationState {
        if let existing = states.object(forKey: model) {
            return existing
        }
        let created = SettingsPresentationState()
        states.setObject(created, forKey: model)
        return created
    }
}

private struct ActiveTunnelForwardSignature: Equatable {
    let kind: SSHPortForwardKind
    let bindHost: String
    let bindPort: Int
    let targetHost: String
    let targetPort: Int
    let bindSocketPath: String
    let targetSocketPath: String

    init(_ rule: SSHPortForwardRule) {
        self.kind = rule.kind
        self.bindHost = rule.bindHost
        self.bindPort = rule.bindPort
        self.targetHost = rule.targetHost
        self.targetPort = rule.targetPort
        self.bindSocketPath = rule.bindSocketPath
        self.targetSocketPath = rule.targetSocketPath
    }
}

extension AppModel {
    static let lastSettingsRouteDefaultsKey = "settings.last-route.v1"
    static let lastGlobalSettingsPageDefaultsKey = "settings.last-global-page.v1"

    var settingsPresentation: SettingsPresentationState {
        AppModelSettingsPresentationStorage.state(for: self)
    }

    /// Explicitly requests presenting the Add Server sheet in Settings, whether `servers` is empty or populated.
    func requestAddServerSheet() {
        pendingPeerNodeIDForNewServer = nil
        selectedID = nil
        settingsRoute = .connection
        let presentation = settingsPresentation
        presentation.suppressAutoEditorAfterDelete = false
        presentation.presentAddServer = true
        presentation.addServerRequestRevision &+= 1
    }

    /// Saves the currently viewed Settings pane for restoration on next launch (`settings.md › Desktop`).
    func persistLastSettingsPane() {
        guard !isDemo else { return }
        let routeKey: String
        switch settingsRoute {
        case .connection, .hostPanel:
            routeKey = "connection"
        case .identities:
            routeKey = "identities"
        case .trustedHostKeys:
            routeKey = "trustedHostKeys"
        case .channels:
            routeKey = "channels"
        case .mesh:
            routeKey = "mesh"
        case .global:
            routeKey = "global"
        }
        defaults.set(routeKey, forKey: Self.lastSettingsRouteDefaultsKey)
        if settingsRoute == .global {
            defaults.set(globalSettingsPage.rawValue, forKey: Self.lastGlobalSettingsPageDefaultsKey)
        }
    }

    /// Restores the last viewed Settings pane once per session without clobbering explicit deep links or add-server intent.
    func restoreLastSettingsPaneIfNeeded() {
        guard !isDemo, !settingsPresentation.didRestoreLastPane else { return }
        settingsPresentation.didRestoreLastPane = true
        guard !settingsPresentation.presentAddServer,
              pendingPeerNodeIDForNewServer == nil,
              settingsResourceTarget == nil else {
            return
        }
        let savedRoute = defaults.string(forKey: Self.lastSettingsRouteDefaultsKey)
        let savedGlobalPage = defaults.string(forKey: Self.lastGlobalSettingsPageDefaultsKey)
            .flatMap(GlobalSettingsPage.init(rawValue:))

        if settingsRoute == .connection, selectedID != nil, let savedRoute {
            switch savedRoute {
            case "connection":
                settingsRoute = .connection
            case "identities":
                settingsRoute = .identities
            case "trustedHostKeys":
                settingsRoute = .trustedHostKeys
            case "channels":
                settingsRoute = .channels
            case "mesh":
                settingsRoute = .mesh
            case "global":
                if let savedGlobalPage {
                    globalSettingsPage = savedGlobalPage
                }
                settingsRoute = .global
            default:
                break
            }
        } else if settingsRoute == .global, globalSettingsPage == .panels, let savedGlobalPage {
            globalSettingsPage = savedGlobalPage
        }
    }

    /// Returns `true` only when connection-defining transport/auth/route/tunnel fields changed.
    /// Editing display metadata (`name`, disabled forward rules or labels, panel preferences, or future fields
    /// such as `group` and `notes`) returns `false` so live SSH/SFTP sessions stay alive.
    static func connectionParametersChanged(from previous: ServerDefinition, to updated: ServerDefinition) -> Bool {
        if !previous.matchesConfiguration(updated) {
            return true
        }
        if previous.enginePreference != updated.enginePreference
            || previous.privateKeyBookmarkBase64 != updated.privateKeyBookmarkBase64
            || previous.certificateBookmarkBase64 != updated.certificateBookmarkBase64
            || previous.persistentSessionMode != updated.persistentSessionMode
            || previous.persistentSessionName != updated.persistentSessionName {
            return true
        }
        let previousTunnels = previous.portForwards.filter(\.enabled).map(ActiveTunnelForwardSignature.init)
        let updatedTunnels = updated.portForwards.filter(\.enabled).map(ActiveTunnelForwardSignature.init)
        return previousTunnels != updatedTunnels
    }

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
        // End local reconnect loops before netd invalidates every key for this record.
        for terminal in terminalSessions {
            for pane in terminal.splitContainer.panes where pane.server.id == id {
                pane.stopSinglePane()
            }
        }
        for (key, session) in sftpSessions where key.hostID == id { session.stop() }
        pendingPasswords.discard(for: id)
        pendingPasswordsRevision &+= 1
        connections[id]?.disconnect()
    }

    func disconnect() {
        if let id = selectedID { stop(id) }
    }

    func save(
        server rawServer: ServerDefinition,
        connect: Bool = false,
        password: PasswordSubmission? = nil,
        passphrase: String? = nil,
        reveal: Bool = false,
        openTerminal: Bool = false,
        editor: AirTTYMacEditorBinding? = nil
    ) {
        _ = reveal // Saving a host never resurrects the retired floating edge DockPanel (`strip.visible.v1`).
        guard !isUpdatingServers, !isShuttingDown else { return }
        var server = rawServer
        if (server.isPeerSelfHost || server.usesPeerHostSSH), let peerID = server.peerNodeID, isSelfPeerNodeID(peerID) {
            return
        }
        if (server.isPeerSelfHost || server.usesPeerHostSSH), let peerID = server.peerNodeID {
            clearPeerDismissedFromAutoSync(peerID)
        }
        pendingPeerNodeIDForNewServer = nil
        settingsPresentation.presentAddServer = false
        settingsPresentation.suppressAutoEditorAfterDelete = false
        let previous = states[server.id]?.server
        let connectionChanged = previous.map {
            Self.connectionParametersChanged(from: $0, to: server) || password != nil || passphrase != nil
        } ?? false
        isUpdatingServers = true
        Task {
            guard !isShuttingDown else { password?.discard(); isUpdatingServers = false; return }
            do { try editor?.validate(in: credentialBindingRegistry) } catch {
                password?.discard()
                states[server.id]?.isShuttingDown = false
                credentialMessage = error.localizedDescription
                isUpdatingServers = false
                return
            }
            let changedAuthority = previous.map { !$0.matchesConfiguration(server) } ?? false
            server.credentialRevision = previous?.credentialRevision
            if changedAuthority || passphrase != nil || server.credentialRevision == nil {
                server.credentialRevision = UUID().uuidString.lowercased()
            }
            if changedAuthority {
                pendingPasswords.discard(for: server.id)
                pendingPasswordsRevision &+= 1
            }
            let material = SSHMaterialDraft(store: sshMaterialStorage.interactive, original: materialFields(.server(server.id)),
                                            revision: server.credentialRevision ?? UUID().uuidString.lowercased())
            if !isDemo && (changedAuthority || passphrase != nil) {
                do {
                    if changedAuthority { try material.deleteSavedCredentials(for: .server(server.id)) }
                    if let passphrase { try material.save(passphrase: passphrase, for: .server(server.id)) }
                    try editor?.validate(in: credentialBindingRegistry)
                } catch {
                    credentialMessage = "无法更新服务器凭据：\(cleanLabel(error.localizedDescription))"
                    isUpdatingServers = false
                    password?.discard()
                    return
                }
            }
            server.credentialFields = material.persistedFields
            pendingMaterial.removeValue(forKey: .server(server.id))
            if let password {
                pendingPasswords.set(password, for: server.id)
                pendingPasswordsRevision &+= 1
            }
            if let state = states[server.id] {
                if connectionChanged {
                    // Stop sampling the old host without revoking any existing PTY.
                    state.invalidateConnection()
                    state.updateServer(server)
                    services.resetHost(hostID: server.id, name: server.name)
                } else {
                    state.server = server
                    notifyLowFrequencyStateChanged()
                }
            } else {
                createSession(server)
                services.resetHost(hostID: server.id, name: server.name)
            }
            if let index = servers.firstIndex(where: { $0.id == server.id }) { servers[index] = server }
            else { servers.append(server) }
            selectedID = server.id
            persist()
            material.collectAfterPublication()
            if connectionChanged { await refreshEditedForwards(for: server) }
            isUpdatingServers = false
            meshController.notifyServerStateChanged()
            if connect { start(server.id, reveal: false) }
            if openTerminal { _ = workbenchRouter.ensureWindow(selecting: server.id, focus: true) }
        }
    }

    func delete(server: ServerDefinition) {
        guard !isUpdatingServers, !isShuttingDown else { return }
        if (server.isPeerSelfHost || server.usesPeerHostSSH), let peerID = server.peerNodeID {
            markPeerDismissedFromAutoSync(peerID)
        }
        settingsPresentation.presentAddServer = false
        pendingPasswords.discard(for: server.id)
        pendingPasswordsRevision &+= 1
        isUpdatingServers = true
        Task {
            do {
                try await removeTerminalHost(server.id).value
            } catch {
                credentialMessage = "主机历史未清理，已保留配置。\(error.localizedDescription)"
                isUpdatingServers = false
                return
            }
            credentialBindingRegistry.performServerDeletion(id: server.id) {}
            if let connection = connections[server.id] {
                let result = await connection.prepareCredentialRemoval()
                credentialMessage = result.message
                guard result.success else {
                    states[server.id]?.isShuttingDown = isShuttingDown
                    settingsPresentation.suppressAutoEditorAfterDelete = false
                    isUpdatingServers = false
                    return
                }
            }
            guard await services.removeHost(hostID: server.id) else {
                states[server.id]?.isShuttingDown = isShuttingDown
                credentialMessage = "凭据已清理，但脱敏快照清理失败；已保留服务器，请检查本地目录权限后重试。"
                settingsPresentation.suppressAutoEditorAfterDelete = false
                isUpdatingServers = false
                return
            }
            let removed = SSHMaterialDraft(store: sshMaterialStorage.silent, original: materialFields(.server(server.id)))
            if !isDemo {
                try? removed.deleteSavedCredentials(for: .server(server.id))
                try? removed.deleteSSHPrivateKey(for: server.id)
                try? SecureEnclaveKeyManager.shared.deleteKey(keyURI: ServerDefinition.secureEnclavePrivateKeyPath(for: server.id), credentialStore: removed)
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
            if selectedID == server.id {
                if servers.isEmpty {
                    settingsPresentation.suppressAutoEditorAfterDelete = true
                }
                selectedID = servers.first?.id
            }
            panelPreferences.remove(hostID: server.id)
            panelPreferencesRevision &+= 1
            if !isDemo {
                defaults.removeObject(forKey: "panel.frame.\(server.id).v1")
                defaults.removeObject(forKey: "panel.visible.\(server.id)")
            }
            persist()
            removed.collectAfterPublication()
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
            let result = await connection.prepareCredentialRemoval()
            credentialMessage = result.message
            if result.success && !isDemo {
                try? writeSSHMaterial(for: .server(server.id), interactive: false) {
                    try $0.deleteSavedCredentials(for: .server(server.id))
                }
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

    func serversUsingJumpChannel(_ id: UUID) -> [ServerDefinition] {
        servers.filter { server in
            guard let leafID = server.jumpChannelID else { return false }
            if leafID == id { return true }
            let chain = try? SSHJumpChannel.resolveChain(leafID: leafID, channels: jumpChannels)
            return chain?.contains { $0.id == id } == true
        }
    }

    @discardableResult
    func forgetJumpChannelCredentials(_ channel: SSHJumpChannel) -> Task<Void, Never>? {
        guard !isUpdatingServers, !isShuttingDown else { return nil }
        let original = AirTTYMacEditorBinding(.jump(channel.id), in: credentialBindingRegistry)
        isUpdatingServers = true
        return Task {
            let attached = serversUsingJumpChannel(channel.id)
            for server in attached {
                discardTerminal(for: server.id)
                await connections[server.id]?.shutdown()
            }
            guard !isShuttingDown else { isUpdatingServers = false; return }
            for server in attached { states[server.id]?.isShuttingDown = false }
            do {
                if let connectionService { try await connectionService.evictIdle(serverID: channel.id.uuidString.lowercased()) }
                try original.validate(in: credentialBindingRegistry)
                if !isDemo {
                    try writeSSHMaterial(for: .jump(channel.id), interactive: false) { store in
                        try store.deleteSavedCredentials(for: .jump(channel.id))
                    }
                }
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
                if let connectionService { try await connectionService.evictIdle(serverID: channel.id.uuidString.lowercased()) }
                let removed = SSHMaterialDraft(store: sshMaterialStorage.silent, original: materialFields(.jump(channel.id)))
                try credentialBindingRegistry.performJumpDeletion(id: channel.id) {
                    if !isDemo {
                        try removed.deleteSavedCredentials(for: .jump(channel.id))
                        try removed.deleteJumpPrivateKey(for: channel.id)
                        try SecureEnclaveKeyManager.shared.deleteKey(keyURI: SSHJumpChannel.secureEnclavePrivateKeyPath(for: channel.id), credentialStore: removed)
                    }
                }
                jumpChannels.removeAll { $0.id == channel.id }
                persistJumpChannels()
                removed.collectAfterPublication()
                channelMessage = "通道及其保存的凭据已删除。"
            } catch {
                channelMessage = "无法清理通道凭据，已保留通道，请重试。"
            }
            isUpdatingServers = false
        }
    }
}
