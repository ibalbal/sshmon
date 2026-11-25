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
    private let needsLocaleNegotiation: Bool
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
    private let rttQueue = DispatchQueue(label: "SSHMon.SSHInteractiveRTTProbe", qos: .utility)
    private var rttProbeProcess: Process?
    private var rttProbeInput: Pipe?
    private var rttProbeOutput: Pipe?
    private var rttProbeError: Pipe?
    private var rttActiveProcessSnapshot: Process?

    public init(configuration: SSHConnectionConfiguration, helperURL: URL,
                credentialStore: any CredentialsStoring = CredentialsStore(),
                needsLocaleNegotiation: Bool = true,
                interaction: @escaping SSHInteraction) throws {
        try SSHArguments.validate(configuration)
        guard FileManager.default.isExecutableFile(atPath: helperURL.path) else { throw SSHError.helperUnavailable }
        self.configuration = configuration
        self.needsLocaleNegotiation = needsLocaleNegotiation
        jump = try SSHJumpTransport.make(configuration: configuration, helperURL: helperURL, credentialStore: credentialStore, interaction: interaction)
        broker = SSHAuthenticationBroker(configuration: configuration, store: credentialStore, interaction: interaction)
        server = try SSHAskpassServer(helperURL: helperURL) { [broker] in broker.handle($0) }
        controlPath = server.directory.appendingPathComponent("terminal").path
        _ = try SSHLocalWire.address(controlPath)
        master.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        master.arguments = SSHArguments.interactiveMaster(configuration, controlPath: controlPath)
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

    public func connect() async throws -> Launch {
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

    func authenticate() throws -> Launch {
        do {
            let appKnownHosts = configuration.knownHostsPath.map { URL(fileURLWithPath: $0) } ?? SSHKnownHostsStore.defaultKnownHostsURL
            SSHKnownHostsStore.ensurePrepared(at: appKnownHosts)
            if let jump {
                var prepared = configuration
                prepared.jumpProxyCommand = try jump.prepare(target: configuration)
                master.arguments = SSHArguments.interactiveMaster(prepared, controlPath: controlPath)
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
            let negotiated = needsLocaleNegotiation ? probeRemoteUTF8Locale() : nil
            let warning = !broker.persistAfterAuthentication() || jump?.credentialWarning == true
            server.stopAccepting()
            broker.clearTransientSecrets()
            return Launch(
                arguments: SSHArguments.interactiveSession(
                    configuration,
                    controlPath: controlPath,
                    remoteUTF8Locale: negotiated?.locale,
                    bootstrapLoginShell: negotiated?.requiresBootstrap ?? false
                ),
                environment: Self.sanitizedInteractiveEnvironment(preferredLang: negotiated?.locale ?? "en_US.UTF-8"),
                credentialWarning: warning
            )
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

    public static func sanitizedInteractiveEnvironment(
        _ base: [String: String] = ProcessInfo.processInfo.environment,
        preferredLang: String = "en_US.UTF-8"
    ) -> [String] {
        var environment = base
        for key in Array(environment.keys) where key.hasPrefix("SSHMON_ASKPASS_") || key == "SSH_ASKPASS" || key.hasPrefix("LC_") || key == "LANG" {
            environment.removeValue(forKey: key)
        }
        environment["SSH_ASKPASS_REQUIRE"] = "never"
        let safeLang = isValidLocaleIdentifier(preferredLang) ? preferredLang : "en_US.UTF-8"
        environment["LANG"] = safeLang
        environment["TERM"] = "xterm-256color"
        environment["COLORTERM"] = "truecolor"
        return environment.map { "\($0.key)=\($0.value)" }
    }

    static func isValidLocaleIdentifier(_ raw: String) -> Bool {
        guard !raw.isEmpty, raw.count <= 64 else { return false }
        return raw.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39)
                || (byte >= 0x41 && byte <= 0x5A)
                || (byte >= 0x61 && byte <= 0x7A)
                || byte == 0x5F || byte == 0x2D || byte == 0x2E || byte == 0x40
        }
    }

    private struct RemoteLocaleNegotiation: Equatable, Sendable {
        let locale: String
        let requiresBootstrap: Bool
    }

    private enum CachedLocaleResult: Equatable, Sendable {
        case keep
        case negotiated(RemoteLocaleNegotiation)
    }

    private final class RemoteLocaleCache: @unchecked Sendable {
        static let shared = RemoteLocaleCache()
        static let ttl: TimeInterval = 30 * 60

        private struct Entry {
            let result: CachedLocaleResult
            let expiresAt: Date
        }

        private let lock = NSLock()
        private var entries: [String: Entry] = [:]

        func get(_ key: String, now: Date = Date()) -> CachedLocaleResult? {
            lock.lock()
            defer { lock.unlock() }
            guard let entry = entries[key] else { return nil }
            if now >= entry.expiresAt {
                entries.removeValue(forKey: key)
                return nil
            }
            return entry.result
        }

        func set(_ key: String, result: CachedLocaleResult, now: Date = Date()) {
            lock.lock()
            if entries.count > 128 {
                entries = entries.filter { $0.value.expiresAt > now }
            }
            entries[key] = Entry(result: result, expiresAt: now.addingTimeInterval(Self.ttl))
            lock.unlock()
        }

        func clear() {
            lock.lock()
            entries.removeAll()
            lock.unlock()
        }
    }

    static func remoteLocaleCacheKey(for config: SSHConnectionConfiguration) -> String {
        let portPart = config.port.map(String.init) ?? ""
        let userPart = config.username ?? ""
        let jumpPart = config.jumpChannelID?.uuidString ?? ""
        let peerPart = config.peerNodeID ?? ""
        return "\(config.host)|\(portPart)|\(userPart)|\(config.usesSSHConfig ? 1 : 0)|\(jumpPart)|\(peerPart)"
    }

    static func clearRemoteLocaleCacheForTesting() {
        RemoteLocaleCache.shared.clear()
    }

    static func seedRemoteLocaleCacheForTesting(for config: SSHConnectionConfiguration, locale: String?, requiresBootstrap: Bool = false) {
        let key = remoteLocaleCacheKey(for: config)
        if let locale {
            RemoteLocaleCache.shared.set(key, result: .negotiated(RemoteLocaleNegotiation(locale: locale, requiresBootstrap: requiresBootstrap)))
        } else {
            RemoteLocaleCache.shared.set(key, result: .keep)
        }
    }

    static func cachedRemoteLocaleForTesting(for config: SSHConnectionConfiguration) -> (hit: Bool, locale: String?, requiresBootstrap: Bool) {
        let key = remoteLocaleCacheKey(for: config)
        guard let cached = RemoteLocaleCache.shared.get(key) else {
            return (false, nil, false)
        }
        switch cached {
        case .keep:
            return (true, nil, false)
        case .negotiated(let neg):
            return (true, neg.locale, neg.requiresBootstrap)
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

    private func runQuickMuxCommand(_ arguments: [String], environment: [String: String], timeout: TimeInterval = 0.4, maxBytes: Int = 256) -> String? {
        if (try? checkCancellation()) == nil { return nil }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        proc.arguments = arguments
        let outPipe = Pipe()
        let outRead = outPipe.fileHandleForReading
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        proc.environment = environment
        let exitSem = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in exitSem.signal() }
        do {
            try proc.run()
        } catch {
            proc.terminationHandler = nil
            try? outPipe.fileHandleForWriting.close()
            try? outRead.close()
            return nil
        }
        try? outPipe.fileHandleForWriting.close()
        final class CollectedBuffer: @unchecked Sendable {
            private let lock = NSLock()
            private var data = Data()
            func append(_ chunk: Data, limit: Int) {
                lock.lock()
                if data.count < limit {
                    data.append(chunk.prefix(limit - data.count))
                }
                lock.unlock()
            }
            func string() -> String {
                lock.lock()
                defer { lock.unlock() }
                return String(decoding: data, as: UTF8.self)
            }
        }
        let collected = CollectedBuffer()
        let outGroup = DispatchGroup()
        outGroup.enter()
        let chunkLimit = max(256, maxBytes)
        DispatchQueue.global(qos: .utility).async {
            defer { try? outRead.close(); outGroup.leave() }
            while let chunk = SSHStreamPipe.readChunk(from: outRead, maxBytes: min(4_096, chunkLimit)) {
                collected.append(chunk, limit: chunkLimit)
            }
        }
        let exited = (try? Self.waitForProcessExit(proc, timeout: timeout, exitSemaphore: exitSem) {
            try self.checkCancellation()
        }) ?? false
        guard exited else { return nil }
        _ = outGroup.wait(timeout: .now() + 0.1)
        guard proc.terminationStatus == 0 else { return nil }
        return collected.string().trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func hasCustomRemoteCommand() -> Bool {
        guard configuration.usesSSHConfig, configuration.jumpChannelID == nil, configuration.peerNodeID == nil else {
            return false
        }
        let proc = Process()
        let out = Pipe()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        proc.arguments = ["-G"] + SSHArguments.interactiveSession(configuration, controlPath: controlPath)
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = out
        proc.standardError = FileHandle.nullDevice
        proc.environment = ["PATH": "/usr/bin:/bin", "SSH_ASKPASS_REQUIRE": "never"]
        do {
            try proc.run()
        } catch {
            try? out.fileHandleForReading.close()
            return false
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else { return false }
        let text = String(decoding: data, as: UTF8.self)
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if trimmed.hasPrefix("remotecommand ") {
                return trimmed != "remotecommand none"
            }
        }
        return false
    }

    /// Probes the authenticated mux master to ensure the remote shell has an active,
    /// installed UTF-8 locale even when `/etc/default/locale` is unset or `sshd_config`
    /// disables `AcceptEnv LANG`. Results are cached per host for 30 minutes to eliminate
    /// repeated serial probe subprocesses on new tabs and reconnects.
    private func probeRemoteUTF8Locale() -> RemoteLocaleNegotiation? {
        let cacheKey = Self.remoteLocaleCacheKey(for: configuration)
        if let cached = RemoteLocaleCache.shared.get(cacheKey) {
            switch cached {
            case .keep:
                return nil
            case .negotiated(let neg):
                return neg
            }
        }

        let probeScript = "sh -c 'case \"$(locale charmap 2>/dev/null)\" in UTF-8|utf8|utf-8) printf KEEP; exit 0;; esac; for loc in en_US.UTF-8 C.UTF-8 C.utf8 en_US.utf8 zh_CN.UTF-8 zh_CN.utf8 UTF-8; do case \"$(LANG=\"$loc\" LC_ALL=\"$loc\" locale charmap 2>/dev/null)\" in UTF-8|utf8|utf-8) printf \"%s\" \"$loc\"; exit 0;; esac; done; for loc in $(locale -a 2>/dev/null); do case \"$loc\" in *[Uu][Tt][Ff]-8|*[Uu][Tt][Ff]8) case \"$(LANG=\"$loc\" LC_ALL=\"$loc\" locale charmap 2>/dev/null)\" in UTF-8|utf8|utf-8) printf \"%s\" \"$loc\"; exit 0;; esac;; esac; done'"
        let muxPrefix = Array(SSHArguments.monitorSession(configuration, controlPath: controlPath).dropLast(2))
        // Do NOT set LC_ALL=C in probe environment, because /etc/ssh/ssh_config `SendEnv LC_*`
        // would forward LC_ALL=C to the remote server!
        let cleanEnv = ["PATH": "/usr/bin:/bin", "SSH_ASKPASS_REQUIRE": "never"]
        guard let token = runQuickMuxCommand(
            muxPrefix + ["-o", "SendEnv=-LC_*", "-o", "SendEnv=-LANG", configuration.host, probeScript],
            environment: cleanEnv,
            timeout: 0.45
        ), !token.isEmpty else {
            return nil
        }
        if token == "KEEP" {
            RemoteLocaleCache.shared.set(cacheKey, result: .keep)
            return nil
        }
        guard Self.isValidLocaleIdentifier(token) else {
            return nil
        }

        // Verify whether remote sshd actually honors `SendEnv=LANG`. If `AcceptEnv` is disabled
        // on the server, `locale charmap` remains US-ASCII/ANSI_X3.4-1968 and we bootstrap `$SHELL -l`.
        let verifyOutput = runQuickMuxCommand(
            muxPrefix + ["-o", "SendEnv=-LC_*", "-o", "SendEnv=LANG", configuration.host, "sh -c 'locale charmap 2>/dev/null'"],
            environment: ["PATH": "/usr/bin:/bin", "LANG": token, "SSH_ASKPASS_REQUIRE": "never"],
            timeout: 0.3
        )
        let negotiated: RemoteLocaleNegotiation
        if let verifyOutput, verifyOutput.uppercased() == "UTF-8" || verifyOutput.uppercased() == "UTF8" {
            negotiated = RemoteLocaleNegotiation(locale: token, requiresBootstrap: false)
        } else {
            negotiated = RemoteLocaleNegotiation(locale: token, requiresBootstrap: !hasCustomRemoteCommand())
        }
        RemoteLocaleCache.shared.set(cacheKey, result: .negotiated(negotiated))
        return negotiated
    }

    public func checkAlive() async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { [self] in
                lock.lock()
                let canCheck = !stopped && started
                lock.unlock()
                guard canCheck, master.isRunning, FileManager.default.fileExists(atPath: controlPath) else {
                    continuation.resume(returning: false)
                    return
                }
                let alive = (try? checkMasterReady()) ?? false
                continuation.resume(returning: alive)
            }
        }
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

    /// Queries the live working directory of the interactive PTY shell sharing this private
    /// SSH mux master without writing anything into the user's terminal or shell history.
    public func probeInteractiveDirectory() async -> String? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                lock.lock()
                let canProbe = !stopped && started
                lock.unlock()
                guard canProbe, master.isRunning, FileManager.default.fileExists(atPath: controlPath) else {
                    continuation.resume(returning: nil)
                    return
                }
                let script = #"sh -c 'me=$$; sshd_pid=$PPID; if [ -d /proc ]; then p=$me; while [ "$p" -gt 1 ] 2>/dev/null; do comm=$(cat "/proc/$p/comm" 2>/dev/null); case "$comm" in sshd*) sshd_pid=$p; break ;; esac; read -r line < "/proc/$p/stat" 2>/dev/null || break; rest=${line##*) }; set -- $rest; next=$2; [ -n "$next" ] && [ "$next" != "$p" ] || break; p=$next; done; best=""; children=$(cat "/proc/$sshd_pid/task/$sshd_pid/children" 2>/dev/null); if [ -n "$children" ]; then for sp in $children; do [ "$sp" = "$me" ] && continue; read -r line < "/proc/$sp/stat" 2>/dev/null || continue; rest=${line##*) }; set -- $rest; if [ -n "$5" ] && [ "$5" != "0" ]; then tpgid=$6; if [ -n "$tpgid" ] && [ "$tpgid" -gt 0 ] 2>/dev/null && [ -e "/proc/$tpgid/cwd" ]; then best=$(readlink "/proc/$tpgid/cwd" 2>/dev/null); fi; if [ -z "$best" ] && [ -e "/proc/$sp/cwd" ]; then best=$(readlink "/proc/$sp/cwd" 2>/dev/null); fi; [ -n "$best" ] && break; fi; done; fi; if [ -z "$best" ]; then for d in /proc/[0-9]*; do sp=${d#/proc/}; [ "$sp" = "$me" ] && continue; read -r line < "$d/stat" 2>/dev/null || continue; rest=${line##*) }; set -- $rest; [ "$2" = "$sshd_pid" ] || continue; if [ -n "$5" ] && [ "$5" != "0" ]; then tpgid=$6; if [ -n "$tpgid" ] && [ "$tpgid" -gt 0 ] 2>/dev/null && [ -e "/proc/$tpgid/cwd" ]; then best=$(readlink "/proc/$tpgid/cwd" 2>/dev/null); fi; if [ -z "$best" ] && [ -e "$d/cwd" ]; then best=$(readlink "$d/cwd" 2>/dev/null); fi; [ -n "$best" ] && break; fi; done; fi; if [ -n "$best" ]; then printf "%s" "$best"; exit 0; fi; fi; if command -v pgrep >/dev/null 2>&1 && command -v lsof >/dev/null 2>&1; then for sp in $(pgrep -P "$sshd_pid" 2>/dev/null); do [ "$sp" = "$me" ] && continue; cwd=$(lsof -n -P -a -p "$sp" -d cwd -Fn 2>/dev/null | sed -n "s/^n//p" | head -n 1); if [ -n "$cwd" ]; then printf "%s" "$cwd"; exit 0; fi; done; fi; pwd'"#
                let muxPrefix = Array(SSHArguments.monitorSession(configuration, controlPath: controlPath).dropLast(2))
                let cleanEnv = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C", "SSH_ASKPASS_REQUIRE": "never"]
                let raw = runQuickMuxCommand(
                    muxPrefix + [configuration.host, script],
                    environment: cleanEnv,
                    timeout: 0.85,
                    maxBytes: 4_096
                )
                let cleaned = raw.map { SSHOutputSanitizer.clean($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                if let cleaned, cleaned.hasPrefix("/") {
                    continuation.resume(returning: cleaned)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    /// Measures steady-state SSH tunnel round-trip latency in milliseconds using a
    /// persistent multiplexed 1-byte `cat` echo channel over `controlPath`.
    public func measureRoundTripLatencyMilliseconds() async -> Int? {
        if Task.isCancelled { return nil }
        return await withCheckedContinuation { continuation in
            rttQueue.async { [self] in
                continuation.resume(returning: measureRTTOnQueue())
            }
        }
    }

    private static func sanitizedRTTProbeEnvironment(
        _ base: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var environment = base
        for key in Array(environment.keys) where key.hasPrefix("SSHMON_ASKPASS_") || key == "SSH_ASKPASS" || key.hasPrefix("LC_") || key == "LANG" {
            environment.removeValue(forKey: key)
        }
        environment["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        environment["LC_ALL"] = "C"
        environment["SSH_ASKPASS_REQUIRE"] = "never"
        return environment
    }

    private func canRunRTTProbe() -> Bool {
        lock.lock()
        let active = !stopped && started
        lock.unlock()
        return active && master.isRunning && FileManager.default.fileExists(atPath: controlPath)
    }

    private func measureRTTOnQueue() -> Int? {
        guard canRunRTTProbe() else {
            tearDownRTTProbeOnQueue()
            return nil
        }

        if rttProbeProcess == nil || rttProbeProcess?.isRunning != true {
            guard spawnAndWarmUpRTTProbeOnQueue() else {
                tearDownRTTProbeOnQueue()
                return nil
            }
        }

        guard canRunRTTProbe(),
              let proc = rttProbeProcess, proc.isRunning,
              let input = rttProbeInput,
              let output = rttProbeOutput,
              let err = rttProbeError else {
            tearDownRTTProbeOnQueue()
            return nil
        }

        let inHandle = input.fileHandleForWriting
        let outHandle = output.fileHandleForReading
        let errHandle = err.fileHandleForReading
        let measuredNs: UInt64? = withExtendedLifetime((input, output, err, inHandle, outHandle, errHandle)) {
            performSingleByteEchoNanoseconds(
                inFD: inHandle.fileDescriptor,
                outFD: outHandle.fileDescriptor,
                errFD: errHandle.fileDescriptor,
                timeoutMs: 2_500
            )
        }

        guard let measuredNs else {
            tearDownRTTProbeOnQueue()
            return nil
        }
        return max(1, Int((measuredNs + 500_000) / 1_000_000))
    }

    private func spawnAndWarmUpRTTProbeOnQueue() -> Bool {
        tearDownRTTProbeOnQueue()
        guard canRunRTTProbe() else { return false }

        let proc = Process()
        let input = Pipe()
        let output = Pipe()
        let err = Pipe()

        let inHandle = input.fileHandleForWriting
        let outHandle = output.fileHandleForReading
        let errHandle = err.fileHandleForReading
        let inFD = inHandle.fileDescriptor
        let outFD = outHandle.fileDescriptor
        let errFD = errHandle.fileDescriptor
        guard inFD >= 0, outFD >= 0, errFD >= 0 else {
            Self.closeAllPipeEnds(input: input, output: output, error: err)
            return false
        }

        _ = fcntl(inFD, F_SETNOSIGPIPE, 1)
        let outFlags = fcntl(outFD, F_GETFL)
        if outFlags >= 0 {
            _ = fcntl(outFD, F_SETFL, outFlags | O_NONBLOCK)
        }
        let errFlags = fcntl(errFD, F_GETFL)
        if errFlags >= 0 {
            _ = fcntl(errFD, F_SETFL, errFlags | O_NONBLOCK)
        }

        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        proc.arguments = Array(SSHArguments.monitorSession(configuration, controlPath: controlPath).dropLast(2))
            + ["-T", configuration.host, "cat"]
        proc.environment = Self.sanitizedRTTProbeEnvironment()
        proc.standardInput = input
        proc.standardOutput = output
        proc.standardError = err

        lock.lock()
        guard !stopped && started else {
            lock.unlock()
            Self.closeAllPipeEnds(input: input, output: output, error: err)
            return false
        }
        do {
            try proc.run()
            rttActiveProcessSnapshot = proc
        } catch {
            lock.unlock()
            Self.closeAllPipeEnds(input: input, output: output, error: err)
            return false
        }
        lock.unlock()

        try? input.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
        try? err.fileHandleForWriting.close()

        rttProbeProcess = proc
        rttProbeInput = input
        rttProbeOutput = output
        rttProbeError = err

        // Perform initial 1-byte warmup echo so mux channel setup & remote exec latency
        // is excluded from steady-state RTT measurements.
        let warmedUp = withExtendedLifetime((input, output, err, inHandle, outHandle, errHandle)) {
            performSingleByteEchoNanoseconds(
                inFD: inHandle.fileDescriptor,
                outFD: outHandle.fileDescriptor,
                errFD: errHandle.fileDescriptor,
                timeoutMs: 2_500
            ) != nil
        }
        return warmedUp && proc.isRunning
    }

    private func performSingleByteEchoNanoseconds(
        inFD: Int32,
        outFD: Int32,
        errFD: Int32,
        timeoutMs: Int32
    ) -> UInt64? {
        guard inFD >= 0, outFD >= 0 else { return nil }
        if errFD >= 0 {
            _ = Self.drainNonBlocking(fd: errFD)
        }
        guard Self.drainNonBlocking(fd: outFD) else { return nil }

        let t0 = DispatchTime.now().uptimeNanoseconds
        var probeByte: UInt8 = 0x0A
        let written: Int = withUnsafePointer(to: &probeByte) { ptr in
            while true {
                let count = Darwin.write(inFD, ptr, 1)
                if count < 0 && errno == EINTR { continue }
                return count
            }
        }
        guard written == 1 else { return nil }

        let deadlineNs = t0 + UInt64(max(1, timeoutMs)) * 1_000_000
        var readBuffer = [UInt8](repeating: 0, count: 64)
        while true {
            lock.lock()
            let isStopped = stopped
            lock.unlock()
            if isStopped { return nil }

            let nowNs = DispatchTime.now().uptimeNanoseconds
            if nowNs >= deadlineNs { return nil }
            let remainingMs = Int32(max(1, min(Int64(Int32.max), Int64((deadlineNs - nowNs + 999_999) / 1_000_000))))

            var pfd = pollfd(fd: outFD, events: Int16(POLLIN), revents: 0)
            let pollCount = Darwin.poll(&pfd, 1, remainingMs)
            if pollCount < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if pollCount == 0 {
                return nil
            }
            if (pfd.revents & Int16(POLLNVAL)) != 0 {
                return nil
            }
            if (pfd.revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0 {
                let readCount: Int = readBuffer.withUnsafeMutableBytes { raw in
                    guard let base = raw.baseAddress else { return -1 }
                    while true {
                        let count = Darwin.read(outFD, base, raw.count)
                        if count < 0 && errno == EINTR { continue }
                        return count
                    }
                }
                if readCount > 0 {
                    let t1 = DispatchTime.now().uptimeNanoseconds
                    return t1 >= t0 ? (t1 - t0) : 0
                }
                if readCount == 0 {
                    return nil
                }
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    continue
                }
                return nil
            }
        }
    }

    /// Drains any pending bytes on a non-blocking pipe FD. Returns `false` on EOF or fatal error.
    private static func drainNonBlocking(fd: Int32) -> Bool {
        guard fd >= 0 else { return false }
        var scratch = [UInt8](repeating: 0, count: 512)
        var totalDrained = 0
        while totalDrained <= 65_536 {
            let count: Int = scratch.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { return -1 }
                while true {
                    let n = Darwin.read(fd, base, raw.count)
                    if n < 0 && errno == EINTR { continue }
                    return n
                }
            }
            if count > 0 {
                totalDrained += count
                continue
            }
            if count == 0 {
                return false
            }
            if errno == EAGAIN || errno == EWOULDBLOCK {
                return true
            }
            return false
        }
        return false
    }

    private static func closeAllPipeEnds(input: Pipe, output: Pipe, error: Pipe) {
        try? input.fileHandleForReading.close()
        try? input.fileHandleForWriting.close()
        try? output.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
        try? error.fileHandleForReading.close()
        try? error.fileHandleForWriting.close()
    }

    private func tearDownRTTProbeOnQueue() {
        lock.lock()
        rttActiveProcessSnapshot = nil
        lock.unlock()

        let proc = rttProbeProcess
        let input = rttProbeInput
        let output = rttProbeOutput
        let err = rttProbeError

        rttProbeProcess = nil
        rttProbeInput = nil
        rttProbeOutput = nil
        rttProbeError = nil

        try? input?.fileHandleForWriting.close()
        try? output?.fileHandleForReading.close()
        try? err?.fileHandleForReading.close()

        if let proc, proc.isRunning {
            proc.terminate()
            let pid = proc.processIdentifier
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.2) {
                if proc.isRunning && pid > 1 {
                    _ = Darwin.kill(pid, SIGKILL)
                }
            }
        }
    }

    private func checkMasterReady() throws -> Bool {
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
        cancelInternal(reason: reason, fromDeinit: false)
    }

    private func cancelInternal(reason: SSHError, fromDeinit: Bool) {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        stopped = true; stopReason = reason
        let running = started && master.isRunning
        let probeProc = rttActiveProcessSnapshot
        rttActiveProcessSnapshot = nil
        lock.unlock()
        if fromDeinit {
            tearDownRTTProbeOnQueue()
        } else {
            if let probeProc, probeProc.isRunning {
                probeProc.terminate()
                let pid = probeProc.processIdentifier
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.2) {
                    if probeProc.isRunning && pid > 1 {
                        _ = Darwin.kill(pid, SIGKILL)
                    }
                }
            }
            rttQueue.async { [weak self] in
                self?.tearDownRTTProbeOnQueue()
            }
        }
        broker.stop()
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
        cancelInternal(reason: .cancelled, fromDeinit: true)
        tearDownRTTProbeOnQueue()
    }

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
        var endpoint = jump.configuration(useSavedCredentials: configuration.jumpUsesSavedCredentials ?? configuration.useSavedCredentials,
            allowsInteraction: configuration.allowsAuthenticationInteraction, timeout: configuration.connectionTimeoutSeconds)
        // First hop (A -> JumpHost) honors the outer TUN bypass setting; JumpHost -> B runs untouched on JumpHost.
        endpoint.bypassTUN = configuration.bypassTUN
        endpoint.netdURL = configuration.netdURL
        return SSHJumpTransport(connection: try SSHInteractiveConnection(configuration: endpoint, helperURL: helperURL,
            credentialStore: credentialStore, needsLocaleNegotiation: false, interaction: interaction))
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
    static func interactiveSession(
        _ value: SSHConnectionConfiguration,
        controlPath: String,
        remoteUTF8Locale: String? = nil,
        bootstrapLoginShell: Bool = false
    ) -> [String] {
        // Reuse the existing fail-closed mux options; never silently fall back to
        // a different connection or send a collector command into a user's shell.
        // Block client LC_* and only forward LANG (or bootstrap `$SHELL -l` if remote
        // sshd ignores AcceptEnv) when verified installed on the remote host.
        let base = Array(monitorSession(value, controlPath: controlPath).dropLast(4)).map { $0 == "-T" ? "-tt" : $0 }
        if let locale = remoteUTF8Locale, SSHInteractiveConnection.isValidLocaleIdentifier(locale) {
            if bootstrapLoginShell {
                let bootstrap = "sh -c 'LANG=\(locale); export LANG; unset LC_ALL; exec \"${SHELL:-/bin/sh}\" -l'"
                return base + ["-o", "SendEnv=-LC_*", "-o", "SendEnv=LANG", "-o", "RemoteCommand=none", value.host, bootstrap]
            }
            return base + ["-o", "SendEnv=-LC_*", "-o", "SendEnv=LANG", value.host]
        }
        return base + ["-o", "SendEnv=-LC_*", "-o", "SendEnv=-LANG", value.host]
    }

    static func sftpSubsystem(_ value: SSHConnectionConfiguration, controlPath: String) -> [String] {
        let base = Array(monitorSession(value, controlPath: controlPath).dropLast(2))
        return base + ["-s", value.host, "sftp"]
    }
}

extension ServerDefinition {
    public func sshConfiguration(useSavedCredentials: Bool = true,
                                 allowsAuthenticationInteraction: Bool = true,
                                 jumpHost: SSHJumpChannel? = nil,
                                 netdURL: URL? = nil,
                                 meshControlSocket: String? = nil,
                                 bypassTUN: Bool = false) -> SSHConnectionConfiguration {
        let method: SSHAuthenticationMethod
        switch authentication { case .password: method = .password; case .privateKey: method = .privateKey; case .agent: method = .automatic }
        // Only the A-side TCP socket is ever touched. A user-defined ProxyCommand/ProxyJump in
        // ~/.ssh/config wins: we never replace it with our direct-dial bypass.
        // (App jump hosts run with -F /dev/null, so only direct hosts consult the user's config.)
        let effectiveBypass = bypassTUN && peerNodeID == nil
            && !(usesSSHConfig && jumpChannelID == nil
                 && SSHUserConfigProxyProbe.definesProxy(host: host, username: username))
        var result = SSHConnectionConfiguration(
            identifier: id.uuidString,
            host: host,
            username: username.isEmpty ? nil : username,
            port: usesSSHConfig && jumpChannelID == nil && peerNodeID == nil && port == 22 ? nil : port,
            authentication: method,
            identityFile: privateKeyPath.isEmpty ? nil : privateKeyPath,
            usesSSHConfig: usesSSHConfig,
            useSavedCredentials: useSavedCredentials,
            allowsAuthenticationInteraction: allowsAuthenticationInteraction,
            connectionTimeoutSeconds: connectionTimeoutSeconds,
            peerNodeID: peerNodeID,
            meshControlSocket: meshControlSocket,
            netdURL: netdURL,
            bypassTUN: effectiveBypass
        )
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
