#if os(macOS)
import Foundation
import SSHMonCore

public final class InProcessSSHMonitorRunner: SSHCancelable, @unchecked Sendable {
    private enum Mode: Sendable {
        case ssh(SSHConnectionConfiguration)
        case peerSelf(peerNodeID: String, timeoutSeconds: Int)
    }

    private let mode: Mode
    private let backend: any SSHInProcessCoreBackend
    private let credentialStore: (any CredentialsStoring)?
    private let promptBridge: InProcessSSHClient.PromptBridge?
    private let interaction: SSHInteraction?
    private let onFirstFrame: (@Sendable () -> Void)?
    private let onSnapshot: @Sendable (LinuxMetricsSnapshot) -> Void

    private let lock = NSLock()
    private var collectorHandle: Int64 = 0
    private var stopReason: SSHError?
    private var detailActive: Bool
    private var processor = LinuxMetricsProcessor()
    private var hasBasic = false
    private var firedFirstFrame = false
    private var keychainWarning = false
    private var lastBasic = Date()
    private var stage: SSHConnectionStage
    private var handledInlinePrompts: Set<String> = []
    private var lastDiagnostic = ""

    public init(
        configuration: SSHConnectionConfiguration,
        backend: (any SSHInProcessCoreBackend)? = nil,
        credentialStore: any CredentialsStoring = CredentialsStore(),
        detailInitiallyActive: Bool = true,
        onFirstFrame: (@Sendable () -> Void)? = nil,
        onSnapshot: @escaping @Sendable (LinuxMetricsSnapshot) -> Void,
        interaction: @escaping SSHInteraction
    ) throws {
        try SSHArguments.validate(configuration)
        guard let resolved = backend ?? SSHInProcessCoreRegistry.shared.effectiveSSHBackend else {
            throw SSHError.localPreparationFailed("内建进程内 SSH 引擎尚未就绪。")
        }
        self.mode = .ssh(configuration)
        self.backend = resolved
        self.credentialStore = credentialStore
        self.detailActive = detailInitiallyActive
        self.onFirstFrame = onFirstFrame
        self.onSnapshot = onSnapshot
        self.interaction = interaction
        self.stage = .authentication
        let bridge = InProcessSSHClient.PromptBridge(
            client: InProcessSSHClient(backend: resolved),
            configuration: configuration,
            credentialStore: credentialStore,
            interaction: interaction,
            persistImmediately: false
        )
        self.promptBridge = bridge
        bridge.setCancelHandler { [weak self] in self?.cancel(reason: $0) }
    }

    public init(
        peerNodeID: String,
        timeoutSeconds: Int = 30,
        backend: (any SSHInProcessCoreBackend)? = nil,
        onFirstFrame: (@Sendable () -> Void)? = nil,
        onSnapshot: @escaping @Sendable (LinuxMetricsSnapshot) -> Void
    ) throws {
        guard MeshNodeIDValidator.isValid(peerNodeID) else {
            throw SSHError.invalidConfiguration("组网对端节点标识无效。")
        }
        guard (5...300).contains(timeoutSeconds) else {
            throw SSHError.invalidConfiguration("监控超时应为 5–300 秒。")
        }
        guard let resolved = backend ?? SSHInProcessCoreRegistry.shared.backend else {
            throw SSHError.localPreparationFailed("内建进程内组网引擎尚未就绪。")
        }
        self.mode = .peerSelf(peerNodeID: peerNodeID, timeoutSeconds: timeoutSeconds)
        self.backend = resolved
        self.credentialStore = nil
        self.promptBridge = nil
        self.interaction = nil
        self.detailActive = true
        self.onFirstFrame = onFirstFrame
        self.onSnapshot = onSnapshot
        self.stage = .collection
    }

    public func setDetailActive(_ isActive: Bool) {
        let handleToUpdate: Int64? = lock.withLock {
            let changed = detailActive != isActive
            detailActive = isActive
            return (changed && stopReason == nil && collectorHandle > 0) ? collectorHandle : nil
        }
        if let handle = handleToUpdate {
            _ = backend.setCollectorDetail(handle: handle, detailActive: isActive)
        }
    }

    public func execute() throws -> SSHCommandResult {
        defer { cleanupAll() }
        do {
            return try runStream()
        } catch let failure as SSHError {
            guard failure != .cancelled else { throw failure }
            let (currentStage, warning, rawDiag) = lock.withLock { (stage, keychainWarning, lastDiagnostic) }
            let detail = rawDiag + (warning ? "\nSSH 已认证，但凭据未能保存到钥匙串；自动重连可能需要手动认证。" : "")
            let redacted = promptBridge?.redact(detail) ?? SSHOutputSanitizer.clean(detail)
            throw SSHConnectionFailure(reason: failure, stage: currentStage, redactedDiagnostic: redacted)
        }
    }

    private func runStream() throws -> SSHCommandResult {
        let initialDetail = lock.withLock { detailActive }
        let (reqJSON, timeoutSec) = try buildStartRequest(initialDetail: initialDetail)
        if let reason = lock.withLock({ stopReason }) { throw reason }

        let handle = backend.startCollector(requestJSON: reqJSON)
        guard handle > 0 else {
            throw SSHError.localPreparationFailed("内建 SSH 引擎未能启动监控会话。")
        }
        let (stoppedBeforeStore, latestDetail) = lock.withLock { () -> (SSHError?, Bool) in
            if let reason = stopReason { return (reason, detailActive) }
            collectorHandle = handle
            lastBasic = Date()
            return (nil, detailActive)
        }
        if let reason = stoppedBeforeStore {
            backend.stopCollector(handle: handle)
            throw reason
        }
        if latestDetail != initialDetail {
            _ = backend.setCollectorDetail(handle: handle, detailActive: latestDetail)
        }

        var decoder = LinuxFrameDecoder()
        let jsonDecoder = JSONDecoder()
        let timeoutPolicy = SSHTimeoutPolicy(seconds: timeoutSec)
        let authDeadline = Date().addingTimeInterval(timeoutPolicy.authenticationDeadline)
        var streamError: String?

        while !hasStopReason() {
            if let bridgeReason = promptBridge?.cancellationReason {
                cancel(reason: bridgeReason)
                break
            }
            // PollCollector wakes at 0ms on SM2 frames, prompts, errors, and stopCollector;
            // using a 1500ms wait avoids redundant idle CGO/JSON wakeups between 1s/5s frames.
            let rawJSON = backend.pollCollector(handle: handle, timeoutMs: 1_500)
            guard !hasStopReason() else { break }
            if let poll = try? jsonDecoder.decode(InProcessCollectorPollResponse.self, from: Data(rawJSON.utf8)) {
                if let prompt = poll.prompt { dispatchInlinePrompt(prompt) }
                if let lines = poll.lines, !lines.isEmpty {
                    do {
                        for frame in try decoder.append(Data((lines.joined(separator: "\n") + "\n").utf8)) {
                            accept(frame)
                        }
                    } catch {
                        cancel(reason: lock.withLock({ hasBasic }) ? .connectionFailed : .invalidMetrics)
                        break
                    }
                }
                if poll.state == "error" {
                    streamError = poll.error ?? "SSH 监控连接已中断"
                    lock.withLock { lastDiagnostic = streamError ?? "" }
                    break
                }
                if poll.state == "stopped" { break }
            }
            if checkTimeout(authDeadline: authDeadline, policy: timeoutPolicy) { break }
        }

        if !hasStopReason() { try? decoder.finish() }

        let (reason, valid, warning) = lock.withLock { (stopReason, hasBasic, keychainWarning) }
        if let reason { throw reason }
        if let bridgeReason = promptBridge?.cancellationReason { throw bridgeReason }
        if let streamError, !streamError.isEmpty { throw classifyStreamError(streamError) }
        guard valid else { throw SSHError.invalidMetrics }
        return SSHCommandResult(standardOutput: "", standardError: warning ? "凭据未能保存到钥匙串，本次连接不受影响。" : "", exitCode: 0)
    }

    private func buildStartRequest(initialDetail: Bool) throws -> (String, Int) {
        switch mode {
        case .ssh(let configuration):
            let knownHosts = configuration.knownHostsPath.map { URL(fileURLWithPath: $0) } ?? SSHKnownHostsStore.defaultKnownHostsURL
            SSHKnownHostsStore.ensurePrepared(at: knownHosts)
            promptBridge?.start()
            var bulkConfiguration = configuration
            if bulkConfiguration.poolLane == nil {
                bulkConfiguration.poolLane = "bulk"
            }
            let req = InProcessCollectorStartRequest(
                transport: InProcessWireHelper.transportMode(for: bulkConfiguration),
                connection: NativeSSHConnectionPayload.from(configuration: bulkConfiguration, credentialStore: credentialStore),
                peerNodeId: bulkConfiguration.peerNodeID,
                isPeerSelfHost: false,
                basicScript: RemoteCollectorScript.basic,
                slowScript: RemoteCollectorScript.slow,
                detailInitiallyActive: initialDetail,
                promptSessionId: promptBridge?.sessionID,
                timeoutSeconds: bulkConfiguration.connectionTimeoutSeconds
            )
            return (try InProcessWireHelper.encodeJSON(req), bulkConfiguration.connectionTimeoutSeconds)
        case .peerSelf(let peerNodeID, let timeoutSeconds):
            let req = InProcessCollectorStartRequest(
                transport: "mesh_peer",
                connection: nil,
                peerNodeId: peerNodeID,
                isPeerSelfHost: true,
                timeoutSeconds: timeoutSeconds
            )
            return (try InProcessWireHelper.encodeJSON(req), timeoutSeconds)
        }
    }

    private func accept(_ frame: LinuxRawFrame) {
        var shouldFireFirst = false
        var shouldPersist = false
        var snapshot: LinuxMetricsSnapshot?

        lock.lock()
        guard stopReason == nil else { lock.unlock(); return }
        if frame.kind == "basic" {
            stage = .collection
            if !hasBasic { shouldPersist = true }
            hasBasic = true
            lastBasic = Date()
            if !firedFirstFrame { firedFirstFrame = true; shouldFireFirst = true }
        }
        snapshot = processor.process(frame, slowHibernated: !detailActive)
        let warning = keychainWarning
        lock.unlock()

        if shouldPersist, let bridge = promptBridge {
            if !bridge.persistSavedCredentials() {
                lock.withLock {
                    keychainWarning = true
                    if let updated = processor.addDiagnostic("本次 SSH 已认证，凭据未能保存到钥匙串。") { snapshot = updated }
                }
            }
            bridge.stop()
        } else if warning {
            lock.withLock {
                if let updated = processor.addDiagnostic("本次 SSH 已认证，凭据未能保存到钥匙串。") { snapshot = updated }
            }
        }

        if let snapshot { onSnapshot(snapshot) }
        if shouldFireFirst { onFirstFrame?() }
    }

    private func dispatchInlinePrompt(_ event: InProcessPromptEvent) {
        guard let interaction else {
            _ = backend.respondPrompt(promptID: event.id, approved: false)
            return
        }
        guard lock.withLock({ handledInlinePrompts.insert(event.id).inserted }) else { return }
        let request = InProcessWireHelper.hostKeyRequest(for: event.check)
        let core = backend
        Task.detached(priority: .userInitiated) { [weak self] in
            switch await interaction(request) {
            case .approveHost:
                let allowed = request.fingerprint != nil
                _ = core.respondPrompt(promptID: event.id, approved: allowed)
                if !allowed { self?.cancel(reason: event.check.changed ? .hostKeyChanged : .hostTrustFailed) }
            case .cancel:
                _ = core.respondPrompt(promptID: event.id, approved: false)
                self?.cancel(reason: event.check.changed ? .hostKeyChanged : .cancelled)
            case .requireUserInteraction:
                _ = core.respondPrompt(promptID: event.id, approved: false)
                self?.cancel(reason: .authenticationRequired)
            case .provide:
                _ = core.respondPrompt(promptID: event.id, approved: false)
            }
        }
    }

    private func checkTimeout(authDeadline: Date, policy: SSHTimeoutPolicy) -> Bool {
        let (receivedBasic, idle) = lock.withLock { (hasBasic, Date().timeIntervalSince(lastBasic)) }
        if !receivedBasic {
            if Date() > authDeadline { cancel(reason: .timedOut); return true }
            return false
        }
        if let timeout = policy.streamFailure(hasSample: true, idleFor: idle) {
            cancel(reason: timeout)
            return true
        }
        return false
    }

    private func classifyStreamError(_ message: String) -> SSHError {
        switch mode {
        case .ssh:
            return NativeSSHErrorClassifier.classify(stderr: message, bridgeReason: promptBridge?.cancellationReason)
        case .peerSelf:
            let lower = message.lowercased()
            if lower.contains("revoked") || lower.contains("unauthorized") || lower.contains("forbidden") || lower.contains("policy") {
                return .authenticationFailed
            }
            return .connectionFailed
        }
    }

    public func cancel(reason: SSHError = .cancelled) {
        let handle = lock.withLock { () -> Int64 in
            if stopReason == nil { stopReason = reason }
            let h = collectorHandle; collectorHandle = 0; return h
        }
        promptBridge?.stop()
        if handle > 0 { backend.stopCollector(handle: handle) }
    }

    private func cleanupAll() {
        let handle = lock.withLock { () -> Int64 in let h = collectorHandle; collectorHandle = 0; return h }
        promptBridge?.stop()
        if handle > 0 { backend.stopCollector(handle: handle) }
    }

    private func hasStopReason() -> Bool { lock.withLock { stopReason != nil } }
}
#endif
