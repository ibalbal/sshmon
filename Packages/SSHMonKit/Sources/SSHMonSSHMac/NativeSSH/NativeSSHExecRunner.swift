#if os(macOS)
import Darwin
import Foundation
import SSHMonCore

final class NativeSSHExecRunner: SSHCancelable, @unchecked Sendable {
    private let configuration: SSHConnectionConfiguration
    private let netdURL: URL
    private let controlSocket: String
    private let script: String
    private let timeout: TimeInterval
    private let credentialStore: any CredentialsStoring
    private let client: NativeSSHClient
    private let promptBridge: NativeSSHClient.PromptBridge

    private let process = Process()
    private let lock = NSLock()
    private var stopReason: SSHError?
    private var started = false
    private let stdout = BoundedExecData()
    private let stderr = BoundedExecData()

    init(
        configuration: SSHConnectionConfiguration,
        netdURL: URL,
        controlSocket: String,
        script: String,
        timeout: TimeInterval,
        credentialStore: any CredentialsStoring,
        interaction: @escaping SSHInteraction,
        clientOverride: NativeSSHClient? = nil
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
        self.script = script
        self.timeout = timeout
        self.credentialStore = credentialStore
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

    func prepareTicket() async throws -> String {
        try throwIfStopped()
        promptBridge.start()
        do {
            let ticketResponse = try await client.createSessionTicket(
                kind: "exec",
                configuration: configuration,
                script: script,
                promptSessionID: promptBridge.sessionID,
                credentialStore: credentialStore,
                timeoutSeconds: max(5, min(600, Int(timeout.rounded(.up))))
            )
            try throwIfStopped()
            guard !ticketResponse.ticket.isEmpty else {
                throw SSHError.localPreparationFailed("内建 SSH 引擎未返回有效执行票据。")
            }
            return ticketResponse.ticket
        } catch {
            promptBridge.stop()
            if let sshError = error as? SSHError { throw sshError }
            throw SSHError.localPreparationFailed(error.localizedDescription)
        }
    }

    func execute(ticket: String) throws -> SSHCommandResult {
        defer { promptBridge.stop(); terminateIfRunning() }
        process.executableURL = netdURL
        process.arguments = [
            "ssh-exec",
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
        process.standardInput = FileHandle.nullDevice

        let output = Pipe()
        let errorPipe = Pipe()
        let outRead = output.fileHandleForReading
        let errRead = errorPipe.fileHandleForReading
        process.standardOutput = output
        process.standardError = errorPipe

        lock.lock()
        if let reason = stopReason {
            lock.unlock()
            try? output.fileHandleForWriting.close(); try? outRead.close()
            try? errorPipe.fileHandleForWriting.close(); try? errRead.close()
            throw reason
        }
        do {
            try process.run()
            started = true
        } catch let launchError {
            lock.unlock()
            try? output.fileHandleForWriting.close(); try? outRead.close()
            try? errorPipe.fileHandleForWriting.close(); try? errRead.close()
            throw SSHError.localPreparationFailure(launchError)
        }
        lock.unlock()

        try? output.fileHandleForWriting.close()
        try? errorPipe.fileHandleForWriting.close()

        let readers = DispatchGroup()
        for (handle, destination) in [(outRead, stdout), (errRead, stderr)] {
            readers.enter()
            DispatchQueue.global(qos: .utility).async { [weak self] in
                defer { try? handle.close(); readers.leave() }
                while let data = SSHStreamPipe.readChunk(from: handle, maxBytes: 16_384) {
                    if !destination.append(data) {
                        self?.cancel(reason: .outputLimitExceeded)
                        break
                    }
                }
            }
        }

        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + timeout)
        timer.setEventHandler { [weak self] in self?.cancel(reason: .timedOut) }
        timer.resume()

        process.waitUntilExit()
        timer.cancel()
        _ = readers.wait(timeout: .now() + 2)

        lock.lock()
        let reason = stopReason
        lock.unlock()
        if let reason { throw reason }
        if let bridgeReason = promptBridge.cancellationReason { throw bridgeReason }

        let cleanOutput = promptBridge.redact(stdout.string)
        var cleanError = promptBridge.redact(stderr.string)
        if process.terminationStatus == 255 {
            throw NativeSSHErrorClassifier.classify(stderr: cleanError)
        }
        if process.terminationStatus == 0 && !promptBridge.persistSavedCredentials() {
            cleanError += "\n凭据未能保存到钥匙串，本次连接不受影响。"
        }
        return SSHCommandResult(
            standardOutput: cleanOutput,
            standardError: cleanError,
            exitCode: process.terminationStatus
        )
    }

    func cancel(reason: SSHError) {
        lock.lock()
        if stopReason == nil { stopReason = reason }
        lock.unlock()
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

    private func throwIfStopped() throws {
        lock.lock(); let value = stopReason; lock.unlock()
        if let value { throw value }
    }
}

private final class BoundedExecData: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = Data()

    func append(_ data: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard bytes.count + data.count <= 1_048_576 else { return false }
        bytes.append(data)
        return true
    }

    var string: String {
        lock.lock(); defer { lock.unlock() }
        return String(decoding: bytes, as: UTF8.self)
    }
}
#endif
