import Foundation
import SSHMonCore
import SSHMonSSHMac

@MainActor
final class ConnectionController {
    private weak var model: HostState?
    private let service: (any ConnectionService)?
    private let portForwards: AirTTYPortForwardStore
    private let credentialBindingRegistry: AirTTYCredentialBindingRegistry?
    /// Saved-credential store read only by the leader of a new authentication (`nil` = the macOS Keychain store).
    private let credentialStore: (any CredentialsStoring)?
    private var coordinator: SSHCoordinator?

    init(
        model: HostState,
        service: (any ConnectionService)?,
        portForwards: AirTTYPortForwardStore = AirTTYPortForwardStore(),
        credentialBindingRegistry: AirTTYCredentialBindingRegistry? = nil,
        credentialStore: (any CredentialsStoring)? = nil
    ) {
        self.model = model
        self.service = service
        self.portForwards = portForwards
        self.credentialBindingRegistry = credentialBindingRegistry
        self.credentialStore = credentialStore
    }

    /// HOST_SSH keeps its SSH declaration. Only netd can decide to offload an automatic request.
    static func usesPeerMetricsMonitoring(for server: ServerDefinition) -> Bool {
        server.peerNodeID != nil && server.isPeerSelfHost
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
        let coordinator = SSHCoordinator(service: service, detailInitiallyActive: model.isDetailVisible, defaults: model.defaults)
        self.coordinator = coordinator
        let useSaved = model.useSavedCredentials
        var configuration = server.sshConfiguration(
            useSavedCredentials: password == nil && useSaved,
            allowsAuthenticationInteraction: !automatic,
            jumpHost: model.jumpHostProvider?()
        )
        configuration.jumpUsesSavedCredentials = useSaved
        // Long-lived monitoring tasks must NEVER hold raw secret overrides; single-use manual overrides
        // live strictly in the one-time credential source and are cleared immediately upon initial dial.
        let sanitizedConfiguration = configuration.strippingSecretOverrides()
        let manualOverride: AirTTYEndpointCredentials?
        var rememberedPassword: (password: String, reference: AirTTYCredentialRef)?
        if peerID == nil,
           let submission = password?.takePassword(
               host: configuration.host, username: configuration.username ?? server.passwordSubmissionUser
           ) {
            manualOverride = AirTTYEndpointCredentials(password: submission.password).normalizedForWire
            if submission.remember, let reference = configuration.credentialRef {
                rememberedPassword = (submission.password, reference)
            }
        } else {
            manualOverride = nil
        }
        password?.discard()
        let monitorTarget: AirTTYConnectionTarget
        do {
            monitorTarget = try sanitizedConfiguration.connectionTarget(peerNodeID: peerID, credentialStore: credentialStore)
        } catch {
            model.diagnostic = error.localizedDescription
            return
        }
        let registry = credentialBindingRegistry ?? AirTTYConnectionPresentation.shared.bindingRegistry
        let store = credentialStore
        let original = registry.map { AirTTYMacEditorBinding(.server(server.id), in: $0) }
        let previous = model.connectionTask
        model.beginMonitoring()
        let generation = model.connectionGeneration
        // Finish the short-lived preparation separately. The stream must not
        // capture the submission or a password string for its entire lifetime.
        let preparation = Task { @MainActor [rememberedPassword] in
            try original?.validate(in: registry)
            let prepared = try await sanitizedConfiguration.preparedCredentials(
                target: monitorTarget, registry: registry, service: service, peerNodeID: peerID,
                credentialStore: store, oneTimeTargetOverride: manualOverride
            )
            let confirmation = AirTTYPasswordSaveTransaction(
                password: rememberedPassword?.password, reference: rememberedPassword?.reference, target: monitorTarget,
                jumpHop: nil, snapshot: prepared.originalSnapshot
            ).map(Self.startOneTimePasswordConfirmation)
            return (prepared.target, prepared.source, confirmation)
        }
        model.connectionTask = Task { [weak self, weak model] in
            let source: AirTTYPromptPresenter.Source = automatic ? .background : .foreground
            do {
                let (monitorTarget, preparedSource, confirmation) = try await withTaskCancellationHandler {
                    try await preparation.value
                } onCancel: { preparation.cancel() }
                defer { confirmation?.finish(nil) }
                await previous?.value
                guard !Task.isCancelled, model?.connectionGeneration == generation else { return }
                let monitorCredentialSource = peerID == nil ? preparedSource : nil
                let context = AirTTYConnectionRequestContext(source: source, owner: server.id, confirmation: confirmation)
                try await coordinator.monitor(
                    target: monitorTarget,
                    interactive: !automatic,
                    credentialSource: monitorCredentialSource,
                    requestContext: context,
                    onOpen: { [weak self, weak model] in
                        await MainActor.run {
                            guard let self, let model, model.connectionGeneration == generation,
                                  peerID == nil || server.isPeerSelfHost,
                                  model.server.matchesConfiguration(server),
                                  monitorCredentialSource?.isCurrent(for: monitorTarget) != false else { return }
                            let rules = self.portForwards.rules(for: server)
                            guard rules.contains(where: \.enabled) else { return }
                            _ = self.portForwards.sync(
                                service: service, serverID: server.id, target: monitorTarget, rules: rules,
                                interactive: true, credentialSource: monitorCredentialSource, mayAuthenticate: false,
                                requestContext: .init(source: .background)
                            )
                        }
                    },
                    onSessionState: { [weak self, weak model] _ in
                        guard let self, let model, await model.connectionGeneration == generation else { return }
                        await self.portForwards.refresh(service: service, for: server.id)
                    },
                    onSessionSnapshot: { [weak model] session in
                        await MainActor.run {
                            guard let model, model.connectionGeneration == generation else { return }
                            model.monitorSession = session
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
                Self.showMonitorFailure(error, on: model, source: source)
            }
        }
    }

    private static func startOneTimePasswordConfirmation(
        _ transaction: AirTTYPasswordSaveTransaction
    ) -> AirTTYAuthorizationConfirmation {
        let confirmation = AirTTYAuthorizationConfirmation()
        Task { @MainActor in
            let outcome = await confirmation.result()
            AirTTYConnectionPresentation.shared.resolvePasswordSave(
                transaction, outcome?.passwordAccepted == true ? .confirmed : .discard
            )
        }
        return confirmation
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
        case .authRequired: connectionError?.authRequiredReason == .transportUnavailable ? "连接恢复中" : "等待授权，点击开始监控"
        case .authFailed: "账号或密码认证失败"
        case .hostKeyChanged: "主机密钥变化 · 已暂停"
        case .hostKeyUnknown, .hostKeyRevoked: "服务器身份未获信任"
        case .cancelled: "已取消连接"
        default: "连接失败"
        }
    }

    @discardableResult
    func disconnect(evict: Bool = true) -> Task<[AirTTYForwardStatus], Error>? {
        guard let model else { return nil }
        model.invalidateConnection()
        coordinator = nil
        guard let service else { return nil }
        let id = model.server.id
        return portForwards.disconnect(service: service, serverID: id, evict: evict)
    }

    func shutdown(evict: Bool = true) async {
        guard let model else { return }
        model.isShuttingDown = true
        let pending = model.connectionTask
        let clearing = disconnect(evict: evict)
        await pending?.value
        _ = await clearing?.result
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
    func prepareCredentialRemoval() async -> (success: Bool, message: String) {
        guard let model else { return (false, "连接已移除。") }
        let server = model.server
        let registry = credentialBindingRegistry ?? AirTTYConnectionPresentation.shared.bindingRegistry
        let original = registry.map { AirTTYMacEditorBinding(.server(server.id), in: $0) }
        let pending = model.connectionTask
        let clearing = disconnect()
        await pending?.value
        do {
            _ = try await clearing?.value
            if !model.isDemo {
                try original?.validate(in: registry)
            }
            return (true, "已删除“\(cleanLabel(server.displayName))”保存的凭据。")
        } catch { return (false, "无法删除“\(cleanLabel(server.displayName))”的凭据，已保留服务器配置以便重试；请在钥匙串访问中检查权限。") }
    }
}
