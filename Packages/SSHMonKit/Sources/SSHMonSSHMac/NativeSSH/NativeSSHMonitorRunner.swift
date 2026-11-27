#if os(macOS)
import Darwin
import Foundation
import SSHMonCore

public final class NativeSSHMonitorRunner: SSHCancelable, @unchecked Sendable {
    private let configuration: SSHConnectionConfiguration
    private let netdURL: URL
    private let controlSocket: String
    private let credentialStore: any CredentialsStoring
    private let client: NativeSSHClient
    private let promptBridge: NativeSSHClient.PromptBridge
    private let onFirstFrame: (@Sendable () -> Void)?
    private let onSnapshot: @Sendable (LinuxMetricsSnapshot) -> Void

    private let process = Process()
    private let lock = NSLock()
    private var stdinWriter: FileHandle?
    private var stopReason: SSHError?
    private var started = false
    private var detailActive: Bool
    private var processor = LinuxMetricsProcessor()
    private var hasBasic = false
    private var firedFirstFrame = false
    private var keychainWarning = false
    private var lastBasic = Date()
    private var stage: SSHConnectionStage = .authentication
    private let stderrBuffer = SSHMonitorBuffer()
    private let ioGroup = DispatchGroup()

    public convenience init(
        configuration: SSHConnectionConfiguration, netdURL: URL, controlSocket: String,
        credentialStore: any CredentialsStoring = CredentialsStore(), detailInitiallyActive: Bool = true,
        onFirstFrame: (@Sendable () -> Void)? = nil, onSnapshot: @escaping @Sendable (LinuxMetricsSnapshot) -> Void,
        interaction: @escaping SSHInteraction
    ) throws {
        try self.init(
            configuration: configuration, netdURL: netdURL, controlSocket: controlSocket,
            credentialStore: credentialStore, detailInitiallyActive: detailInitiallyActive,
            onFirstFrame: onFirstFrame, onSnapshot: onSnapshot, interaction: interaction, clientOverride: nil
        )
    }

    init(
        configuration: SSHConnectionConfiguration, netdURL: URL, controlSocket: String,
        credentialStore: any CredentialsStoring = CredentialsStore(), detailInitiallyActive: Bool = true,
        onFirstFrame: (@Sendable () -> Void)? = nil, onSnapshot: @escaping @Sendable (LinuxMetricsSnapshot) -> Void,
        interaction: @escaping SSHInteraction, clientOverride: NativeSSHClient?
    ) throws {
        try SSHArguments.validate(configuration)
        guard !controlSocket.isEmpty,
              !controlSocket.contains(where: { $0 == "\0" || $0 == "\n" || $0 == "\r" }) else {
            throw SSHError.invalidConfiguration("本地组网控制套接字路径无效。")
        }
        guard FileManager.default.isExecutableFile(atPath: netdURL.path) else {
            throw SSHError.localPreparationFailed("找不到内建 SSH 引擎组件 sshmon-netd。")
        }
        self.configuration = configuration
        self.netdURL = netdURL
        self.controlSocket = controlSocket
        self.credentialStore = credentialStore
        self.detailActive = detailInitiallyActive
        self.onFirstFrame = onFirstFrame
        self.onSnapshot = onSnapshot
        self.client = clientOverride ?? NativeSSHClient(socketPath: controlSocket)
        self.promptBridge = NativeSSHClient.PromptBridge(
            client: client,
            configuration: configuration,
            credentialStore: credentialStore,
            interaction: interaction,
            persistImmediately: false
        )
        self.promptBridge.setCancelHandler { [weak self] reason in
            self?.cancel(reason: reason)
        }
    }

    public func setDetailActive(_ isActive: Bool) {
        lock.lock()
        let changed = detailActive != isActive
        detailActive = isActive
        let writer = stdinWriter
        let active = started && stopReason == nil && process.isRunning
        lock.unlock()
        guard changed, active, let writer else { return }
        let line = isActive ? "detail\n" : "basic\n"
        DispatchQueue.global(qos: .utility).async {
            try? writer.write(contentsOf: Data(line.utf8))
        }
    }

    func prepareTicket() async throws -> String {
        try throwIfStopped()
        promptBridge.start()
        do {
            let basicScript = RemoteCollectorScript.basic
            let slowScript = RemoteCollectorScript.slow
            let initialDetail = currentDetailActive()
            let ticketResponse = try await client.createSessionTicket(
                kind: "monitor",
                configuration: configuration,
                script: basicScript,
                basicScript: basicScript,
                slowScript: slowScript,
                detailInitiallyActive: initialDetail,
                promptSessionID: promptBridge.sessionID,
                credentialStore: credentialStore,
                timeoutSeconds: configuration.connectionTimeoutSeconds
            )
            try throwIfStopped()
            guard !ticketResponse.ticket.isEmpty else {
                throw SSHError.localPreparationFailed("内建 SSH 引擎未返回有效会话票据。")
            }
            return ticketResponse.ticket
        } catch {
            promptBridge.stop()
            if let sshError = error as? SSHError {
                throw sshError
            }
            throw SSHError.localPreparationFailed(error.localizedDescription)
        }
    }

    func execute(ticket: String) throws -> SSHCommandResult {
        defer { cleanupAll() }
        do {
            return try runStream(ticket: ticket)
        } catch let failure as SSHError {
            guard failure != .cancelled else { throw failure }
            terminateIfRunning()
            _ = ioGroup.wait(timeout: .now() + 0.5)
            let currentStage = currentStageSnapshot()
            var detail = stderrBuffer.string
            if currentKeychainWarning() {
                detail += "\nSSH 已认证，但凭据未能保存到钥匙串；自动重连可能需要手动认证。"
            }
            throw SSHConnectionFailure(
                reason: failure,
                stage: currentStage,
                redactedDiagnostic: promptBridge.redact(detail)
            )
        }
    }

    private func runStream(ticket: String) throws -> SSHCommandResult {
        process.executableURL = netdURL
        process.arguments = [
            "ssh-monitor",
            "--control-socket", controlSocket,
            "--ticket", ticket
        ]
        var env = ProcessInfo.processInfo.environment
        env["LC_ALL"] = "C"
        env["SSH_ASKPASS_REQUIRE"] = "never"
        env.removeValue(forKey: "SSH_ASKPASS")
        env.removeValue(forKey: "SSHMON_ASKPASS_TOKEN")
        env.removeValue(forKey: "SSHMON_ASKPASS_SOCKET")
        process.environment = env

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        let inWrite = stdinPipe.fileHandleForWriting
        let outRead = stdoutPipe.fileHandleForReading
        let errRead = stderrPipe.fileHandleForReading
        _ = fcntl(inWrite.fileDescriptor, F_SETNOSIGPIPE, 1)
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        lock.lock()
        if let reason = stopReason {
            lock.unlock()
            closePipes(stdinPipe, stdoutPipe, stderrPipe)
            throw reason
        }
        do {
            try process.run()
            started = true
            stdinWriter = inWrite
            lastBasic = Date()
        } catch let launchError {
            lock.unlock()
            closePipes(stdinPipe, stdoutPipe, stderrPipe)
            throw SSHError.localPreparationFailure(launchError)
        }
        let initialLine = detailActive ? "detail\n" : "basic\n"
        lock.unlock()

        try? stdinPipe.fileHandleForReading.close()
        try? stdoutPipe.fileHandleForWriting.close()
        try? stderrPipe.fileHandleForWriting.close()

        DispatchQueue.global(qos: .utility).async {
            try? inWrite.write(contentsOf: Data(initialLine.utf8))
        }

        let group = ioGroup
        group.enter()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            defer { try? errRead.close(); group.leave() }
            while let data = SSHStreamPipe.readChunk(from: errRead, maxBytes: 8_192) {
                self?.stderrBuffer.append(data)
            }
        }

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            defer { try? outRead.close(); group.leave() }
            var decoder = LinuxFrameDecoder()
            do {
                while let data = SSHStreamPipe.readChunk(from: outRead, maxBytes: 16_384) {
                    guard let self else { return }
                    for frame in try decoder.append(data) {
                        self.accept(frame)
                    }
                }
                guard let self else { return }
                let wasStopped = self.hasStopReason()
                if !wasStopped {
                    try decoder.finish()
                }
            } catch {
                guard let self else { return }
                let alreadyHadBasic = self.hasReceivedBasic()
                self.cancel(reason: alreadyHadBasic ? .connectionFailed : .invalidMetrics)
            }
        }

        let authDeadline = Date().addingTimeInterval(
            SSHTimeoutPolicy(seconds: configuration.connectionTimeoutSeconds).authenticationDeadline
        )
        let watchdog = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        watchdog.schedule(deadline: .now() + 1, repeating: 1)
        watchdog.setEventHandler { [weak self] in
            self?.checkHealth(authDeadline: authDeadline)
        }
        watchdog.resume()

        process.waitUntilExit()
        watchdog.cancel()
        _ = group.wait(timeout: .now() + 2)

        lock.lock()
        let reason = stopReason
        let valid = hasBasic
        let warning = keychainWarning
        lock.unlock()

        if let reason { throw reason }
        if let bridgeReason = promptBridge.cancellationReason { throw bridgeReason }
        if process.terminationStatus != 0 {
            throw NativeSSHErrorClassifier.classify(stderr: stderrBuffer.string)
        }
        guard valid else { throw SSHError.invalidMetrics }
        return SSHCommandResult(
            standardOutput: "",
            standardError: warning ? "凭据未能保存到钥匙串，本次连接不受影响。" : "",
            exitCode: process.terminationStatus
        )
    }

    private func accept(_ frame: LinuxRawFrame) {
        var shouldFireFirst = false
        var shouldPersistCredentials = false
        lock.lock()
        guard stopReason == nil else { lock.unlock(); return }
        if frame.kind == "basic" {
            stage = .collection
            if !hasBasic {
                shouldPersistCredentials = true
            }
            hasBasic = true
            lastBasic = Date()
            if !firedFirstFrame {
                firedFirstFrame = true
                shouldFireFirst = true
            }
        }
        let slowHibernated = !detailActive
        var snapshot = processor.process(frame, slowHibernated: slowHibernated)
        let warning = keychainWarning
        lock.unlock()

        if shouldPersistCredentials {
            let persisted = promptBridge.persistSavedCredentials()
            if !persisted {
                lock.lock()
                keychainWarning = true
                if let updated = processor.addDiagnostic("本次 SSH 已认证，凭据未能保存到钥匙串。") {
                    snapshot = updated
                }
                lock.unlock()
            }
            promptBridge.stop()
        } else if warning {
            lock.lock()
            if let updated = processor.addDiagnostic("本次 SSH 已认证，凭据未能保存到钥匙串。") {
                snapshot = updated
            }
            lock.unlock()
        }

        if let snapshot {
            onSnapshot(snapshot)
        }
        if shouldFireFirst {
            onFirstFrame?()
        }
    }

    private func checkHealth(authDeadline: Date) {
        if let bridgeReason = promptBridge.cancellationReason {
            cancel(reason: bridgeReason)
            return
        }
        lock.lock()
        let stopped = stopReason != nil
        let receivedBasic = hasBasic
        let idle = Date().timeIntervalSince(lastBasic)
        lock.unlock()
        guard !stopped else { return }

        if !receivedBasic {
            if Date() > authDeadline {
                cancel(reason: .timedOut)
            }
            return
        }
        if let timeout = SSHTimeoutPolicy(seconds: configuration.connectionTimeoutSeconds)
            .streamFailure(hasSample: true, idleFor: idle) {
            cancel(reason: timeout)
        }
    }

    public func cancel(reason: SSHError = .cancelled) {
        lock.lock()
        if stopReason == nil {
            stopReason = reason
        }
        let writer = stdinWriter
        stdinWriter = nil
        lock.unlock()
        try? writer?.close()
        promptBridge.stop()
        terminateIfRunning()
    }

    private func cleanupAll() {
        lock.lock()
        let writer = stdinWriter
        stdinWriter = nil
        lock.unlock()
        try? writer?.close()
        promptBridge.stop()
        terminateIfRunning()
    }

    private func terminateIfRunning() {
        lock.lock()
        let shouldTerminate = started && process.isRunning
        lock.unlock()
        guard shouldTerminate else { return }
        process.terminate()
        let proc = process
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) {
            if proc.isRunning {
                _ = Darwin.kill(proc.processIdentifier, SIGKILL)
            }
        }
    }

    private func closePipes(_ a: Pipe, _ b: Pipe, _ c: Pipe) {
        for pipe in [a, b, c] {
            try? pipe.fileHandleForReading.close(); try? pipe.fileHandleForWriting.close()
        }
    }

    private func throwIfStopped() throws { if let value = lock.withLock({ stopReason }) { throw value } }
    private func hasStopReason() -> Bool { lock.withLock { stopReason != nil } }
    private func hasReceivedBasic() -> Bool { lock.withLock { hasBasic } }
    private func currentDetailActive() -> Bool { lock.withLock { detailActive } }
    private func currentStageSnapshot() -> SSHConnectionStage { lock.withLock { stage } }
    private func currentKeychainWarning() -> Bool { lock.withLock { keychainWarning } }
}
#endif
