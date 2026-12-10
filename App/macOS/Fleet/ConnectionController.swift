import Foundation
import SSHMonCore
import SSHMonSSHMac

@MainActor
final class ConnectionController {
    private weak var model: HostState?
    private let service: (any ConnectionService)?
    private let onPortForwardStatusesChanged: ((UUID, [SSHPortForwardStatus]) -> Void)?
    private var coordinator: SSHCoordinator?

    init(
        model: HostState,
        service: (any ConnectionService)?,
        onPortForwardStatusesChanged: ((UUID, [SSHPortForwardStatus]) -> Void)? = nil
    ) {
        self.model = model
        self.service = service
        self.onPortForwardStatusesChanged = onPortForwardStatusesChanged
    }

    /// Monitoring uses Mesh `PEER_METRICS` for both zero-SSHD peer-self nodes and `HOST_SSH` peer nodes
    /// (since `HOST_SSH` targets macOS peers whose host metrics come from Mesh rather than Linux `/proc` scripts),
    /// while interactive terminal and SFTP on `HOST_SSH` nodes remain routed over SSH.
    static func usesPeerMetricsMonitoring(for server: ServerDefinition) -> Bool {
        guard server.peerNodeID != nil else { return false }
        if server.isPeerSelfHost { return true }
        return server.usesPeerHostSSH && server.jumpChannelID == nil
    }

    static func monitoringValidationMessage(for server: ServerDefinition) -> String? {
        guard usesPeerMetricsMonitoring(for: server) else {
            return server.validationMessage
        }
        if server.isPeerSelfHost && server.jumpChannelID != nil {
            return "节点直连本机（零 SSHD）模式无需同时指定 SSH 跳板通道。"
        }
        guard let peerID = server.peerNodeID, MeshNodeIDValidator.isValid(peerID) else {
            return "组网节点标识格式无效。"
        }
        guard (5...300).contains(server.connectionTimeoutSeconds) else {
            return "监控超时应为 5–300 秒。"
        }
        return nil
    }

    func connect(automatic: Bool = false, password: PasswordSubmission? = nil) {
        guard let model, !model.connecting, !model.isMonitoring, !model.isShuttingDown, !model.isDemo else { return }
        let server = model.server
        if let validationError = Self.monitoringValidationMessage(for: server) {
            model.diagnostic = validationError
            return
        }
        guard let service else {
            model.connectionMessage = "连接失败"
            model.diagnostic = "连接服务不可用。"
            return
        }
        let peerID = Self.usesPeerMetricsMonitoring(for: server) ? server.peerNodeID : nil
        let coordinator = SSHCoordinator(service: service, detailInitiallyActive: model.isDetailVisible)
        self.coordinator = coordinator
        let useSaved = model.useSavedCredentials
        var configuration = server.sshConfiguration(
            useSavedCredentials: password == nil && useSaved,
            allowsAuthenticationInteraction: !automatic,
            jumpHost: model.jumpHostProvider?()
        )
        configuration.jumpUsesSavedCredentials = useSaved
        if peerID == nil, !configuration.usesSSHConfig,
           let username = configuration.username,
           let submission = password?.takePassword(host: configuration.host, username: username) {
            configuration.passwordOverride = submission.password
        }
        password?.discard()
        let connectionConfiguration = configuration
        let previous = model.connectionTask
        model.beginMonitoring()
        let generation = model.connectionGeneration
        model.connectionTask = Task { [weak self, weak model] in
            await previous?.value
            guard !Task.isCancelled, model?.connectionGeneration == generation else { return }
            do {
                try await coordinator.monitor(
                    configuration: connectionConfiguration,
                    peerNodeID: peerID,
                    interactive: !automatic,
                    onRoute: { [weak model] route in
                        await MainActor.run {
                            guard let model, model.connectionGeneration == generation else { return }
                            model.liveRTTMillis = route.hasKnownRTT ? route.rttMs : nil
                        }
                    },
                    onSnapshot: { [weak self, weak model] snapshot in
                        await MainActor.run {
                            guard let self, let model, model.connectionGeneration == generation else { return }
                            let firstSnapshot = model.connecting
                            model.apply(snapshot)
                            if firstSnapshot, peerID == nil {
                                self.startLegacyPortForwardSync(for: server, configuration: connectionConfiguration)
                            }
                        }
                    }
                )
                guard !Task.isCancelled, let model, model.connectionGeneration == generation else { return }
                model.finishConnection()
                model.connectionMessage = "采集会话已结束"
            } catch {
                guard !Task.isCancelled, let model, model.connectionGeneration == generation else { return }
                Self.showMonitorFailure(error, on: model)
            }
        }
    }

    private static func showMonitorFailure(_ error: any Error, on model: HostState) {
        model.finishConnection()
        let connectionError = error as? AirTTYConnError
        model.hostKeyChanged = connectionError?.code == .hostKeyChanged
        let message = connectionError?.connectionPresentationMessage ?? error.localizedDescription
        model.diagnostic = String(SSHOutputSanitizer.clean(message).prefix(5_000))
        model.connectionMessage = switch connectionError?.code {
        case .authRequired: "需要认证，点击开始监控"
        case .authFailed: "账号或密码认证失败"
        case .hostKeyChanged: "主机密钥变化 · 已暂停"
        case .hostKeyUnknown, .hostKeyRevoked: "服务器身份未获信任"
        case .cancelled: "已取消连接"
        default: "连接失败"
        }
    }

    func disconnect() {
        clearNativePortForwardsIfNeeded(disconnectPool: false)
        model?.invalidateConnection()
        coordinator = nil
    }

    func shutdown() async {
        guard let model else { return }
        model.isShuttingDown = true
        let pending = model.connectionTask
        clearNativePortForwardsIfNeeded(disconnectPool: true)
        model.invalidateConnection()
        coordinator = nil
        await pending?.value
    }

    private func startLegacyPortForwardSync(for server: ServerDefinition, configuration: SSHConnectionConfiguration) {
        guard let model, server.portForwards.contains(where: { $0.enabled && $0.validationMessage == nil }) else { return }
        let useInProcess = SSHInProcessCoreRegistry.shared.isClientSSHAvailable
        let socketPath = server.sshEngineMode == .native ? model.meshControlSocketProvider?() : nil
        var forwardingConfiguration = configuration
        forwardingConfiguration.passwordOverride = nil
        forwardingConfiguration.bypassTUN = server.peerNodeID == nil
            && server.tunBypassPolicy.resolvesToBypass(
                globalEnabled: model.sshBypassTUNProvider?() ?? RuntimeOptions.preferredSSHBypassTUNEnabled()
            )
        forwardingConfiguration.netdURL = useInProcess ? nil : model.netdURLProvider?()
        forwardingConfiguration.meshControlSocket = SSHInProcessCoreRegistry.shared.isAvailable ? nil : socketPath
        syncNativePortForwards(
            serverID: server.id,
            useInProcess: useInProcess,
            socketPath: socketPath,
            configuration: forwardingConfiguration,
            rules: server.portForwards
        )
    }

    private func syncNativePortForwards(
        serverID: UUID,
        useInProcess: Bool,
        socketPath: String?,
        configuration: SSHConnectionConfiguration,
        rules: [SSHPortForwardRule]
    ) {
        let callback = onPortForwardStatusesChanged
        Task {
            let statuses: [SSHPortForwardStatus]?
            if useInProcess, let client = try? InProcessSSHClient.currentClientSSH() {
                statuses = try? await client.syncPortForwards(
                    serverID: serverID.uuidString,
                    configuration: configuration,
                    rules: rules,
                    credentialStore: CredentialsStore(allowInteraction: false),
                    interaction: nil
                )
            } else if let socketPath, !socketPath.isEmpty {
                let client = NativeSSHClient(socketPath: socketPath)
                statuses = try? await client.syncPortForwards(
                    serverID: serverID.uuidString,
                    configuration: configuration,
                    rules: rules,
                    credentialStore: CredentialsStore(allowInteraction: false),
                    interaction: nil
                )
            } else {
                statuses = nil
            }
            if let statuses {
                await MainActor.run {
                    callback?(serverID, statuses)
                }
            }
        }
    }

    private func clearNativePortForwardsIfNeeded(disconnectPool: Bool) {
        guard let model,
              !model.isDemo,
              !(model.server.isPeerSelfHost && model.server.peerNodeID != nil) else { return }
        let useInProcess = SSHInProcessCoreRegistry.shared.isClientSSHAvailable
        guard useInProcess || model.server.sshEngineMode == .native else { return }
        let hadForwards = !model.server.portForwards.isEmpty
        let serverID = model.server.id
        if hadForwards || disconnectPool {
            onPortForwardStatusesChanged?(serverID, [])
        }
        guard disconnectPool || hadForwards else { return }
        if useInProcess, let client = try? InProcessSSHClient.currentClientSSH() {
            Task {
                if disconnectPool {
                    try? await client.disconnect(serverID: serverID.uuidString)
                } else if hadForwards {
                    _ = try? await client.syncPortForwards(serverID: serverID.uuidString, configuration: nil, rules: [])
                }
            }
            return
        }
        let sock = model.meshControlSocketProvider?()
        guard let sock, !sock.isEmpty else { return }
        Task {
            let client = NativeSSHClient(socketPath: sock)
            if disconnectPool {
                try? await client.disconnect(serverID: serverID.uuidString)
            } else if hadForwards {
                _ = try? await client.syncPortForwards(serverID: serverID.uuidString, configuration: nil, rules: [])
            }
        }
    }
    func setDetailActive(_ active: Bool) {
        model?.isDetailVisible = active
        guard let model, let coordinator else { return }
        let generation = model.connectionGeneration
        Task { [weak model] in
            do {
                try await coordinator.setDetailActive(active)
            } catch {
                guard let model, model.connectionGeneration == generation, model.connecting || model.isMonitoring else { return }
                model.diagnostic = SSHOutputSanitizer.clean((error as? AirTTYConnError)?.connectionPresentationMessage ?? error.localizedDescription)
            }
        }
    }
    func resetHostTrust() async -> (success: Bool, message: String) {
        guard let model else { return (false, "连接已移除。") }
        let server = model.server
        let pending = model.connectionTask
        disconnect()
        await pending?.value
        do {
            try await AirTTYHostCredentialMaintenance.shared.resetHostTrust(configuration: server.sshConfiguration(useSavedCredentials: false, jumpHost: model.jumpHostProvider?()))
            model.hostKeyChanged = false
            model.connectionMessage = "旧主机指纹已清除"
            model.diagnostic = "已移除「\(cleanLabel(server.displayName))」的旧 SSH 主机密钥记录。点击「开始监控」或「保存并监控」即可重新核对新主机 SHA256 指纹。"
            return (true, "已清除“\(cleanLabel(server.displayName))”的旧主机指纹，下次连接将提示核对新指纹。")
        } catch {
            return (false, "无法更新本地 known_hosts 文件：\(cleanLabel(error.localizedDescription))")
        }
    }
    func deleteCredentials() async -> (success: Bool, message: String) {
        guard let model else { return (false, "连接已移除。") }
        let server = model.server
        let pending = model.connectionTask
        disconnect()
        await pending?.value
        do {
            try await AirTTYHostCredentialMaintenance.shared.forgetSavedCredentials(configuration: server.sshConfiguration(useSavedCredentials: false, jumpHost: model.jumpHostProvider?()))
            return (true, "已删除“\(cleanLabel(server.displayName))”保存的凭据。")
        } catch { return (false, "无法删除“\(cleanLabel(server.displayName))”的凭据，已保留服务器配置以便重试；请在钥匙串访问中检查权限。") }
    }
}
