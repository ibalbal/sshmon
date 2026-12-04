#if os(macOS)
import Darwin
import Foundation
import SSHMonCore

public actor SSHCoordinator {
    private let helperURL: URL
    private let credentialStore: any CredentialsStoring
    private var active: (any SSHCancelable)?
    private var detailActive = false

    public init(helperURL: URL, credentialStore: any CredentialsStoring = CredentialsStore()) {
        self.helperURL = helperURL; self.credentialStore = credentialStore
    }

    /// Executes one bounded, read-only script through either the built-in native SSH engine
    /// (when configured and `sshmon-netd` is ready) or stock OpenSSH.
    public func run(configuration: SSHConnectionConfiguration, script: String,
                    timeout: TimeInterval = 120, interaction: @escaping SSHInteraction) async throws -> SSHCommandResult {
        guard active == nil else { throw SSHError.alreadyRunning }
        try SSHArguments.validate(configuration)
        guard script.utf8.count <= 262_144, timeout.isFinite, timeout > 0, timeout <= 600 else {
            throw SSHError.invalidConfiguration("采集脚本或任务时限无效。")
        }
        let appKnownHosts = configuration.knownHostsPath.map { URL(fileURLWithPath: $0) } ?? SSHKnownHostsStore.defaultKnownHostsURL
        SSHKnownHostsStore.ensurePrepared(at: appKnownHosts)

        if configuration.engineMode == .native, let backend = SSHInProcessCoreRegistry.shared.effectiveSSHBackend {
            let token = InProcessCancelToken()
            active = token
            defer { active = nil }
            let client = InProcessSSHClient(backend: backend)
            let task = Task {
                try await client.execScript(
                    configuration: configuration,
                    script: script,
                    timeout: timeout,
                    credentialStore: credentialStore,
                    interaction: interaction
                )
            }
            token.bind { task.cancel() }
            return try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
        }

        if let native = Self.nativeTransportEndpoints(for: configuration) {
            let runner = try NativeSSHExecRunner(
                configuration: configuration,
                netdURL: native.netdURL,
                controlSocket: native.controlSocket,
                script: script,
                timeout: timeout,
                credentialStore: credentialStore,
                interaction: interaction
            )
            active = runner
            defer { active = nil }
            let ticket = try await runner.prepareTicket()
            return try await SSHBlockingExecutor.run(onCancel: { runner.cancel(reason: .cancelled) }) {
                try runner.execute(ticket: ticket)
            }
        }

        guard FileManager.default.isExecutableFile(atPath: helperURL.path) else { throw SSHError.helperUnavailable }
        let runner = try SSHProcessRunner(configuration: configuration, helperURL: helperURL,
                                          script: script, timeout: timeout,
                                          credentialStore: credentialStore, interaction: interaction)
        active = runner
        defer { active = nil }
        return try await SSHBlockingExecutor.run(onCancel: { runner.cancel(reason: .cancelled) }) {
            try runner.execute()
        }
    }

    public func cancel() { active?.cancel(reason: .cancelled) }

    public func setDetailActive(_ isActive: Bool) {
        detailActive = isActive
        (active as? SSHMonitorRunner)?.setDetailActive(isActive)
        (active as? NativeSSHMonitorRunner)?.setDetailActive(isActive)
        (active as? InProcessSSHMonitorRunner)?.setDetailActive(isActive)
    }

    public func monitor(configuration: SSHConnectionConfiguration,
                        detailInitiallyActive: Bool = true,
                        onFirstFrame: (@Sendable () -> Void)? = nil,
                        onSnapshot: @escaping @Sendable (LinuxMetricsSnapshot) -> Void,
                        interaction: @escaping SSHInteraction) async throws -> SSHCommandResult {
        guard active == nil else { throw SSHError.alreadyRunning }
        try SSHArguments.validate(configuration)
        let appKnownHosts = configuration.knownHostsPath.map { URL(fileURLWithPath: $0) } ?? SSHKnownHostsStore.defaultKnownHostsURL
        SSHKnownHostsStore.ensurePrepared(at: appKnownHosts)

        if configuration.engineMode == .native, let backend = SSHInProcessCoreRegistry.shared.effectiveSSHBackend {
            let runner = try InProcessSSHMonitorRunner(
                configuration: configuration,
                backend: backend,
                credentialStore: credentialStore,
                detailInitiallyActive: detailInitiallyActive || detailActive,
                onFirstFrame: onFirstFrame,
                onSnapshot: onSnapshot,
                interaction: interaction
            )
            active = runner
            defer { active = nil }
            return try await SSHBlockingExecutor.run(onCancel: { runner.cancel(reason: .cancelled) }) {
                try runner.execute()
            }
        }

        if let native = Self.nativeTransportEndpoints(for: configuration) {
            let runner = try NativeSSHMonitorRunner(
                configuration: configuration,
                netdURL: native.netdURL,
                controlSocket: native.controlSocket,
                credentialStore: credentialStore,
                detailInitiallyActive: detailInitiallyActive || detailActive,
                onFirstFrame: onFirstFrame,
                onSnapshot: onSnapshot,
                interaction: interaction
            )
            active = runner
            defer { active = nil }
            let ticket = try await runner.prepareTicket()
            return try await SSHBlockingExecutor.run(onCancel: { runner.cancel(reason: .cancelled) }) {
                try runner.execute(ticket: ticket)
            }
        }

        guard FileManager.default.isExecutableFile(atPath: helperURL.path) else { throw SSHError.helperUnavailable }
        let runner = try SSHMonitorRunner(configuration: configuration, helperURL: helperURL,
                                          credentialStore: credentialStore,
                                          detailInitiallyActive: detailInitiallyActive || detailActive,
                                          onFirstFrame: onFirstFrame,
                                          onSnapshot: onSnapshot, interaction: interaction)
        active = runner
        defer { active = nil }
        return try await SSHBlockingExecutor.run(onCancel: { runner.cancel(reason: .cancelled) }) {
            try runner.execute()
        }
    }

    private static func nativeTransportEndpoints(for configuration: SSHConnectionConfiguration) -> (netdURL: URL, controlSocket: String)? {
        guard configuration.engineMode == .native,
              let netdURL = configuration.netdURL,
              let controlSocket = configuration.meshControlSocket,
              !controlSocket.isEmpty,
              !controlSocket.contains(where: { $0 == "\0" || $0 == "\n" || $0 == "\r" }),
              FileManager.default.isExecutableFile(atPath: netdURL.path) else {
            return nil
        }
        return (netdURL, controlSocket)
    }

    public func monitorPeerSelf(netdURL: URL,
                                controlSocket: String,
                                peerNodeID: String,
                                timeoutSeconds: Int = 30,
                                onFirstFrame: (@Sendable () -> Void)? = nil,
                                onSnapshot: @escaping @Sendable (LinuxMetricsSnapshot) -> Void) async throws -> SSHCommandResult {
        guard active == nil else { throw SSHError.alreadyRunning }
        let runner = try MeshPeerMonitorRunner(
            netdURL: netdURL,
            controlSocket: controlSocket,
            peerNodeID: peerNodeID,
            timeoutSeconds: timeoutSeconds,
            onFirstFrame: onFirstFrame,
            onSnapshot: onSnapshot
        )
        active = runner
        defer { active = nil }
        return try await SSHBlockingExecutor.run(onCancel: { runner.cancel(reason: .cancelled) }) {
            try runner.execute()
        }
    }

    public func monitorPeerSelfInProcess(
        peerNodeID: String,
        timeoutSeconds: Int = 30,
        onFirstFrame: (@Sendable () -> Void)? = nil,
        onSnapshot: @escaping @Sendable (LinuxMetricsSnapshot) -> Void
    ) async throws -> SSHCommandResult {
        guard active == nil else { throw SSHError.alreadyRunning }
        guard let backend = SSHInProcessCoreRegistry.shared.backend else {
            throw SSHError.localPreparationFailed("内建进程内组网引擎尚未就绪。")
        }
        let runner = try InProcessSSHMonitorRunner(
            peerNodeID: peerNodeID,
            timeoutSeconds: timeoutSeconds,
            backend: backend,
            onFirstFrame: onFirstFrame,
            onSnapshot: onSnapshot
        )
        active = runner
        defer { active = nil }
        return try await SSHBlockingExecutor.run(onCancel: { runner.cancel(reason: .cancelled) }) {
            try runner.execute()
        }
    }

    public func resetHostTrust(configuration: SSHConnectionConfiguration, includeUserKnownHosts: Bool = true) throws {
        let appKnownHosts = configuration.knownHostsPath.map { URL(fileURLWithPath: $0) } ?? SSHKnownHostsStore.defaultKnownHostsURL
        if let backend = SSHInProcessCoreRegistry.shared.effectiveSSHBackend {
            let client = InProcessSSHClient(backend: backend)
            if let hostSSHToken = configuration.hostSSHKnownHostToken {
                try? client.resetKnownHostSync(
                    host: hostSSHToken,
                    port: 22,
                    knownHostsPath: appKnownHosts.path
                )
            } else {
                try? client.resetKnownHostSync(
                    host: configuration.host,
                    port: configuration.port ?? 22,
                    knownHostsPath: appKnownHosts.path
                )
            }
            try SSHKnownHostsStore.resetHostTrustPureSwift(for: configuration, appFile: appKnownHosts)
            return
        }
        try SSHKnownHostsStore.resetHostTrust(for: configuration, appFile: appKnownHosts, includeUserKnownHosts: includeUserKnownHosts)
    }

    public func forgetSavedCredentials(configuration: SSHConnectionConfiguration) throws {
        // Stable server scope survives edits to username, port, key, or SSH-config mode.
        try credentialStore.delete(prefix: SSHCredentialReference.serverPrefix(configuration))
        // The pre-release v1 hash had no recoverable server index. Remove the
        // current legacy context too; unrelated legacy contexts are not guessed.
        try credentialStore.delete(prefix: SSHCredentialReference.legacyPrefix(configuration))
    }
}

enum SSHBlockingExecutor {
    static func run<T: Sendable>(
        onCancel: @escaping @Sendable () -> Void,
        operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        if Task.isCancelled {
            onCancel()
            throw SSHError.cancelled
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    onCancel()
                    continuation.resume(throwing: SSHError.cancelled)
                    return
                }
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        continuation.resume(returning: try operation())
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            onCancel()
        }
    }
}

protocol SSHCancelable: AnyObject, Sendable { func cancel(reason: SSHError) }

private final class InProcessCancelToken: SSHCancelable, @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var onCancel: (@Sendable () -> Void)?

    func bind(_ handler: @escaping @Sendable () -> Void) {
        let fireNow: Bool = lock.withLock {
            onCancel = handler
            return cancelled
        }
        if fireNow { handler() }
    }

    func cancel(reason: SSHError) {
        let handler: (@Sendable () -> Void)? = lock.withLock {
            cancelled = true
            let h = onCancel
            onCancel = nil
            return h
        }
        handler?()
    }
}
#endif
