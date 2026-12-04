#if os(macOS)
import Darwin
import Foundation
import SSHMonCore

final class SSHProcessRunner: SSHCancelable, @unchecked Sendable {
    private let configuration: SSHConnectionConfiguration
    private let jump: SSHJumpTransport?
    private let process = Process()
    private let broker: SSHAuthenticationBroker
    private var server: SSHAskpassServer!
    private var ephemeralAgent: SSHEphemeralAgentServer?
    private let script: Data
    private let timeout: TimeInterval
    private let lock = NSLock()
    private var stopReason: SSHError?
    private var started = false
    private let stdout = SSHBoundedData()
    private let stderr = SSHBoundedData()

    init(configuration: SSHConnectionConfiguration, helperURL: URL, script: String,
         timeout: TimeInterval, credentialStore: any CredentialsStoring, interaction: @escaping SSHInteraction) throws {
        self.script = Data(script.utf8); self.timeout = timeout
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
        } catch {
            server.stop()
            throw error
        }
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = SSHArguments.make(
            configuration,
            ephemeralAgentSocketPath: ephemeralAgent?.socketPath
        )
        var environment = ProcessInfo.processInfo.environment
        environment["SSH_ASKPASS"] = helperURL.path
        environment["SSH_ASKPASS_REQUIRE"] = "force"
        environment["SSHMON_ASKPASS_SOCKET"] = server.socketPath
        environment["SSHMON_ASKPASS_TOKEN"] = server.token
        environment["SSHMON_ASKPASS_SERVER_PID"] = String(getpid())
        environment["LC_ALL"] = "C"
        process.environment = environment
        broker.setCancellationHandler { [weak self] reason in self?.cancel(reason: reason) }
    }

    func execute() throws -> SSHCommandResult {
        defer { jump?.cancel(); ephemeralAgent?.stop(); broker.stop(); server.stop(); broker.finishPersistence() }
        if let jump {
            var prepared = configuration
            prepared.jumpProxyCommand = try jump.prepare(target: configuration)
            process.arguments = SSHArguments.make(
                prepared,
                ephemeralAgentSocketPath: ephemeralAgent?.socketPath
            )
        }
        let output = Pipe(); let error = Pipe(); let input = Pipe()
        let outRead = output.fileHandleForReading, errRead = error.fileHandleForReading
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        process.standardOutput = output; process.standardError = error; process.standardInput = input
        lock.lock()
        if let reason = stopReason {
            lock.unlock()
            try? output.fileHandleForWriting.close(); try? error.fileHandleForWriting.close()
            try? outRead.close(); try? errRead.close()
            try? input.fileHandleForReading.close(); try? input.fileHandleForWriting.close()
            throw reason
        }
        do {
            try process.run()
            started = true
        } catch let launchError {
            lock.unlock()
            try? output.fileHandleForWriting.close(); try? error.fileHandleForWriting.close()
            try? outRead.close(); try? errRead.close()
            try? input.fileHandleForReading.close(); try? input.fileHandleForWriting.close()
            throw SSHError.localPreparationFailure(launchError)
        }
        lock.unlock()
        // Release parent copies of child-side pipe ends so process exit delivers EOF immediately.
        try? output.fileHandleForWriting.close()
        try? error.fileHandleForWriting.close()
        try? input.fileHandleForReading.close()
        server.start(sshPID: process.processIdentifier)
        let readers = DispatchGroup()
        for (handle, destination) in [(outRead, stdout), (errRead, stderr)] {
            readers.enter()
            DispatchQueue.global(qos: .utility).async { [weak self] in
                defer { try? handle.close(); readers.leave() }
                while let data = SSHStreamPipe.readChunk(from: handle, maxBytes: 16_384) {
                    if !destination.append(data) { self?.cancel(reason: .outputLimitExceeded); break }
                }
            }
        }
        DispatchQueue.global(qos: .utility).async { [script] in
            try? input.fileHandleForWriting.write(contentsOf: script)
            try? input.fileHandleForWriting.close()
        }
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + timeout)
        timer.setEventHandler { [weak self] in self?.cancel(reason: .timedOut) }
        timer.resume()
        process.waitUntilExit()
        timer.cancel()
        server.stop(); broker.stop()
        // Readers are bounded. SSH closes descriptors on exit; give EOF delivery
        // a short grace period rather than waiting forever on a hostile descendant.
        _ = readers.wait(timeout: .now() + 2)
        lock.lock(); let reason = stopReason; lock.unlock()
        if let reason { throw reason }
        let cleanOutput = broker.redact(stdout.string)
        var cleanError = broker.redact(stderr.string)
        if process.terminationStatus == 255 { throw HostTrust.failure(for: cleanError) }
        if !broker.persistAfterAuthentication() { cleanError += "\n凭据未能保存到钥匙串，本次连接不受影响。" }
        return SSHCommandResult(standardOutput: cleanOutput, standardError: cleanError, exitCode: process.terminationStatus)
    }

    func cancel(reason: SSHError) {
        lock.lock()
        if stopReason == nil { stopReason = reason }
        let shouldTerminate = started && process.isRunning
        lock.unlock()
        broker.stop(); ephemeralAgent?.stop(); server.stop()
        if shouldTerminate {
            process.terminate()
            let proc = process
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
                if proc.isRunning { _ = Darwin.kill(proc.processIdentifier, SIGKILL) }
            }
        }
        jump?.cancel()
    }
}

private final class SSHBoundedData: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = Data()
    func append(_ data: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard bytes.count + data.count <= 1_048_576 else { return false }
        bytes.append(data); return true
    }
    var string: String { lock.lock(); defer { lock.unlock() }; return String(decoding: bytes, as: UTF8.self) }
}
#endif
