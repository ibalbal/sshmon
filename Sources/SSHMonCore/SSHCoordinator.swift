import Foundation
import Darwin
import CryptoKit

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

enum SSHArguments {
    static func validate(_ value: SSHConnectionConfiguration) throws {
        if value.jumpChannelID != nil && value.peerNodeID != nil {
            throw SSHError.invalidConfiguration("不能同时绑定 SSH 跳板通道与组网设备通道。")
        }
        if let id = value.jumpChannelID {
            guard let jump = value.jumpHost, jump.id == id else { throw SSHError.invalidConfiguration("跳板通道不存在，请重新选择通道。") }
            guard let username = value.username, !username.isEmpty else { throw SSHError.invalidConfiguration("通过跳板连接时请输入目标服务器用户名。") }
            try validate(jump.configuration())
        } else if value.jumpHost != nil { throw SSHError.invalidConfiguration("跳板通道标识不匹配。") }
        if let peerNodeID = value.peerNodeID {
            guard MeshNodeIDValidator.isValid(peerNodeID) else {
                throw SSHError.invalidConfiguration("组网节点标识格式无效。")
            }
            guard let username = value.username, !username.isEmpty else {
                throw SSHError.invalidConfiguration("通过组网设备连接时请输入目标服务器用户名。")
            }
        }
        guard !value.host.isEmpty, value.host.utf8.count <= 253,
              !value.host.hasPrefix("-"), !value.host.contains(where: { $0.isWhitespace || $0.isNewline }),
              value.host.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }),
              value.host.unicodeScalars.allSatisfy({
                  CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-:[]%").contains($0)
              }) else {
            throw SSHError.invalidConfiguration("请输入完整主机地址或 SSH Host 别名。")
        }
        if let username = value.username {
            guard !username.isEmpty, !username.hasPrefix("-"), username.utf8.count <= 128,
                  username.unicodeScalars.allSatisfy({ CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-\\").contains($0) }) else {
                throw SSHError.invalidConfiguration("SSH 用户名格式无效。")
            }
        }
        if let port = value.port, !(1...65535).contains(port) { throw SSHError.invalidConfiguration("端口范围为 1–65535。") }
        guard (5...300).contains(value.connectionTimeoutSeconds) else { throw SSHError.invalidConfiguration("SSH 超时应为 5–300 秒。") }
        if value.authentication == .privateKey && (value.identityFile?.isEmpty ?? true) {
            throw SSHError.invalidConfiguration("请选择 SSH 私钥文件。")
        }
        if let path = value.identityFile, path.contains("\0") || path.contains("\n") || path.contains("\r") {
            throw SSHError.invalidConfiguration("私钥路径无效。")
        }
    }

    static func hostKeyAlias(_ value: SSHConnectionConfiguration) -> String? {
        if value.jumpChannelID != nil || value.identifier.hasPrefix("jump:") {
            let scope = [(value.jumpChannelID?.uuidString ?? "jump"), value.identifier, value.host, String(value.port ?? 22)].joined(separator: "\0")
            return "sshmon-" + SHA256.hash(data: Data(scope.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        if let peerNodeID = value.peerNodeID {
            let scope = ["peer:" + peerNodeID, value.identifier, value.host, String(value.port ?? 22)].joined(separator: "\0")
            return "sshmon-" + SHA256.hash(data: Data(scope.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        return nil
    }

    static func meshProxyCommand(_ value: SSHConnectionConfiguration) -> String {
        guard let peerNodeID = value.peerNodeID,
              MeshNodeIDValidator.isValid(peerNodeID),
              let netdPath = value.netdURL?.path, !netdPath.isEmpty,
              let controlSocket = value.meshControlSocket, !controlSocket.isEmpty,
              !netdPath.contains(where: { $0 == "\0" || $0 == "\n" || $0 == "\r" }),
              !controlSocket.contains(where: { $0 == "\0" || $0 == "\n" || $0 == "\r" }) else {
            return "/usr/bin/false"
        }
        func shellQuote(_ literal: String) -> String {
            "'" + literal.replacingOccurrences(of: "%", with: "%%").replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        return "\(shellQuote(netdPath)) dial-tcp --control-socket \(shellQuote(controlSocket)) --peer \(shellQuote(peerNodeID)) --target '%h:%p'"
    }

    static func directDialProxyCommand(_ value: SSHConnectionConfiguration) -> String? {
        guard value.bypassTUN,
              let netdPath = value.netdURL?.path, !netdPath.isEmpty,
              !netdPath.contains(where: { $0 == "\0" || $0 == "\n" || $0 == "\r" }) else {
            return nil
        }
        func shellQuote(_ literal: String) -> String {
            "'" + literal.replacingOccurrences(of: "%", with: "%%").replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        let timeout = max(5, min(300, value.connectionTimeoutSeconds))
        return "\(shellQuote(netdPath)) direct-dial --target '%h:%p' --timeout \(timeout)"
    }

    static func make(_ value: SSHConnectionConfiguration) -> [String] {
        var arguments = ["-T", "-o", "BatchMode=no", "-o", "StrictHostKeyChecking=ask",
                         "-o", "NumberOfPasswordPrompts=1", "-o", "ConnectTimeout=\(value.connectionTimeoutSeconds)",
                         "-o", "IPQoS=none", "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=2",
                         "-o", "ControlMaster=no", "-o", "ControlPath=none", "-o", "ControlPersist=no",
                         "-o", "ForwardAgent=no", "-o", "ForwardX11=no", "-o", "ClearAllForwardings=yes",
                         "-o", "PermitLocalCommand=no", "-o", "ForkAfterAuthentication=no", "-o", "LogLevel=ERROR"]
        let appKnownHosts = value.knownHostsPath.map { URL(fileURLWithPath: $0) } ?? SSHKnownHostsStore.defaultKnownHostsURL
        arguments += ["-o", "UserKnownHostsFile=" + SSHKnownHostsStore.optionValue(appFile: appKnownHosts, includeUserDefault: value.knownHostsPath == nil)]
        if !value.usesSSHConfig || value.jumpChannelID != nil || value.peerNodeID != nil { arguments += ["-F", "/dev/null"] }
        if value.jumpChannelID != nil {
            // No authenticated jump master means no network fallback.
            arguments += ["-o", "ProxyCommand=" + (value.jumpProxyCommand ?? "/usr/bin/false"), "-o", "ProxyJump=none"]
        } else if value.peerNodeID != nil {
            // Missing netd or control socket must fail closed, never fall back to local LAN.
            arguments += ["-o", "ProxyCommand=" + meshProxyCommand(value), "-o", "ProxyJump=none"]
        } else if let directProxy = directDialProxyCommand(value) {
            // Bypass local TUN proxy on the outer SSH TCP socket only; never affects remote shell network.
            arguments += ["-o", "ProxyCommand=" + directProxy, "-o", "ProxyJump=none"]
        }
        if let alias = hostKeyAlias(value) {
            arguments += ["-o", "HostKeyAlias=" + alias]
        }
        if !value.allowsAuthenticationInteraction {
            // Let only our query-scoped silent Keychain reader provide secrets
            // through askpass. Do not let Apple's ssh independently open UI.
            arguments += ["-o", "UseKeychain=no", "-o", "AddKeysToAgent=no"]
        }
        if let username = value.username { arguments += ["-l", username] }
        if let port = value.port { arguments += ["-p", String(port)] }
        switch value.authentication {
        case .automatic: break
        case .password:
            arguments += ["-o", "PubkeyAuthentication=no", "-o", "PreferredAuthentications=password,keyboard-interactive"]
        case .privateKey:
            arguments += ["-o", "PreferredAuthentications=publickey", "-o", "IdentitiesOnly=yes"]
        }
        if let path = value.identityFile, !path.isEmpty {
            arguments += ["-i", NSString(string: path).expandingTildeInPath]
        }
        // Only the fixed command crosses the remote shell boundary. Script bytes
        // travel over stdin, never via string interpolation of host/user input.
        arguments += ["-o", "RemoteCommand=none", value.host, "LC_ALL=C sh -s"]
        return arguments
    }

    static func monitorMaster(_ value: SSHConnectionConfiguration, controlPath: String) -> [String] {
        let options = Array(make(value).dropLast(4)).map {
            switch $0 {
            case "ControlMaster=no": return "ControlMaster=yes"
            case "ControlPath=none": return "ControlPath=" + controlPath
            default: return $0
            }
        }
        // Adding -M after ControlMaster=yes switches OpenSSH to "ask" mode.
        // That prompts for every mux channel and can reject collector sessions.
        return options + ["-N", value.host]
    }

    /// Interactive terminal and jump masters tolerate brief Wi-Fi/VPN/NAT jitter (300s)
    /// while keeping TCP keepalives active so NAT tables never silently drop idle sessions.
    static func interactiveMaster(_ value: SSHConnectionConfiguration, controlPath: String) -> [String] {
        let options = Array(make(value).dropLast(4)).map {
            switch $0 {
            case "ControlMaster=no": return "ControlMaster=yes"
            case "ControlPath=none": return "ControlPath=" + controlPath
            case "ServerAliveInterval=15": return "ServerAliveInterval=20"
            case "ServerAliveCountMax=2": return "ServerAliveCountMax=15"
            default: return $0
            }
        }
        return options + ["-o", "TCPKeepAlive=yes", "-N", value.host]
    }

    static func monitorSession(_ value: SSHConnectionConfiguration, controlPath: String) -> [String] {
        var muxOnly = value
        muxOnly.jumpProxyCommand = "/usr/bin/false"
        muxOnly.netdURL = nil
        muxOnly.meshControlSocket = nil
        muxOnly.bypassTUN = false
        let options = Array(make(muxOnly).dropLast(4)).map {
            switch $0 {
            case "BatchMode=no": return "BatchMode=yes"
            case "ControlPath=none": return "ControlPath=" + controlPath
            case "StrictHostKeyChecking=ask": return "StrictHostKeyChecking=yes"
            default: return $0
            }
        }
        // A missing master must fail closed instead of authenticating again.
        // ProxyCommand must precede ProxyJump, including "none": OpenSSH keeps
        // the first of those directives and otherwise ignores our false proxy.
        return options + ["-o", "ProxyCommand=/usr/bin/false", "-o", "ProxyJump=none",
                          "-o", "RemoteCommand=none", value.host, "LC_ALL=C sh -s"]
    }
}

final class SSHAuthenticationBroker: @unchecked Sendable {
    private let configuration: SSHConnectionConfiguration
    private let store: any CredentialsStoring
    private let interaction: SSHInteraction
    private let lock = NSLock()
    private let persistenceLock = NSLock()
    private var persistenceClosed = false
    private var cancelled = false
    private var secrets: [String] = []
    private var usedStoredReferences: Set<String> = []
    private var pendingSaves: [String: String] = [:]
    private var cancellationHandler: (@Sendable (SSHError) -> Void)?

    init(configuration: SSHConnectionConfiguration, store: any CredentialsStoring, interaction: @escaping SSHInteraction) {
        self.configuration = configuration; self.store = store; self.interaction = interaction
    }

    func stop() { lock.lock(); cancelled = true; lock.unlock() }
    func setCancellationHandler(_ handler: @escaping @Sendable (SSHError) -> Void) {
        lock.lock(); cancellationHandler = handler; lock.unlock()
    }
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }

    func handle(_ wire: SSHAskpassRequest) -> SSHAskpassReply {
        if isCancelled || wire.hint == "none" { return SSHAskpassReply(value: nil) }
        // OpenSSH may use HostKeyAlias in authentication prompts. Keep the
        // trust namespace internal while displaying/matching the real endpoint.
        let displayPrompt = SSHArguments.hostKeyAlias(configuration).map {
            wire.prompt.replacingOccurrences(of: $0, with: configuration.host)
        } ?? wire.prompt
        let parsed = HostTrust.request(prompt: displayPrompt, hint: wire.hint)
        let request = SSHAuthenticationRequest(id: parsed.id, kind: parsed.kind, prompt: clean(displayPrompt),
                                               fingerprint: parsed.fingerprint,
                                               target: (configuration.identifier.hasPrefix("jump:") ? "跳板 · " : "") + (configuration.username.map { "\($0)@\(configuration.host)" } ?? configuration.host), isJumpHost: configuration.identifier.hasPrefix("jump:"))
        // Unknown host confirmation without a SHA256 fingerprint is never approved.
        if request.kind == .hostTrust && request.fingerprint == nil { return SSHAskpassReply(value: nil) }
        let reference = SSHCredentialReference.make(configuration, prompt: wire.prompt)
        if request.canRemember && configuration.useSavedCredentials {
            lock.lock(); let alreadyUsed = usedStoredReferences.contains(reference)
            usedStoredReferences.insert(reference); lock.unlock()
            if !alreadyUsed, let saved = try? store.read(reference: reference), validSecret(saved) {
                rememberTransient(saved)
                return SSHAskpassReply(value: saved)
            }
        }
        let responseBox = SSHResponseBox()
        let semaphore = DispatchSemaphore(value: 0)
        let task = Task { [interaction] in
            let response = await interaction(request)
            responseBox.set(response); semaphore.signal()
        }
        let limit = Date().addingTimeInterval(120)
        while semaphore.wait(timeout: .now() + 0.1) == .timedOut {
            if isCancelled || Date() > limit { task.cancel(); return SSHAskpassReply(value: nil) }
        }
        guard !isCancelled else { return SSHAskpassReply(value: nil) }
        switch responseBox.value {
        case .approveHost:
            return SSHAskpassReply(value: request.kind == .hostTrust && request.fingerprint != nil ? "yes" : nil)
        case .provide(let secret, let remember):
            guard request.kind != .hostTrust, validSecret(secret) else { return SSHAskpassReply(value: nil) }
            rememberTransient(secret)
            if remember && request.canRemember {
                lock.lock(); pendingSaves[reference] = secret; lock.unlock()
            }
            return SSHAskpassReply(value: secret)
        case .cancel, .requireUserInteraction:
            lock.lock(); cancelled = true; let handler = cancellationHandler; lock.unlock()
            let reason: SSHError = if case .requireUserInteraction = responseBox.value { .authenticationRequired } else { .cancelled }
            handler?(reason)
            return SSHAskpassReply(value: nil)
        }
    }

    func redact(_ input: String) -> String {
        lock.lock(); let current = secrets; lock.unlock()
        return current.filter { !$0.isEmpty }.sorted { $0.count > $1.count }.reduce(clean(input)) {
            $0.replacingOccurrences(of: $1, with: "[凭据已隐藏]")
        }
    }

    func persistAfterAuthentication() -> Bool {
        persistenceLock.lock(); defer { persistenceLock.unlock() }
        guard !persistenceClosed else { return true }
        lock.lock(); let saves = pendingSaves; pendingSaves.removeAll(); lock.unlock()
        var succeeded = true
        for (reference, secret) in saves {
            do { try store.save(secret, reference: reference) } catch { succeeded = false }
        }
        return succeeded
    }

    /// Completion fence: callers awaiting run()/monitor() may safely delete a
    /// credential after return without a late reader re-saving it afterwards.
    func finishPersistence() {
        persistenceLock.lock(); defer { persistenceLock.unlock() }
        persistenceClosed = true
        lock.lock(); pendingSaves.removeAll(); lock.unlock()
    }

    func clearTransientSecrets() {
        lock.lock()
        secrets.removeAll()
        lock.unlock()
    }

    private func validSecret(_ value: String) -> Bool {
        value.utf8.count <= 1_023 && !value.contains("\n") && !value.contains("\r") && !value.contains("\0")
    }

    private func rememberTransient(_ value: String) {
        guard !value.isEmpty else { return }
        lock.lock(); if !secrets.contains(value) { secrets.append(value) }; lock.unlock()
    }
    private func clean(_ input: String) -> String { SSHOutputSanitizer.clean(input) }
}

enum SSHCredentialReference {
    static func prefix(_ configuration: SSHConnectionConfiguration) -> String {
        serverPrefix(configuration) + legacyPrefix(configuration)
    }

    static func serverPrefix(_ configuration: SSHConnectionConfiguration) -> String {
        let scope = configuration.peerNodeID.map { configuration.identifier + "\0peer:" + $0 } ?? configuration.identifier
        return "v2:" + SHA256.hash(data: Data(scope.utf8)).map { String(format: "%02x", $0) }.joined() + ":"
    }

    static func legacyPrefix(_ configuration: SSHConnectionConfiguration) -> String {
        var context = [configuration.identifier, configuration.host, configuration.username ?? "",
                     String(configuration.port ?? 22), configuration.authentication.rawValue,
                     configuration.identityFile ?? "", String(configuration.usesSSHConfig)]
        if let jump = configuration.jumpHost {
            context += [jump.id.uuidString, jump.host, String(jump.port), jump.username, jump.authentication.rawValue, jump.identityFile]
        }
        if let peerNodeID = configuration.peerNodeID {
            context += ["peer:" + peerNodeID]
        }
        let value = context.joined(separator: "\0")
        return SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined() + ":"
    }

    static func make(_ configuration: SSHConnectionConfiguration, prompt: String) -> String {
        prefix(configuration) + SHA256.hash(data: Data(prompt.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

private final class SSHResponseBox: @unchecked Sendable {
    private let lock = NSLock()
    private var response: SSHAuthenticationResponse = .cancel
    func set(_ value: SSHAuthenticationResponse) { lock.lock(); response = value; lock.unlock() }
    var value: SSHAuthenticationResponse { lock.lock(); defer { lock.unlock() }; return response }
}

public enum SSHOutputSanitizer {
    private static let ansiRegex = try! NSRegularExpression(pattern: "\u{001B}\\[[0-?]*[ -/]*[@-~]")
    public static func clean(_ input: String) -> String {
        if input.utf8.allSatisfy({ ($0 >= 0x20 && $0 != 0x7F) || $0 == 0x0A || $0 == 0x09 }) {
            return input
        }
        let stripped: String
        if input.utf8.contains(0x1B) {
            let range = NSRange(input.startIndex..., in: input)
            stripped = ansiRegex.stringByReplacingMatches(in: input, range: range, withTemplate: "")
        } else {
            stripped = input
        }
        return String(String.UnicodeScalarView(stripped.unicodeScalars.filter {
            $0 == "\n" || $0 == "\t" || !CharacterSet.controlCharacters.contains($0)
        }))
    }
}

protocol SSHCancelable: AnyObject, Sendable { func cancel(reason: SSHError) }

private final class SSHProcessRunner: SSHCancelable, @unchecked Sendable {
    private let configuration: SSHConnectionConfiguration
    private let jump: SSHJumpTransport?
    private let process = Process()
    private let broker: SSHAuthenticationBroker
    private var server: SSHAskpassServer!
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
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = SSHArguments.make(configuration)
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
        defer { jump?.cancel(); broker.stop(); server.stop(); broker.finishPersistence() }
        if let jump {
            var prepared = configuration
            prepared.jumpProxyCommand = try jump.prepare(target: configuration)
            process.arguments = SSHArguments.make(prepared)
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
        broker.stop(); server.stop()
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
