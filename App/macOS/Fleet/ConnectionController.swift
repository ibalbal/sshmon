import Foundation
import SSHMonCore
import SSHMonSSHMac

@MainActor
final class ConnectionController {
    private weak var model: HostState?
    private let presenter: AuthenticationPresenter
    private let onPortForwardStatusesChanged: ((UUID, [SSHPortForwardStatus]) -> Void)?
    private var coordinator: SSHCoordinator?
    private var retryTask: Task<Void, Never>?
    private var retryToken = UUID()
    private var retry = ReconnectPolicy()
    private var activeNativeControlSocket: String?
    private var activeUsesInProcess = false
    private var didSyncPortForwardsForAttempt = false

    init(
        model: HostState,
        presenter: AuthenticationPresenter,
        onPortForwardStatusesChanged: ((UUID, [SSHPortForwardStatus]) -> Void)? = nil
    ) {
        self.model = model
        self.presenter = presenter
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
        retryToken = UUID(); retryTask?.cancel(); retryTask = nil
        model.isWaitingToRetry = false
        retry.startManually(); runAttempt(automatic: automatic, password: password)
    }
    private func runAttempt(automatic: Bool, password: PasswordSubmission? = nil) {
        guard let model, retry.desired, !retry.suspended, !model.isShuttingDown, !model.connecting, !model.isMonitoring else { return }
        let server = model.server
        if let validationError = Self.monitoringValidationMessage(for: server) {
            model.diagnostic = validationError; retry.stopManually(); return
        }
        let usesPeerMetrics = Self.usesPeerMetricsMonitoring(for: server)
        let usesNativeEngine: Bool
        #if SSHMON_MAS
        usesNativeEngine = !usesPeerMetrics
        #else
        usesNativeEngine = !usesPeerMetrics && server.sshEngineMode == .native
        #endif
        let preferInProcess: Bool
        #if SSHMON_MAS
        preferInProcess = true
        #else
        preferInProcess = usesPeerMetrics || usesNativeEngine
        #endif
        let helper: URL
        if usesPeerMetrics || usesNativeEngine || preferInProcess {
            helper = SSHAppSupport.helperURL() ?? Bundle.main.bundleURL
        } else {
            guard let askpass = SSHAppSupport.helperURL() else { model.diagnostic = "请使用完整 App 包运行。"; retry.stopManually(); return }
            helper = askpass
        }
        didSyncPortForwardsForAttempt = false
        activeUsesInProcess = false
        let coordinator = SSHCoordinator(helperURL: helper, credentialStore: CredentialsStore(allowInteraction: !automatic))
        self.coordinator = coordinator
        let useSaved = model.useSavedCredentials
        let jumpHost = model.jumpHostProvider?()
        let previousDiagnostic = automatic ? model.diagnostic : ""
        model.beginMonitoring()
        if automatic { model.diagnostic = previousDiagnostic }
        let generation = model.connectionGeneration
        let initialDetailVisible = model.isDetailVisible
        let handshakeScope = server.jumpChannelID.map { "jump:\($0.uuidString)" }
            ?? server.peerNodeID.map { "peer:\($0)" }
            ?? "direct:\(server.host.lowercased())"
        let presenter = presenter
        let (updates, mailbox) = AsyncStream<LinuxMetricsSnapshot>.makeStream(bufferingPolicy: .bufferingNewest(8))
        let previous = model.connectionTask
        model.connectionTask = Task { [weak self, weak model] in
            defer { password?.discard() }
            // A rapid suspend/wake cannot leave two sessions alive for one host.
            await previous?.value
            guard !Task.isCancelled, model?.connectionGeneration == generation else { mailbox.finish(); return }
            let consumer = Task { @MainActor [weak self, weak model] in
                var stableSince: Date?
                var lastBasicAt: Date?
                for await snapshot in updates {
                    guard !Task.isCancelled, let model, model.connectionGeneration == generation else { break }
                    password?.discard()
                    model.apply(snapshot)
                    // A single frame followed by disconnect must not reset the retry budget.
                    if let sampledAt = snapshot.modules["cpu"]?.sampledAt ?? snapshot.modules["memory"]?.sampledAt {
                        if stableSince == nil || lastBasicAt.map({ sampledAt.timeIntervalSince($0) > 6 }) == true { stableSince = sampledAt }
                        if let stableSince, sampledAt.timeIntervalSince(stableSince) >= 30 { self?.retry.stableConnection() }
                        lastBasicAt = sampledAt
                    }
                }
            }
            defer { mailbox.finish(); consumer.cancel() }
            do {
                var resolvedNetdURL: URL?
                var resolvedControlSocket: String?
                var runInProcess = false
                if preferInProcess {
                    if usesPeerMetrics {
                        if !SSHInProcessCoreRegistry.shared.isAvailable {
                            _ = await (model?.ensureMeshDaemonReady?() ?? true)
                        }
                        runInProcess = SSHInProcessCoreRegistry.shared.isAvailable
                    } else {
                        #if !SSHMON_MAS
                        _ = MacInProcessCoreBridge.bootstrapDirectClientSSHIfNeeded()
                        #else
                        if !SSHInProcessCoreRegistry.shared.isAvailable {
                            _ = await (model?.ensureMeshDaemonReady?() ?? true)
                        }
                        #endif
                        runInProcess = SSHInProcessCoreRegistry.shared.isClientSSHAvailable
                    }
                    #if SSHMON_MAS
                    guard runInProcess else {
                        throw InProcessSSHError.backendUnavailable
                    }
                    #endif
                }
                let needsExternalMeshDaemon = (!runInProcess && (server.peerNodeID != nil || usesNativeEngine))
                    || (runInProcess && !SSHInProcessCoreRegistry.shared.isAvailable && server.peerNodeID != nil)
                if needsExternalMeshDaemon {
                    let daemonReady = await (model?.ensureMeshDaemonReady?() ?? true)
                    resolvedNetdURL = model?.netdURLProvider?() ?? SSHAppSupport.netdURL()
                    resolvedControlSocket = model?.meshControlSocketProvider?()
                    guard daemonReady, let netd = resolvedNetdURL, FileManager.default.isExecutableFile(atPath: netd.path),
                          let sock = resolvedControlSocket, !sock.isEmpty else {
                        let reason = (!runInProcess && usesNativeEngine && server.peerNodeID == nil)
                            ? "内建原生 SSH 引擎守护进程（sshmon-netd）尚未就绪。"
                            : "本地组网守护进程（sshmon-netd）尚未就绪。"
                        throw SSHError.localPreparationFailed(reason)
                    }
                }
                self?.activeUsesInProcess = runInProcess
                self?.activeNativeControlSocket = (!runInProcess && usesNativeEngine) ? resolvedControlSocket : nil
                let releaseHandshake = try await SSHHandshakeLimiter.shared.acquire(scope: handshakeScope)
                defer { releaseHandshake() }
                let result: SSHCommandResult
                if runInProcess, usesPeerMetrics, let peerNodeID = server.peerNodeID {
                    result = try await coordinator.monitorPeerSelfInProcess(
                        peerNodeID: peerNodeID,
                        timeoutSeconds: server.connectionTimeoutSeconds,
                        onFirstFrame: { releaseHandshake() },
                        onSnapshot: { mailbox.yield($0) }
                    )
                } else if usesPeerMetrics, let peerNodeID = server.peerNodeID, let netdURL = resolvedNetdURL, let controlSocket = resolvedControlSocket {
                    result = try await coordinator.monitorPeerSelf(
                        netdURL: netdURL,
                        controlSocket: controlSocket,
                        peerNodeID: peerNodeID,
                        timeoutSeconds: server.connectionTimeoutSeconds,
                        onFirstFrame: { releaseHandshake() },
                        onSnapshot: { mailbox.yield($0) }
                    )
                } else {
                    var directBypassTUN = false
                    if usesNativeEngine || runInProcess {
                        directBypassTUN = server.peerNodeID == nil
                            && server.tunBypassPolicy.resolvesToBypass(
                                globalEnabled: model?.sshBypassTUNProvider?() ?? RuntimeOptions.preferredSSHBypassTUNEnabled()
                            )
                    } else if let candidateNetd = await SSHAppSupport.directBypassNetdURL(
                        for: server, globalEnabled: model?.sshBypassTUNProvider?() ?? RuntimeOptions.preferredSSHBypassTUNEnabled(),
                        netdProvider: { model?.netdURLProvider?() }) {
                        resolvedNetdURL = candidateNetd
                        directBypassTUN = true
                    }
                    var configuration = server.sshConfiguration(
                        useSavedCredentials: password == nil && useSaved,
                        allowsAuthenticationInteraction: !automatic,
                        jumpHost: jumpHost,
                        netdURL: runInProcess ? nil : resolvedNetdURL,
                        meshControlSocket: (runInProcess && SSHInProcessCoreRegistry.shared.isAvailable) ? nil : resolvedControlSocket,
                        bypassTUN: directBypassTUN
                    )
                    if runInProcess {
                        configuration.engineMode = .native
                    }
                    configuration.jumpUsesSavedCredentials = useSaved
                    let enabledValidForwards = server.portForwards.filter { $0.enabled && $0.validationMessage == nil }
                    let forwardSyncSocket = (!runInProcess && usesNativeEngine) ? resolvedControlSocket : nil
                    let forwardSyncInProcess = runInProcess
                    let forwardSyncConfig = configuration
                    result = try await coordinator.monitor(configuration: configuration,
                        detailInitiallyActive: initialDetailVisible,
                        onFirstFrame: { [weak self] in
                            releaseHandshake()
                            guard (forwardSyncInProcess || usesNativeEngine), !enabledValidForwards.isEmpty else { return }
                            Task { @MainActor [weak self] in
                                guard let self, !self.didSyncPortForwardsForAttempt,
                                      let currentModel = self.model, currentModel.connectionGeneration == generation else { return }
                                self.didSyncPortForwardsForAttempt = true
                                self.syncNativePortForwards(
                                    serverID: server.id,
                                    useInProcess: forwardSyncInProcess,
                                    socketPath: forwardSyncSocket,
                                    configuration: forwardSyncConfig,
                                    rules: server.portForwards
                                )
                            }
                        },
                        onSnapshot: { mailbox.yield($0) }, interaction: { request in
                            // Background reconnect can use already approved Keychain/agent
                            // credentials, but never repeatedly opens authentication windows.
                            if automatic { return .requireUserInteraction }
                            if let response = password?.response(for: request) { return response }
                            return await presenter.respond(to: request, hostID: server.id)
                        })
                }
                mailbox.finish(); await consumer.value
                guard !Task.isCancelled, let self, let model, model.connectionGeneration == generation else { return }
                model.finishConnection()
                model.diagnostic = SSHOutputSanitizer.clean(result.standardError)
                model.connectionMessage = "采集会话已结束"
                self.scheduleRetry(error: .connectionFailed, generation: generation)
            } catch {
                mailbox.finish(); await consumer.value
                guard let self, let model, model.connectionGeneration == generation else { return }
                model.finishConnection()
                model.diagnostic = Task.isCancelled ? "" : String(SSHOutputSanitizer.clean(error.localizedDescription).prefix(5_000))
                let sshError = (error as? SSHConnectionFailure)?.reason ?? (error as? SSHError) ?? SSHError.localPreparationFailure(error)
                if model.hostKeyChanged != (sshError == .hostKeyChanged) {
                    model.hostKeyChanged = (sshError == .hostKeyChanged)
                }
                model.connectionMessage = Task.isCancelled ? "已断开" : "连接失败"
                if !Task.isCancelled {
                    switch sshError {
                    case .authenticationFailed: model.connectionMessage = "账号或密码认证失败"
                    case .hostKeyChanged: model.connectionMessage = "主机密钥变化 · 已暂停"
                    case .hostTrustFailed: model.connectionMessage = "服务器身份未获信任"
                    case .invalidMetrics: model.connectionMessage = "采集数据无效"
                    case .ipcFailure, .ipcPermissionDenied, .helperUnavailable: model.connectionMessage = "本地认证通道异常"
                    case .cancelled: model.connectionMessage = "已取消连接"
                    case .localStorageFull: model.connectionMessage = "Mac 磁盘空间不足"
                    case .localPreparationFailed: model.connectionMessage = "本地连接准备失败"
                    case .authenticationRequired: model.connectionMessage = "需要认证，点击开始监控"
                    case .firstSampleTimedOut: model.connectionMessage = "等待首帧指标超时"
                    case .sampleStreamTimedOut: model.connectionMessage = "监控数据中断"
                    default:
                        if let failure = error as? SSHConnectionFailure { model.connectionMessage = failure.stage.rawValue + "失败" }
                    }
                }
                if automatic {
                    switch sshError {
                    case .authenticationRequired:
                        model.connectionMessage = "需要认证，点击开始监控"
                        if !previousDiagnostic.isEmpty {
                            model.diagnostic = "自动重连需要认证。上次连接诊断：\n" + previousDiagnostic
                        }
                    case .hostKeyChanged: model.connectionMessage = "主机密钥变化 · 已暂停"
                    default: break
                    }
                }
                if !Task.isCancelled { self.scheduleRetry(error: sshError, generation: generation) }
            }
        }
    }
    private func scheduleRetry(error: SSHError, generation: UUID) {
        guard let model, let delay = retry.nextDelay(for: error) else {
            model?.isWaitingToRetry = false
            return
        }
        let roundedSeconds = max(1, Int(delay.rounded()))
        model.isWaitingToRetry = true
        model.connectionMessage = retry.v2Enabled
            ? "下次重试 \(roundedSeconds) 秒 · 立即重试"
            : "\(roundedSeconds) 秒后重连（\(retry.attempts)/5）"
        retryTask?.cancel()
        let token = UUID()
        retryToken = token
        retryTask = Task { [weak self, weak model] in
            defer {
                if let self, self.retryToken == token {
                    self.retryTask = nil
                }
            }
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, self.retryToken == token,
                  let model, model.connectionGeneration == generation else { return }
            model.isWaitingToRetry = false
            self.runAttempt(automatic: true)
        }
    }
    func disconnect() {
        disconnectInternal(disconnectPool: false)
    }

    private func disconnectInternal(disconnectPool: Bool) {
        retry.stopManually(); retryToken = UUID(); retryTask?.cancel(); retryTask = nil
        model?.isWaitingToRetry = false
        clearNativePortForwardsIfNeeded(disconnectPool: disconnectPool)
        cancelOwnedSession()
    }
    func suspend() {
        retry.suspend(); retryToken = UUID(); retryTask?.cancel(); retryTask = nil
        model?.isWaitingToRetry = false
        cancelOwnedSession()
        if retry.desired { model?.connectionMessage = "已暂停 · 等待网络或唤醒" }
    }
    func resume() {
        guard let settleDelay = retry.resumeAfterNetworkOrWake(),
              let model, !model.isShuttingDown else { return }
        retryToken = UUID()
        retryTask?.cancel()
        if settleDelay <= 0 {
            model.isWaitingToRetry = false
            runAttempt(automatic: true)
            return
        }
        model.isWaitingToRetry = true
        model.connectionMessage = "网络已恢复 · 即将重连"
        let generation = model.connectionGeneration
        let token = UUID()
        retryToken = token
        retryTask = Task { [weak self, weak model] in
            defer {
                if let self, self.retryToken == token {
                    self.retryTask = nil
                }
            }
            try? await Task.sleep(for: .seconds(settleDelay))
            guard !Task.isCancelled, let self, self.retryToken == token,
                  let model, model.connectionGeneration == generation, !model.isShuttingDown else { return }
            model.isWaitingToRetry = false
            self.runAttempt(automatic: true)
        }
    }
    func handleNetworkRouteChange() {
        guard retry.desired, !retry.suspended, retryTask != nil,
              let model, !model.isShuttingDown, !model.connecting, !model.isMonitoring else { return }
        resume()
    }
    private func cancelOwnedSession() {
        guard let model else { return }
        model.invalidateConnection()
        presenter.cancel(hostID: model.server.id)
        if let coordinator { Task { await coordinator.cancel() } }
    }
    func shutdown() async {
        guard let model else { return }
        model.isShuttingDown = true
        let pending = model.connectionTask
        disconnectInternal(disconnectPool: true)
        if let coordinator { await coordinator.cancel() }
        await pending?.value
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
        let useInProcess = activeUsesInProcess || SSHInProcessCoreRegistry.shared.isClientSSHAvailable
        guard useInProcess || model.server.sshEngineMode == .native else { return }
        let hadForwards = didSyncPortForwardsForAttempt || !model.server.portForwards.isEmpty
        didSyncPortForwardsForAttempt = false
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
        let sock = activeNativeControlSocket ?? model.meshControlSocketProvider?()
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
        if let coordinator { Task { await coordinator.setDetailActive(active) } }
    }
    func resetHostTrust() async -> (success: Bool, message: String) {
        guard let model else { return (false, "连接已移除。") }
        let server = model.server
        let pending = model.connectionTask
        disconnect()
        if let coordinator { await coordinator.cancel() }
        await pending?.value
        let store = SSHCoordinator(helperURL: SSHAppSupport.helperURL() ?? Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/SSHMonAskpass"))
        do {
            try await store.resetHostTrust(configuration: server.sshConfiguration(useSavedCredentials: false, jumpHost: model.jumpHostProvider?()))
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
        if let coordinator { await coordinator.cancel() }
        await pending?.value
        let store = SSHCoordinator(helperURL: SSHAppSupport.helperURL() ?? Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/SSHMonAskpass"))
        do {
            try await store.forgetSavedCredentials(configuration: server.sshConfiguration(useSavedCredentials: false, jumpHost: model.jumpHostProvider?()))
            return (true, "已删除“\(cleanLabel(server.displayName))”保存的凭据。")
        } catch { return (false, "无法删除“\(cleanLabel(server.displayName))”的凭据，已保留服务器配置以便重试；请在钥匙串访问中检查权限。") }
    }
}
