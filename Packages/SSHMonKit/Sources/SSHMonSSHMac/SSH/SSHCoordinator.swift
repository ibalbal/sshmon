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

    /// Executes one bounded, read-only script through stock OpenSSH. This Phase 1
    /// path owns a single foreground SSH session (no persistent ControlMaster yet).
    public func run(configuration: SSHConnectionConfiguration, script: String,
                    timeout: TimeInterval = 120, interaction: @escaping SSHInteraction) async throws -> SSHCommandResult {
        guard active == nil else { throw SSHError.alreadyRunning }
        try SSHArguments.validate(configuration)
        guard FileManager.default.isExecutableFile(atPath: helperURL.path) else { throw SSHError.helperUnavailable }
        guard script.utf8.count <= 262_144, timeout.isFinite, timeout > 0, timeout <= 600 else {
            throw SSHError.invalidConfiguration("采集脚本或任务时限无效。")
        }
        let appKnownHosts = configuration.knownHostsPath.map { URL(fileURLWithPath: $0) } ?? SSHKnownHostsStore.defaultKnownHostsURL
        SSHKnownHostsStore.ensurePrepared(at: appKnownHosts)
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
    }

    public func monitor(configuration: SSHConnectionConfiguration,
                        detailInitiallyActive: Bool = true,
                        onFirstFrame: (@Sendable () -> Void)? = nil,
                        onSnapshot: @escaping @Sendable (LinuxMetricsSnapshot) -> Void,
                        interaction: @escaping SSHInteraction) async throws -> SSHCommandResult {
        guard active == nil else { throw SSHError.alreadyRunning }
        try SSHArguments.validate(configuration)
        guard FileManager.default.isExecutableFile(atPath: helperURL.path) else { throw SSHError.helperUnavailable }
        let appKnownHosts = configuration.knownHostsPath.map { URL(fileURLWithPath: $0) } ?? SSHKnownHostsStore.defaultKnownHostsURL
        SSHKnownHostsStore.ensurePrepared(at: appKnownHosts)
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

    public func resetHostTrust(configuration: SSHConnectionConfiguration, includeUserKnownHosts: Bool = true) throws {
        let appKnownHosts = configuration.knownHostsPath.map { URL(fileURLWithPath: $0) } ?? SSHKnownHostsStore.defaultKnownHostsURL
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
#endif
