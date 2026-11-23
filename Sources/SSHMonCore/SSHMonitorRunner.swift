import Foundation
import Darwin

/// One app-owned authentication master, with two independent remote command
/// sessions. Slow Docker/process sampling cannot stall the 1 s base channel,
/// and automatically hibernates when no detail panel is open for this host.
final class SSHMonitorRunner: SSHCancelable, @unchecked Sendable {
    private let configuration: SSHConnectionConfiguration
    private let jump: SSHJumpTransport?
    private let master = Process()
    private let basic = Process()
    private var slowProcess: Process?
    private var slowGeneration = UUID()
    private let broker: SSHAuthenticationBroker
    private let server: SSHAskpassServer
    private let controlPath: String
    private let onFirstFrame: (@Sendable () -> Void)?
    private let onSnapshot: @Sendable (LinuxMetricsSnapshot) -> Void
    private let lock = NSLock()
    private var reason: SSHError?
    private var processes: [Process] = []
    private var processor = LinuxMetricsProcessor()
    private var lastBasic = Date()
    private var hasBasic = false
    private var firedFirstFrame = false
    private var hasSlowSample = false
    private var detailActive: Bool
    private var lastDetailChange = Date()
    private var slowPaused = false
    private var keychainWarning = false
    private var startedStreaming = false
    private var slowFailure: String?
    private let masterError = SSHMonitorBuffer()
    private let basicError = SSHMonitorBuffer()
    private let slowError = SSHMonitorBuffer()
    private let errorReaders = DispatchGroup()
    private var stage: SSHConnectionStage = .authentication

    init(configuration: SSHConnectionConfiguration, helperURL: URL,
         credentialStore: any CredentialsStoring,
         detailInitiallyActive: Bool = true,
         onFirstFrame: (@Sendable () -> Void)? = nil,
         onSnapshot: @escaping @Sendable (LinuxMetricsSnapshot) -> Void,
         interaction: @escaping SSHInteraction) throws {
        self.configuration = configuration
        self.detailActive = detailInitiallyActive
        self.onFirstFrame = onFirstFrame
        self.onSnapshot = onSnapshot
        jump = try SSHJumpTransport.make(configuration: configuration, helperURL: helperURL, credentialStore: credentialStore, interaction: interaction)
        broker = SSHAuthenticationBroker(configuration: configuration, store: credentialStore, interaction: interaction)
        server = try SSHAskpassServer(helperURL: helperURL) { [broker] in broker.handle($0) }
        controlPath = server.directory.appendingPathComponent("mux").path
        // Verify Darwin's socket pathname limit before launching any process.
        _ = try SSHLocalWire.address(controlPath)
        master.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        master.arguments = SSHArguments.monitorMaster(configuration, controlPath: controlPath)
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

    func setDetailActive(_ isActive: Bool) {
        lock.lock()
        let changed = detailActive != isActive
        detailActive = isActive
        if changed { lastDetailChange = Date() }
        let shouldWakeSlow = isActive && startedStreaming && reason == nil && slowPaused && master.isRunning
        lock.unlock()
        if shouldWakeSlow {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.spawnSlowSessionIfNeeded()
            }
        }
    }

    func execute() throws -> SSHCommandResult {
        defer { stopOwnedProcesses(); server.stop(); broker.stop(); broker.finishPersistence() }
        do { return try executeSessions() }
        catch let failure as SSHError {
            guard failure != .cancelled else { throw failure }
            stopOwnedProcesses()
            _ = errorReaders.wait(timeout: .now() + 0.3)
            var detail = [masterError.string, basicError.string, slowError.string]
                .filter { !$0.isEmpty }.joined(separator: "\n")
            if keychainWarning { detail += "\nSSH 已认证，但凭据未能保存到钥匙串；自动重连可能需要手动认证。" }
            throw SSHConnectionFailure(reason: failure, stage: stage, redactedDiagnostic: broker.redact(detail))
        }
    }

    private func executeSessions() throws -> SSHCommandResult {
        if let jump {
            var prepared = configuration
            prepared.jumpProxyCommand = try jump.prepare(target: configuration)
            try throwIfStopped()
            master.arguments = SSHArguments.monitorMaster(prepared, controlPath: controlPath)
        }
        let masterStderr = Pipe(); master.standardError = masterStderr
        do {
            try launch(master)
        } catch {
            try? masterStderr.fileHandleForWriting.close()
            try? masterStderr.fileHandleForReading.close()
            throw error
        }
        try? masterStderr.fileHandleForWriting.close()
        server.start(sshPID: master.processIdentifier)
        readError(masterStderr.fileHandleForReading, into: masterError)
        let authDeadline = Date().addingTimeInterval(SSHTimeoutPolicy(seconds: configuration.connectionTimeoutSeconds).authenticationDeadline)
        var socketPollCount = 0
        while !FileManager.default.fileExists(atPath: controlPath) {
            try throwIfStopped()
            if !master.isRunning { throw HostTrust.failure(for: masterError.string) }
            if Date() > authDeadline { cancel(reason: .timedOut); throw SSHError.timedOut }
            socketPollCount += 1
            Thread.sleep(forTimeInterval: socketPollCount <= 40 ? 0.005 : 0.02)
        }
        var ready = false
        for attempt in 0..<5 {
            try throwIfStopped()
            if try checkMasterReady() { ready = true; break }
            if attempt < 4 { Thread.sleep(forTimeInterval: 0.015) }
        }
        guard ready else { throw SSHError.connectionFailed }
        keychainWarning = !broker.persistAfterAuthentication() || jump?.credentialWarning == true
        server.stopAccepting()
        broker.clearTransientSecrets()
        stage = .multiplexing
        let baseOutput = try startSession(basic, script: RemoteCollectorScript.basic, errorBuffer: basicError)
        stage = .collection
        lock.lock(); startedStreaming = true; lastBasic = Date(); lastDetailChange = Date(); slowPaused = true; lock.unlock()
        readFrames(baseOutput, isBasic: true, generation: nil)
        // Always launch one initial slow pass so capabilities & initial snapshot populate;
        // checkHealth() will hibernate it once idle if no detail panel is open.
        spawnSlowSessionIfNeeded()

        let watchdog = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        watchdog.schedule(deadline: .now() + 1, repeating: 1)
        watchdog.setEventHandler { [weak self] in self?.checkHealth() }
        watchdog.resume()
        basic.waitUntilExit()
        watchdog.cancel()
        try throwIfStopped()
        if basic.terminationStatus != 0 { throw HostTrust.failure(for: basicError.string) }
        lock.lock(); let valid = hasBasic; let warning = keychainWarning; lock.unlock()
        guard valid else { throw SSHError.invalidMetrics }
        return SSHCommandResult(standardOutput: "", standardError: warning ? "凭据未能保存到钥匙串，本次连接不受影响。" : "",
                                exitCode: basic.terminationStatus)
    }

    private func spawnSlowSessionIfNeeded() {
        lock.lock()
        guard reason == nil, startedStreaming, master.isRunning else { lock.unlock(); return }
        if let existing = slowProcess, existing.isRunning {
            slowPaused = false
            lock.unlock()
            return
        }
        let nextSlow = Process()
        let generation = UUID()
        slowProcess = nextSlow
        slowGeneration = generation
        slowPaused = false
        slowFailure = nil
        slowError.reset()
        lock.unlock()

        do {
            let slowOutput = try startSession(nextSlow, script: RemoteCollectorScript.slow, errorBuffer: slowError, retainInList: false)
            readFrames(slowOutput, isBasic: false, generation: generation)
        } catch {
            lock.lock()
            if slowGeneration == generation { slowProcess = nil; slowPaused = true }
            lock.unlock()
        }
    }

    private func pauseSlowSessionIfIdle() {
        lock.lock()
        guard reason == nil, startedStreaming, !detailActive, hasSlowSample, !slowPaused,
              Date().timeIntervalSince(lastDetailChange) >= 12,
              let proc = slowProcess else {
            lock.unlock()
            return
        }
        slowPaused = true
        slowGeneration = UUID()
        slowProcess = nil
        lock.unlock()

        if proc.isRunning {
            proc.terminate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.8) {
                if proc.isRunning { _ = Darwin.kill(proc.processIdentifier, SIGKILL) }
            }
        }
    }

    private func startSession(_ process: Process, script: String, errorBuffer: SSHMonitorBuffer, retainInList: Bool = true) throws -> FileHandle {
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = SSHArguments.monitorSession(configuration, controlPath: controlPath)
        var environment = ProcessInfo.processInfo.environment
        environment["LC_ALL"] = "C"; environment["SSH_ASKPASS_REQUIRE"] = "never"
        environment.removeValue(forKey: "SSH_ASKPASS")
        environment.removeValue(forKey: "SSHMON_ASKPASS_TOKEN")
        process.environment = environment
        let output = Pipe(); let error = Pipe(); let input = Pipe()
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        process.standardOutput = output; process.standardError = error; process.standardInput = input
        do {
            try launch(process, retainOwned: retainInList)
        } catch let launchError {
            try? output.fileHandleForWriting.close(); try? output.fileHandleForReading.close()
            try? error.fileHandleForWriting.close(); try? error.fileHandleForReading.close()
            try? input.fileHandleForReading.close(); try? input.fileHandleForWriting.close()
            throw launchError
        }
        try? output.fileHandleForWriting.close()
        try? error.fileHandleForWriting.close()
        try? input.fileHandleForReading.close()
        readError(error.fileHandleForReading, into: errorBuffer)
        let stdinWriter = input.fileHandleForWriting
        DispatchQueue.global(qos: .utility).async {
            try? stdinWriter.write(contentsOf: Data(script.utf8))
            try? stdinWriter.close()
        }
        return output.fileHandleForReading
    }

    private func launch(_ process: Process, retainOwned: Bool = true) throws {
        lock.lock(); defer { lock.unlock() }
        if let reason { throw reason }
        do { try process.run(); if retainOwned { processes.append(process) } } catch { throw SSHError.localPreparationFailure(error) }
    }

    private func checkMasterReady() throws -> Bool {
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
            try launch(checker, retainOwned: false)
        } catch {
            checker.terminationHandler = nil
            throw error
        }
        let deadline = Date().addingTimeInterval(1)
        while true {
            do { try throwIfStopped() } catch {
                checker.terminate()
                throw error
            }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { break }
            if exitSem.wait(timeout: .now() + min(remaining, 0.04)) == .success {
                return checker.terminationStatus == 0
            }
        }
        if checker.isRunning {
            checker.terminate()
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) {
                if checker.isRunning { _ = Darwin.kill(checker.processIdentifier, SIGKILL) }
            }
            return false
        }
        return checker.terminationStatus == 0
    }

    private func readFrames(_ handle: FileHandle, isBasic: Bool, generation: UUID?) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            defer { try? handle.close() }
            var decoder = LinuxFrameDecoder()
            do {
                while let data = SSHStreamPipe.readChunk(from: handle, maxBytes: 16_384) {
                    guard let self else { return }
                    for frame in try decoder.append(data) {
                        // Base channel may carry 1 s basic + 30 s volumes; slow channel carries slow kinds only.
                        let validKind = isBasic ? (frame.kind == "basic" || frame.kind == "volumes") : (frame.kind != "basic")
                        guard validKind else { throw LinuxFrameError.invalidFrame }
                        self.accept(frame)
                    }
                }
                guard let self else { return }
                let intentionallyPaused: Bool = {
                    self.lock.lock(); defer { self.lock.unlock() }
                    return !isBasic && (self.slowPaused || generation != self.slowGeneration || self.reason != nil)
                }()
                if !intentionallyPaused {
                    try decoder.finish()
                    if !isBasic { self.reportSlowFailure("慢指标采集会话已结束；基础指标仍在更新，展开详情将自动尝试恢复。") }
                }
            } catch {
                guard let self else { return }
                if isBasic {
                    let alreadyStreamingBasic: Bool = {
                        self.lock.lock(); defer { self.lock.unlock() }
                        return self.hasBasic
                    }()
                    self.cancel(reason: alreadyStreamingBasic ? .connectionFailed : .invalidMetrics)
                }
                else {
                    let intentionallyPaused: Bool = {
                        self.lock.lock(); defer { self.lock.unlock() }
                        return self.slowPaused || generation != self.slowGeneration || self.reason != nil
                    }()
                    guard !intentionallyPaused else { return }
                    self.lock.lock(); let proc = self.slowProcess; self.lock.unlock()
                    if proc?.isRunning == true { proc?.terminate() }
                    self.reportSlowFailure("慢指标采集帧无效或超出大小限制；基础指标仍在更新。")
                }
            }
        }
    }

    private func accept(_ frame: LinuxRawFrame) {
        var shouldFireFirstFrame = false
        lock.lock()
        guard reason == nil, var snapshot = processor.process(frame, slowHibernated: slowPaused) else { lock.unlock(); return }
        if keychainWarning, let updated = processor.addDiagnostic("本次 SSH 已认证，凭据未能保存到钥匙串。") { snapshot = updated }
        if let message = slowFailure, let updated = processor.slowChannelEnded(message) { snapshot = updated }
        if frame.kind == "basic" {
            hasBasic = true; lastBasic = Date()
            if !firedFirstFrame { firedFirstFrame = true; shouldFireFirstFrame = true }
        } else if frame.kind != "volumes" {
            hasSlowSample = true
        }
        lock.unlock()
        onSnapshot(snapshot)
        if shouldFireFirstFrame { onFirstFrame?() }
    }

    private func reportSlowFailure(_ message: String) {
        lock.lock()
        guard reason == nil else { lock.unlock(); return }
        slowFailure = message
        let snapshot = processor.slowChannelEnded(message)
        lock.unlock()
        if let snapshot { onSnapshot(snapshot) }
    }

    private func readError(_ handle: FileHandle, into buffer: SSHMonitorBuffer) {
        let group = errorReaders
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            defer { try? handle.close(); group.leave() }
            while let data = SSHStreamPipe.readChunk(from: handle, maxBytes: 8_192) {
                buffer.append(data)
            }
        }
    }

    private func checkHealth() {
        pauseSlowSessionIfIdle()
        lock.lock()
        let stopped = reason != nil
        let timeout = startedStreaming
            ? SSHTimeoutPolicy(seconds: configuration.connectionTimeoutSeconds).streamFailure(hasSample: hasBasic, idleFor: Date().timeIntervalSince(lastBasic)) : nil
        let masterDied = startedStreaming && !master.isRunning
        lock.unlock()
        if !stopped {
            if masterDied { cancel(reason: .connectionFailed) }
            else if let timeout { cancel(reason: timeout) }
        }
    }

    func cancel(reason: SSHError) {
        lock.lock(); if self.reason == nil { self.reason = reason }; lock.unlock()
        broker.stop(); server.stop(); stopOwnedProcesses()
    }

    private func throwIfStopped() throws {
        lock.lock(); let value = reason; lock.unlock()
        if let value { throw value }
    }

    private func stopOwnedProcesses() {
        jump?.cancel()
        lock.lock()
        var list = processes
        if let slow = slowProcess { list.append(slow); slowProcess = nil }
        let owned = list
        slowPaused = true
        lock.unlock()
        for process in owned where process.isRunning { process.terminate() }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) {
            for process in owned where process.isRunning { _ = Darwin.kill(process.processIdentifier, SIGKILL) }
        }
    }
}

final class SSHMonitorBuffer: @unchecked Sendable {
    static let maximumBytes = 65_536
    private let lock = NSLock()
    private var data = Data()

    func reset() {
        lock.lock()
        data.removeAll(keepingCapacity: true)
        lock.unlock()
    }

    func append(_ value: Data) {
        guard !value.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        if value.count >= Self.maximumBytes {
            data = Data(value.suffix(Self.maximumBytes))
            return
        }
        let overflow = (data.count + value.count) - Self.maximumBytes
        if overflow > 0 {
            data.removeFirst(overflow)
        }
        data.append(value)
    }

    var string: String {
        lock.lock()
        let copy = data
        lock.unlock()
        return String(decoding: copy, as: UTF8.self)
    }
}
