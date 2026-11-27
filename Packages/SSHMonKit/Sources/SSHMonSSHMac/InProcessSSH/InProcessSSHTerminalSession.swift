#if os(macOS)
import Foundation
import SSHMonCore

public final class InProcessSSHTerminalSession: @unchecked Sendable {
    private let explicitBackend: (any SSHInProcessCoreBackend)?
    private let lock = NSLock()
    private var activeBackend: (any SSHInProcessCoreBackend)?
    private var terminalHandle: Int64 = 0
    private var serverID: String = ""
    private var promptBridge: InProcessSSHClient.PromptBridge?
    private var closed = true
    private var didNotifyClosed = false
    private var handledInlinePrompts: Set<String> = []

    public init(backend: (any SSHInProcessCoreBackend)? = nil) {
        self.explicitBackend = backend
    }

    public var isActive: Bool {
        lock.withLock { !closed && terminalHandle > 0 }
    }

    public func connect(
        configuration: SSHConnectionConfiguration,
        cols: Int = 80,
        rows: Int = 24,
        term: String = "xterm-256color",
        credentialStore: any CredentialsStoring = CredentialsStore(),
        interaction: @escaping SSHInteraction,
        onConnected: (@Sendable () -> Void)? = nil,
        onOutput: @escaping @Sendable ([UInt8]) -> Void,
        onClosed: @escaping @Sendable (Int32, String?) -> Void
    ) throws {
        try SSHArguments.validate(configuration)
        guard let backend = explicitBackend ?? SSHInProcessCoreRegistry.shared.backend else {
            throw InProcessSSHError.backendUnavailable
        }
        let knownHosts = configuration.knownHostsPath.map { URL(fileURLWithPath: $0) } ?? SSHKnownHostsStore.defaultKnownHostsURL
        SSHKnownHostsStore.ensurePrepared(at: knownHosts)

        let bridge = InProcessSSHClient.PromptBridge(
            client: InProcessSSHClient(backend: backend),
            configuration: configuration,
            credentialStore: credentialStore,
            interaction: interaction,
            persistImmediately: true
        )
        bridge.start()

        let req = InProcessTerminalOpenRequest(
            transport: InProcessWireHelper.transportMode(for: configuration),
            connection: NativeSSHConnectionPayload.from(configuration: configuration, credentialStore: credentialStore),
            peerNodeId: configuration.peerNodeID,
            isPeerSelfHost: false,
            cols: max(20, min(500, cols)),
            rows: max(5, min(200, rows)),
            term: term,
            promptSessionId: bridge.sessionID,
            timeoutSeconds: configuration.connectionTimeoutSeconds
        )
        let reqJSON: String
        do { reqJSON = try InProcessWireHelper.encodeJSON(req) } catch { bridge.stop(); throw error }

        let handle = backend.openTerminal(requestJSON: reqJSON)
        guard handle > 0 else {
            bridge.stop()
            throw SSHError.localPreparationFailed("内建 SSH 引擎未能打开终端会话。")
        }
        startSession(backend: backend, handle: handle, serverID: configuration.identifier, bridge: bridge, interaction: interaction, onConnected: onConnected, onOutput: onOutput, onClosed: onClosed)
    }

    public func connectPeerDirect(
        peerNodeID: String,
        cols: Int = 80,
        rows: Int = 24,
        term: String = "xterm-256color",
        onConnected: (@Sendable () -> Void)? = nil,
        onOutput: @escaping @Sendable ([UInt8]) -> Void,
        onClosed: @escaping @Sendable (Int32, String?) -> Void
    ) throws {
        guard MeshNodeIDValidator.isValid(peerNodeID) else {
            throw SSHError.invalidConfiguration("组网节点标识格式无效。")
        }
        guard let backend = explicitBackend ?? SSHInProcessCoreRegistry.shared.backend else {
            throw InProcessSSHError.backendUnavailable
        }
        let req = InProcessTerminalOpenRequest(
            transport: "mesh_peer",
            connection: nil,
            peerNodeId: peerNodeID,
            isPeerSelfHost: true,
            cols: max(20, min(500, cols)),
            rows: max(5, min(200, rows)),
            term: term,
            promptSessionId: nil,
            timeoutSeconds: 30
        )
        let handle = backend.openTerminal(requestJSON: try InProcessWireHelper.encodeJSON(req))
        guard handle > 0 else {
            throw SSHError.localPreparationFailed("内建组网引擎未能打开直连终端。")
        }
        startSession(backend: backend, handle: handle, serverID: "", bridge: nil, interaction: nil, onConnected: onConnected, onOutput: onOutput, onClosed: onClosed)
    }

    @discardableResult
    public func send(_ bytes: [UInt8]) -> Int32 {
        guard !bytes.isEmpty else { return 0 }
        guard let (backend, handle) = currentTarget() else { return -1 }
        return backend.writeTerminal(handle: handle, data: bytes)
    }

    @discardableResult
    public func send(_ data: Data) -> Int32 { send(Array(data)) }

    @discardableResult
    public func resize(cols: Int, rows: Int) -> Int32 {
        guard let (backend, handle) = currentTarget() else { return -1 }
        return backend.resizeTerminal(handle: handle, cols: Int32(max(1, min(1_000, cols))), rows: Int32(max(1, min(500, rows))))
    }

    public func measureRTT(timeoutMs: Int = 3_000) async -> Int? {
        let target: (any SSHInProcessCoreBackend, String)? = lock.withLock {
            guard !closed, let backend = activeBackend, !serverID.isEmpty else { return nil }
            return (backend, serverID)
        }
        guard let (backend, id) = target,
              let response = try? await InProcessSSHClient(backend: backend).measureRTT(serverID: id, timeoutMs: timeoutMs),
              response.ok else { return nil }
        return response.rttMs
    }

    public func close() {
        let cleanup: (any SSHInProcessCoreBackend, Int64, InProcessSSHClient.PromptBridge?)? = lock.withLock {
            closed = true
            let handle = terminalHandle
            let backend = activeBackend
            let bridge = promptBridge
            terminalHandle = 0
            promptBridge = nil
            handledInlinePrompts.removeAll()
            guard let backend else { return nil }
            return (backend, handle, bridge)
        }
        cleanup?.2?.stop()
        if let (backend, handle, _) = cleanup, handle > 0 { backend.closeTerminal(handle: handle) }
    }

    deinit { close() }

    private func currentTarget() -> (any SSHInProcessCoreBackend, Int64)? {
        lock.withLock {
            guard !closed, let backend = activeBackend, terminalHandle > 0 else { return nil }
            return (backend, terminalHandle)
        }
    }

    private func startSession(
        backend: any SSHInProcessCoreBackend,
        handle: Int64,
        serverID: String,
        bridge: InProcessSSHClient.PromptBridge?,
        interaction: SSHInteraction?,
        onConnected: (@Sendable () -> Void)?,
        onOutput: @escaping @Sendable ([UInt8]) -> Void,
        onClosed: @escaping @Sendable (Int32, String?) -> Void
    ) {
        close()
        lock.withLock {
            activeBackend = backend
            terminalHandle = handle
            self.serverID = serverID
            promptBridge = bridge
            closed = false
            didNotifyClosed = false
            handledInlinePrompts.removeAll()
        }
        bridge?.setCancelHandler { [weak self] _ in self?.close() }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.readLoop(backend: backend, handle: handle, bridge: bridge, interaction: interaction, onConnected: onConnected, onOutput: onOutput, onClosed: onClosed)
        }
    }

    private func readLoop(
        backend: any SSHInProcessCoreBackend,
        handle: Int64,
        bridge: InProcessSSHClient.PromptBridge?,
        interaction: SSHInteraction?,
        onConnected: (@Sendable () -> Void)?,
        onOutput: @escaping @Sendable ([UInt8]) -> Void,
        onClosed: @escaping @Sendable (Int32, String?) -> Void
    ) {
        while lock.withLock({ !closed && terminalHandle == handle }) {
            if let reason = bridge?.cancellationReason {
                finish(exitCode: -1, errorMessage: reason.localizedDescription, onClosed: onClosed)
                return
            }
            switch backend.readTerminal(handle: handle, timeoutMs: 250) {
            case .timeout:
                continue
            case .data(let bytes):
                if !bytes.isEmpty { onOutput(bytes) }
            case .metaJSON(let raw):
                guard let meta = try? JSONDecoder().decode(InProcessTerminalMetaEvent.self, from: Data(raw.utf8)) else { continue }
                switch meta.state {
                case "connected":
                    bridge?.stop()
                    onConnected?()
                case "prompt":
                    if let prompt = meta.prompt { dispatchInlinePrompt(prompt, backend: backend, interaction: interaction) }
                case "exited":
                    finish(exitCode: Int32(meta.exitCode ?? 0), errorMessage: sanitizeError(meta.error, bridge: bridge), onClosed: onClosed)
                    return
                case "error":
                    finish(exitCode: Int32(meta.exitCode ?? 1), errorMessage: sanitizeError(meta.error, bridge: bridge) ?? "终端连接失败", onClosed: onClosed)
                    return
                default:
                    continue
                }
            }
        }
        finish(exitCode: 0, errorMessage: bridge?.cancellationReason?.localizedDescription, onClosed: onClosed)
    }

    private func dispatchInlinePrompt(_ event: InProcessPromptEvent, backend: any SSHInProcessCoreBackend, interaction: SSHInteraction?) {
        guard let interaction else {
            _ = backend.respondPrompt(promptID: event.id, approved: false)
            return
        }
        guard lock.withLock({ handledInlinePrompts.insert(event.id).inserted }) else { return }
        let request = InProcessWireHelper.hostKeyRequest(for: event.check)
        Task.detached(priority: .userInitiated) { [weak self] in
            switch await interaction(request) {
            case .approveHost:
                let allowed = request.fingerprint != nil
                _ = backend.respondPrompt(promptID: event.id, approved: allowed)
                if !allowed { self?.close() }
            case .cancel, .requireUserInteraction, .provide:
                _ = backend.respondPrompt(promptID: event.id, approved: false)
                self?.close()
            }
        }
    }

    private func sanitizeError(_ raw: String?, bridge: InProcessSSHClient.PromptBridge?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        let cleaned = bridge?.redact(raw) ?? SSHOutputSanitizer.clean(raw)
        return cleaned.isEmpty ? nil : cleaned
    }

    private func finish(exitCode: Int32, errorMessage: String?, onClosed: @Sendable (Int32, String?) -> Void) {
        let shouldNotify = lock.withLock { () -> Bool in
            if didNotifyClosed { return false }
            didNotifyClosed = true
            return true
        }
        close()
        if shouldNotify { onClosed(exitCode, errorMessage) }
    }
}
#endif
