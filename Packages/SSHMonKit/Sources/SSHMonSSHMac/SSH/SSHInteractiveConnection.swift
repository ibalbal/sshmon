#if os(macOS)
import Darwin
import Foundation
import SSHMonCore

/// Owns the authenticated OpenSSH master for standalone SFTP and jump setup.
public final class SSHInteractiveConnection: @unchecked Sendable {
    var configuration: SSHConnectionConfiguration
    let master = Process()
    let broker: SSHAuthenticationBroker
    let server: SSHAskpassServer
    let ephemeralAgent: SSHEphemeralAgentServer?
    let controlPath: String
    let jump: SSHJumpTransport?
    let lock = NSLock()
    var stopped = false
    var stopReason: SSHError = .cancelled
    var started = false
    var diagnostic = Data()
    private let errorReader = DispatchGroup()
    public init(configuration: SSHConnectionConfiguration, helperURL: URL,
                credentialStore: any CredentialsStoring = CredentialsStore(),
                interaction: @escaping SSHInteraction) throws {
        try SSHArguments.validate(configuration)
        guard FileManager.default.isExecutableFile(atPath: helperURL.path) else { throw SSHError.helperUnavailable }
        self.configuration = configuration
        jump = try SSHJumpTransport.make(configuration: configuration, helperURL: helperURL, credentialStore: credentialStore, interaction: interaction)
        broker = SSHAuthenticationBroker(configuration: configuration, store: credentialStore, interaction: interaction)
        server = try SSHAskpassServer(helperURL: helperURL) { [broker] in broker.handle($0) }
        do {
            ephemeralAgent = try SSHEphemeralAgentServer.makeIfNeeded(
                configuration: configuration,
                directory: server.directory,
                credentialStore: credentialStore
            )
            controlPath = server.directory.appendingPathComponent("terminal").path
            _ = try SSHLocalWire.address(controlPath)
        } catch {
            server.stop()
            throw error
        }
        master.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        master.arguments = SSHArguments.interactiveMaster(
            configuration,
            controlPath: controlPath,
            ephemeralAgentSocketPath: ephemeralAgent?.socketPath
        )
        var environment = ProcessInfo.processInfo.environment
        environment["LC_ALL"] = "C"
        environment["SSH_ASKPASS"] = helperURL.path
        environment["SSH_ASKPASS_REQUIRE"] = "force"
        environment["SSHMON_ASKPASS_SOCKET"] = server.socketPath
        environment["SSHMON_ASKPASS_TOKEN"] = server.token
        environment["SSHMON_ASKPASS_SERVER_PID"] = String(getpid())
        master.environment = environment
        master.standardInput = FileHandle.nullDevice
        master.standardOutput = FileHandle.nullDevice
        broker.setCancellationHandler { [weak self] reason in self?.cancel(reason: reason) }
    }

    /// Opens the master and returns whether a credential could not be saved.
    public func connect() async throws -> Bool {
        let handshakeScope = configuration.jumpChannelID.map { "jump:\($0.uuidString)" }
            ?? configuration.peerNodeID.map { "peer:\($0)" }
            ?? "direct:\(configuration.host.lowercased())"
        let releaseHandshake: @Sendable () -> Void
        do {
            releaseHandshake = try await SSHHandshakeLimiter.shared.acquire(scope: handshakeScope)
        } catch {
            cancel()
            throw SSHError.cancelled
        }
        defer { releaseHandshake() }
        return try await SSHBlockingExecutor.run(onCancel: { [self] in cancel() }) { [self] in
            try authenticate()
        }
    }

    func overrideJumpProxyCommand(_ proxyCommand: String) {
        lock.withLock {
            configuration.jumpProxyCommand = proxyCommand
            master.arguments = SSHArguments.interactiveMaster(
                configuration,
                controlPath: controlPath,
                ephemeralAgentSocketPath: ephemeralAgent?.socketPath
            )
        }
    }

    func authenticate() throws -> Bool {
        do {
            let appKnownHosts = configuration.knownHostsPath.map { URL(fileURLWithPath: $0) } ?? SSHKnownHostsStore.defaultKnownHostsURL
            SSHKnownHostsStore.ensurePrepared(at: appKnownHosts)
            if let jump {
                var prepared = configuration
                prepared.jumpProxyCommand = try jump.prepare(target: configuration)
                master.arguments = SSHArguments.interactiveMaster(
                    prepared,
                    controlPath: controlPath,
                    ephemeralAgentSocketPath: ephemeralAgent?.socketPath
                )
            }
            let error = Pipe()
            let errRead = error.fileHandleForReading
            master.standardError = error
            lock.lock()
            guard !stopped, !started else {
                lock.unlock()
                try? error.fileHandleForWriting.close(); try? errRead.close()
                throw SSHError.cancelled
            }
            do {
                try master.run()
                started = true
            } catch let launchError {
                lock.unlock()
                try? error.fileHandleForWriting.close(); try? errRead.close()
                throw SSHError.localPreparationFailure(launchError)
            }
            lock.unlock()
            try? error.fileHandleForWriting.close()
            server.start(sshPID: master.processIdentifier)
            let readerGroup = errorReader
            readerGroup.enter()
            DispatchQueue.global(qos: .utility).async { [weak self] in
                defer { try? errRead.close(); readerGroup.leave() }
                while let bytes = SSHStreamPipe.readChunk(from: errRead, maxBytes: 8_192) {
                    guard let self else { break }
                    self.lock.lock()
                    if self.diagnostic.count < 32_768 { self.diagnostic.append(bytes.prefix(32_768 - self.diagnostic.count)) }
                    self.lock.unlock()
                }
            }
            let deadline = Date().addingTimeInterval(SSHTimeoutPolicy(seconds: configuration.connectionTimeoutSeconds).authenticationDeadline)
            var socketPollCount = 0
            while !FileManager.default.fileExists(atPath: controlPath) {
                try checkCancellation()
                if !master.isRunning {
                    _ = errorReader.wait(timeout: .now() + 0.3)
                    throw HostTrust.failure(for: errorText())
                }
                guard Date() < deadline else { throw SSHError.timedOut }
                socketPollCount += 1
                Thread.sleep(forTimeInterval: socketPollCount <= 40 ? 0.005 : 0.02)
            }
            try checkCancellation()
            // OpenSSH creates the mux listener only after successful authentication.
            var ready = false
            for attempt in 0..<5 {
                try checkCancellation()
                guard master.isRunning else { throw SSHError.connectionFailed }
                if try checkMasterReady() { ready = true; break }
                if attempt < 4 { Thread.sleep(forTimeInterval: 0.015) }
            }
            guard ready, master.isRunning else { throw SSHError.connectionFailed }
            let warning = !broker.persistAfterAuthentication() || jump?.credentialWarning == true
            ephemeralAgent?.stop()
            server.stopAccepting()
            broker.clearTransientSecrets()
            return warning
        } catch {
            cancel()
            _ = errorReader.wait(timeout: .now() + 0.3)
            let detail = broker.redact(errorText())
            if let reason = error as? SSHError, reason != .cancelled {
                throw SSHConnectionFailure(reason: reason, stage: .authentication, redactedDiagnostic: detail)
            }
            throw error
        }
    }

    func checkMasterReady() throws -> Bool {
        try checkCancellation()
        let checker = Process()
        checker.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        checker.arguments = ["-F", "/dev/null", "-o", "BatchMode=yes", "-S", controlPath, "-O", "check", configuration.host]
        checker.standardInput = FileHandle.nullDevice
        checker.standardOutput = FileHandle.nullDevice
        checker.standardError = FileHandle.nullDevice
        checker.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C", "SSH_ASKPASS_REQUIRE": "never"]
        let exitSem = DispatchSemaphore(value: 0)
        checker.terminationHandler = { _ in exitSem.signal() }
        do {
            try checker.run()
        } catch {
            checker.terminationHandler = nil
            throw SSHError.localPreparationFailure(error)
        }
        let exited = try Self.waitForProcessExit(checker, timeout: 1.0, exitSemaphore: exitSem) {
            try self.checkCancellation()
        }
        guard exited else { return false }
        return checker.terminationStatus == 0
    }

    func errorText() -> String {
        lock.lock(); defer { lock.unlock() }
        return String(decoding: diagnostic, as: UTF8.self)
    }

    func checkCancellation() throws {
        lock.lock(); defer { lock.unlock() }
        if stopped { throw stopReason }
    }

    public func cancel(reason: SSHError = .cancelled) {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        stopped = true; stopReason = reason
        let running = started && master.isRunning
        lock.unlock()
        broker.stop()
        ephemeralAgent?.stop()
        server.stopAccepting()
        broker.finishPersistence()
        guard running else {
            jump?.cancel()
            server.stop()
            return
        }
        if FileManager.default.fileExists(atPath: controlPath) {
            Self.requestMuxExit(controlPath: controlPath, host: configuration.host)
        }
        if master.isRunning {
            master.terminate()
        }
        if !master.isRunning {
            jump?.cancel()
            server.stop()
            return
        }
        let master = self.master
        let jump = self.jump
        let server = self.server
        DispatchQueue.global(qos: .utility).async {
            let deadline = Date().addingTimeInterval(0.5)
            while master.isRunning && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.02)
            }
            if master.isRunning {
                _ = Darwin.kill(master.processIdentifier, SIGKILL)
            }
            jump?.cancel()
            server.stop()
        }
    }

    private static func waitForProcessExit(
        _ proc: Process,
        timeout: TimeInterval,
        exitSemaphore: DispatchSemaphore,
        cancellationCheck: (() throws -> Void)? = nil
    ) throws -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if let cancellationCheck {
                do {
                    try cancellationCheck()
                } catch {
                    proc.terminate()
                    throw error
                }
            }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 {
                break
            }
            let slice = cancellationCheck != nil ? min(remaining, 0.04) : remaining
            if exitSemaphore.wait(timeout: .now() + slice) == .success {
                return true
            }
        }
        if !proc.isRunning {
            return true
        }
        proc.terminate()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.2) {
            if proc.isRunning { _ = Darwin.kill(proc.processIdentifier, SIGKILL) }
        }
        return false
    }

    private static func requestMuxExit(controlPath: String, host: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        proc.arguments = ["-F", "/dev/null", "-o", "BatchMode=yes", "-S", controlPath, "-O", "exit", host]
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        proc.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C", "SSH_ASKPASS_REQUIRE": "never"]
        let exitSem = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in exitSem.signal() }
        do { try proc.run() } catch { proc.terminationHandler = nil; return }
        _ = try? waitForProcessExit(proc, timeout: 0.2, exitSemaphore: exitSem)
    }

    deinit {
        cancel()
    }

    public func makeSFTPSubsystemProcess() throws -> (process: Process, input: Pipe, output: Pipe, error: Pipe) {
        try checkCancellation()
        guard started, master.isRunning, FileManager.default.fileExists(atPath: controlPath) else {
            throw SSHError.connectionFailed
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        proc.arguments = SSHArguments.sftpSubsystem(configuration, controlPath: controlPath)
        var environment = ProcessInfo.processInfo.environment
        for key in Array(environment.keys) where key.hasPrefix("SSHMON_ASKPASS_") || key == "SSH_ASKPASS" {
            environment.removeValue(forKey: key)
        }
        environment["LC_ALL"] = "C"
        environment["SSH_ASKPASS_REQUIRE"] = "never"
        proc.environment = environment
        let input = Pipe()
        let output = Pipe()
        let err = Pipe()
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        proc.standardInput = input
        proc.standardOutput = output
        proc.standardError = err
        return (proc, input, output, err)
    }

    func forwardingCommand(to target: SSHConnectionConfiguration) -> String {
        SSHArguments.jumpForwardingCommand(jump: configuration, controlPath: controlPath, target: target)
    }
}
#endif
