import Foundation
import Darwin

/// An authenticated transport owned by one interactive terminal. Its mux socket
/// is private to this connection and never shared with the metric collectors.
public final class SSHInteractiveConnection: @unchecked Sendable {
    public struct Launch: Sendable {
        public let arguments: [String]
        public let environment: [String]
        public let credentialWarning: Bool
    }

    private let configuration: SSHConnectionConfiguration
    private let master = Process()
    private let broker: SSHAuthenticationBroker
    private let server: SSHAskpassServer
    private let controlPath: String
    private let jump: SSHJumpTransport?
    private let lock = NSLock()
    private var stopped = false
    private var stopReason: SSHError = .cancelled
    private var started = false
    private var diagnostic = Data()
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
        controlPath = server.directory.appendingPathComponent("terminal").path
        _ = try SSHLocalWire.address(controlPath)
        master.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        master.arguments = SSHArguments.monitorMaster(configuration, controlPath: controlPath)
        var environment = ProcessInfo.processInfo.environment
        environment["LC_ALL"] = "C"
        environment["SSH_ASKPASS"] = helperURL.path
        environment["SSH_ASKPASS_REQUIRE"] = "force"
        environment["SERVERMONITOR_ASKPASS_SOCKET"] = server.socketPath
        environment["SERVERMONITOR_ASKPASS_TOKEN"] = server.token
        environment["SERVERMONITOR_ASKPASS_SERVER_PID"] = String(getpid())
        master.environment = environment
        master.standardInput = FileHandle.nullDevice
        master.standardOutput = FileHandle.nullDevice
        broker.setCancellationHandler { [weak self] reason in self?.cancel(reason: reason) }
    }

    public func connect() async throws -> Launch {
        try await withTaskCancellationHandler {
            try await Task.detached(priority: .userInitiated) { [self] in try authenticate() }.value
        } onCancel: { self.cancel() }
    }

    func authenticate() throws -> Launch {
        do {
            let appKnownHosts = configuration.knownHostsPath.map { URL(fileURLWithPath: $0) } ?? SSHKnownHostsStore.defaultKnownHostsURL
            SSHKnownHostsStore.ensurePrepared(at: appKnownHosts)
            if let jump {
                var prepared = configuration
                prepared.jumpProxyCommand = try jump.prepare(target: configuration)
                master.arguments = SSHArguments.monitorMaster(prepared, controlPath: controlPath)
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
                while let bytes = try? errRead.read(upToCount: 16_384), !bytes.isEmpty {
                    guard let self else { break }
                    self.lock.lock()
                    if self.diagnostic.count < 32_768 { self.diagnostic.append(bytes.prefix(32_768 - self.diagnostic.count)) }
                    self.lock.unlock()
                }
            }
            let deadline = Date().addingTimeInterval(SSHTimeoutPolicy(seconds: configuration.connectionTimeoutSeconds).authenticationDeadline)
            while !FileManager.default.fileExists(atPath: controlPath) {
                try checkCancellation()
                if !master.isRunning {
                    _ = errorReader.wait(timeout: .now() + 0.3)
                    throw HostTrust.failure(for: errorText())
                }
                guard Date() < deadline else { throw SSHError.timedOut }
                Thread.sleep(forTimeInterval: 0.04)
            }
            try checkCancellation()
            // OpenSSH creates the mux listener only after successful authentication.
            guard master.isRunning else { throw SSHError.connectionFailed }
            let warning = !broker.persistAfterAuthentication() || jump?.credentialWarning == true
            var environment = ProcessInfo.processInfo.environment
            for key in Array(environment.keys) where key.hasPrefix("SERVERMONITOR_ASKPASS_") || key == "SSH_ASKPASS" {
                environment.removeValue(forKey: key)
            }
            environment["SSH_ASKPASS_REQUIRE"] = "never"
            environment["TERM"] = "xterm-256color"
            environment["COLORTERM"] = "truecolor"
            environment["LANG"] = "en_US.UTF-8"
            return Launch(arguments: SSHArguments.interactiveSession(configuration, controlPath: controlPath),
                          environment: environment.map { "\($0.key)=\($0.value)" }, credentialWarning: warning)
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

    private func errorText() -> String {
        lock.lock(); defer { lock.unlock() }
        return String(decoding: diagnostic, as: UTF8.self)
    }

    private func checkCancellation() throws {
        lock.lock(); defer { lock.unlock() }
        if stopped { throw stopReason }
    }

    /// Closing a terminal owns teardown; hiding it does not end the remote shell.
    public func cancel(reason: SSHError = .cancelled) {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        stopped = true; stopReason = reason
        let running = started && master.isRunning
        lock.unlock()
        jump?.cancel()
        broker.stop(); server.stop(); broker.finishPersistence()
        if running {
            master.terminate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) { [master] in
                if master.isRunning { _ = Darwin.kill(master.processIdentifier, SIGKILL) }
            }
        }
    }

    deinit { cancel() }

    func forwardingCommand(to target: SSHConnectionConfiguration) -> String {
        SSHArguments.jumpForwardingCommand(jump: configuration, controlPath: controlPath, target: target)
    }
}

/// One independently authenticated jump master per monitor/terminal transport.
final class SSHJumpTransport: @unchecked Sendable {
    private let connection: SSHInteractiveConnection
    private(set) var credentialWarning = false
    private init(connection: SSHInteractiveConnection) { self.connection = connection }
    static func make(configuration: SSHConnectionConfiguration, helperURL: URL, credentialStore: any CredentialsStoring,
                     interaction: @escaping SSHInteraction) throws -> SSHJumpTransport? {
        guard let jump = configuration.jumpHost else { return nil }
        let endpoint = jump.configuration(useSavedCredentials: configuration.jumpUsesSavedCredentials ?? configuration.useSavedCredentials,
            allowsInteraction: configuration.allowsAuthenticationInteraction, timeout: configuration.connectionTimeoutSeconds)
        return SSHJumpTransport(connection: try SSHInteractiveConnection(configuration: endpoint, helperURL: helperURL,
            credentialStore: credentialStore, interaction: interaction))
    }
    func prepare(target: SSHConnectionConfiguration) throws -> String {
        do { credentialWarning = try connection.authenticate().credentialWarning; return connection.forwardingCommand(to: target) }
        catch let error as SSHConnectionFailure {
            throw SSHConnectionFailure(reason: error.reason, stage: .jumpAuthentication, redactedDiagnostic: error.diagnostic)
        } catch let error as SSHError {
            if error == .cancelled { throw error }
            throw SSHConnectionFailure(reason: error, stage: .jumpAuthentication, redactedDiagnostic: "")
        }
    }
    func cancel() { connection.cancel() }
}

extension SSHArguments {
    static func interactiveSession(_ value: SSHConnectionConfiguration, controlPath: String) -> [String] {
        // Reuse the existing fail-closed mux options; never silently fall back to
        // a different connection or send a collector command into a user's shell.
        Array(monitorSession(value, controlPath: controlPath).dropLast()).map { $0 == "-T" ? "-tt" : $0 }
    }
}

extension ServerDefinition {
    public func sshConfiguration(useSavedCredentials: Bool = true, allowsAuthenticationInteraction: Bool = true, jumpHost: SSHJumpChannel? = nil) -> SSHConnectionConfiguration {
        let method: SSHAuthenticationMethod
        switch authentication { case .password: method = .password; case .privateKey: method = .privateKey; case .agent: method = .automatic }
        var result = SSHConnectionConfiguration(identifier: id.uuidString, host: host,
            username: username.isEmpty ? nil : username, port: usesSSHConfig && jumpChannelID == nil && port == 22 ? nil : port,
            authentication: method, identityFile: privateKeyPath.isEmpty ? nil : privateKeyPath,
            usesSSHConfig: usesSSHConfig, useSavedCredentials: useSavedCredentials,
            allowsAuthenticationInteraction: allowsAuthenticationInteraction, connectionTimeoutSeconds: connectionTimeoutSeconds)
        result.jumpChannelID = jumpChannelID; result.jumpHost = jumpHost
        return result
    }
}


extension SSHArguments {
    static func jumpForwardingCommand(jump: SSHConnectionConfiguration, controlPath: String, target: SSHConnectionConfiguration) -> String {
        let destination = "[\(target.host)]:\(target.port ?? 22)"
        let words = ["/usr/bin/ssh", "-F", "/dev/null", "-T", "-o", "BatchMode=yes",
                     "-o", "ProxyCommand=/usr/bin/false", "-o", "ProxyJump=none", "-o", "ControlMaster=no",
                     "-S", controlPath.replacingOccurrences(of: "%", with: "%%"), "-o", "ControlPersist=no", "-o", "ClearAllForwardings=yes",
                     "-o", "ForwardAgent=no", "-W", destination, "-p", String(jump.port ?? 22),
                     "-l", jump.username ?? "", jump.host]
        // ProxyCommand is interpreted by OpenSSH, then a shell. Escape both.
        return words.map { "'" + $0.replacingOccurrences(of: "%", with: "%%").replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " ")
    }
}
