import Foundation
import SSHMonCore
import SSHMonSSHMac

@MainActor
final class ConnectionController {
    private weak var model: HostState?
    private let service: (any ConnectionService)?
    private let portForwards: AirTTYPortForwardStore
    private var coordinator: SSHCoordinator?

    init(
        model: HostState,
        service: (any ConnectionService)?,
        portForwards: AirTTYPortForwardStore = AirTTYPortForwardStore()
    ) {
        self.model = model
        self.service = service
        self.portForwards = portForwards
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
        let passwordToRemember: String?
        if peerID == nil, !configuration.usesSSHConfig,
           let username = configuration.username,
           let submission = password?.takePassword(host: configuration.host, username: username) {
            configuration.passwordOverride = submission.password
            passwordToRemember = submission.remember ? submission.password : nil
        } else {
            passwordToRemember = nil
        }
        password?.discard()
        let connectionConfiguration = configuration
        let context = AirTTYConnectionRequestContext(source: automatic ? .background : .foreground, owner: server.id)
        let previous = model.connectionTask
        model.beginMonitoring()
        let generation = model.connectionGeneration
        model.connectionTask = Task { [weak self, weak model] in
            await previous?.value
            guard !Task.isCancelled, model?.connectionGeneration == generation else { return }
            let passwordStates = passwordToRemember.map { _ in AsyncStream<AirTTYSessionState>.makeStream() }
            if let passwordToRemember, let passwordStates, let reference = connectionConfiguration.credentialRef {
                Task {
                    for await state in passwordStates.stream {
                        let outcome = AirTTYPromptPresenter.passwordConfirmation(in: state)
                        guard outcome != .waiting else { continue }
                        if outcome == .confirmed {
                            AirTTYConnectionPresentation.shared.saveConfirmedPassword(passwordToRemember, for: reference)
                        }
                        return
                    }
                }
            }
            defer { passwordStates?.continuation.finish() }
            do {
                try await coordinator.monitor(
                    configuration: connectionConfiguration,
                    peerNodeID: peerID,
                    interactive: true,
                    requestContext: context,
                    onOpen: { [weak self, weak model] target in
                        await MainActor.run {
                            guard let self, let model, model.connectionGeneration == generation,
                                  peerID == nil || server.isPeerSelfHost else { return }
                            let rules = self.portForwards.rules(for: server)
                            guard rules.contains(where: \.enabled) else { return }
                            _ = self.portForwards.sync(
                                service: service, serverID: server.id, target: target, rules: rules,
                                interactive: true, requestContext: .init(source: .background)
                            )
                        }
                    },
                    onSessionState: { [weak self, weak model] state in
                        guard let self, let model, await model.connectionGeneration == generation else { return }
                        passwordStates?.continuation.yield(state)
                        await self.portForwards.refresh(service: service, for: server.id)
                    },
                    onRoute: { [weak model] route in
                        await MainActor.run {
                            guard let model, model.connectionGeneration == generation else { return }
                            model.liveRTTMillis = route.hasKnownRTT ? route.rttMs : nil
                        }
                    },
                    onSnapshot: { [weak model] snapshot in
                        await MainActor.run {
                            guard let model, model.connectionGeneration == generation else { return }
                            model.apply(snapshot)
                        }
                    }
                )
                guard !Task.isCancelled, let model, model.connectionGeneration == generation else { return }
                model.finishConnection()
                model.connectionMessage = "采集会话已结束"
            } catch {
                guard !Task.isCancelled, let model, model.connectionGeneration == generation else { return }
                Self.showMonitorFailure(error, on: model, source: context.source)
            }
        }
    }

    private static func showMonitorFailure(
        _ error: any Error, on model: HostState, source: AirTTYPromptPresenter.Source
    ) {
        model.finishConnection()
        let ended = (error as? AirTTYMonitorStreamRunner.AccessEnded)?.denial
        model.streamDenial = ended
        let connectionError = ended ?? error as? AirTTYConnError
        if ended == nil, source == .foreground, let connectionError {
            AirTTYConnectionPresentation.shared.reportOpenFailure(
                connectionError, host: model.server.displayName, username: model.server.username, owner: model.server.id
            )
        }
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

    @discardableResult
    func disconnect() -> Task<[AirTTYForwardStatus], Error>? {
        guard let model else { return nil }
        model.invalidateConnection()
        coordinator = nil
        guard let service else { return nil }
        let id = model.server.id
        portForwards.discardEphemeral(serverID: id)
        return portForwards.sync(
            service: service, serverID: id, target: nil, rules: [],
            interactive: true, requestContext: .init(source: .background)
        )
    }

    func shutdown() async {
        guard let model else { return }
        model.isShuttingDown = true
        let pending = model.connectionTask
        let clearing = disconnect()
        await pending?.value
        _ = await clearing?.result
        await evictIdle()
    }

    private func evictIdle() async {
        guard let model, let service else { return }
        do {
            try await service.evictIdle(serverID: model.server.id.uuidString)
        } catch {
            model.diagnostic = SSHOutputSanitizer.clean(error.localizedDescription)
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
    func resetHostTrust(target: AirTTYTarget) async -> (success: Bool, message: String) {
        guard let model else { return (false, "连接已移除。") }
        let server = model.server
        let pending = model.connectionTask
        let clearing = disconnect()
        await pending?.value
        do {
            _ = try await clearing?.value
            guard let service else {
                throw AirTTYConnError(code: .daemonUnavailable, message: "连接服务不可用。")
            }
            try await service.trust.reset(target: target)
            model.hostKeyChanged = false
            model.connectionMessage = "旧主机指纹已清除"
            model.diagnostic = "已移除「\(cleanLabel(server.displayName))」的旧 SSH 主机密钥记录。点击「开始监控」或「保存并监控」即可重新核对新主机 SHA256 指纹。"
            return (true, "已清除“\(cleanLabel(server.displayName))”的旧主机指纹，下次连接将提示核对新指纹。")
        } catch {
            return (false, "无法重置主机指纹：\(cleanLabel(error.localizedDescription))")
        }
    }
    func deleteCredentials() async -> (success: Bool, message: String) {
        guard let model else { return (false, "连接已移除。") }
        let server = model.server
        let pending = model.connectionTask
        let clearing = disconnect()
        await pending?.value
        _ = await clearing?.result
        do {
            if !model.isDemo {
                try CredentialsStore(allowInteraction: false).deleteSavedSSHCredentials(
                    for: server.sshConfiguration(useSavedCredentials: false, jumpHost: model.jumpHostProvider?())
                )
            }
            await evictIdle()
            return (true, "已删除“\(cleanLabel(server.displayName))”保存的凭据。")
        } catch { return (false, "无法删除“\(cleanLabel(server.displayName))”的凭据，已保留服务器配置以便重试；请在钥匙串访问中检查权限。") }
    }
}
