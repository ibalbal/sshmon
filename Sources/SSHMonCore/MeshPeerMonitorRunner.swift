import Foundation
import Darwin

/// Streams `SM2\t{json}` metrics directly from a Mesh Peer Node via
/// `sshmon-netd stream-metrics --control-socket <sock> --peer <nodeID>`
/// without requiring `sshd` on the remote host.
public final class MeshPeerMonitorRunner: SSHCancelable, @unchecked Sendable {
    private let netdURL: URL
    private let controlSocket: String
    private let peerNodeID: String
    private let timeoutSeconds: Int
    private let onFirstFrame: (@Sendable () -> Void)?
    private let onSnapshot: @Sendable (LinuxMetricsSnapshot) -> Void
    private let process = Process()
    private let lock = NSLock()
    private var stopReason: SSHError?
    private var started = false
    private var processor = LinuxMetricsProcessor()
    private var hasBasic = false
    private var firedFirstFrame = false
    private var lastBasic = Date()
    private let stderrBuffer = MeshStderrBuffer()
    private let ioGroup = DispatchGroup()

    public init(netdURL: URL,
                controlSocket: String,
                peerNodeID: String,
                timeoutSeconds: Int = 30,
                onFirstFrame: (@Sendable () -> Void)? = nil,
                onSnapshot: @escaping @Sendable (LinuxMetricsSnapshot) -> Void) throws {
        guard MeshNodeIDValidator.isValid(peerNodeID) else {
            throw SSHError.invalidConfiguration("组网对端节点标识无效。")
        }
        guard !controlSocket.isEmpty,
              !controlSocket.contains(where: { $0 == "\0" || $0 == "\n" || $0 == "\r" }) else {
            throw SSHError.invalidConfiguration("本地组网控制套接字路径无效。")
        }
        guard (5...300).contains(timeoutSeconds) else {
            throw SSHError.invalidConfiguration("监控超时应为 5–300 秒。")
        }
        guard FileManager.default.isExecutableFile(atPath: netdURL.path) else {
            throw SSHError.localPreparationFailed("找不到组网辅助组件 sshmon-netd。")
        }
        self.netdURL = netdURL
        self.controlSocket = controlSocket
        self.peerNodeID = peerNodeID
        self.timeoutSeconds = timeoutSeconds
        self.onFirstFrame = onFirstFrame
        self.onSnapshot = onSnapshot

        process.executableURL = netdURL
        process.arguments = [
            "stream-metrics",
            "--control-socket", controlSocket,
            "--peer", peerNodeID
        ]
        var env = ProcessInfo.processInfo.environment
        env["LC_ALL"] = "C"
        env["SSH_ASKPASS_REQUIRE"] = "never"
        env.removeValue(forKey: "SSH_ASKPASS")
        env.removeValue(forKey: "SSHMON_ASKPASS_TOKEN")
        env.removeValue(forKey: "SSHMON_ASKPASS_SOCKET")
        process.environment = env
        process.standardInput = FileHandle.nullDevice
    }

    public func execute() throws -> SSHCommandResult {
        defer { terminateIfRunning() }
        do {
            return try runStream()
        } catch let failure as SSHError {
            guard failure != .cancelled else { throw failure }
            terminateIfRunning()
            _ = ioGroup.wait(timeout: .now() + 0.5)
            throw SSHConnectionFailure(
                reason: failure,
                stage: .collection,
                redactedDiagnostic: stderrBuffer.string
            )
        }
    }

    private func runStream() throws -> SSHCommandResult {
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        let outRead = stdoutPipe.fileHandleForReading
        let errRead = stderrPipe.fileHandleForReading
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        lock.lock()
        if let reason = stopReason {
            lock.unlock()
            try? stdoutPipe.fileHandleForWriting.close()
            try? stderrPipe.fileHandleForWriting.close()
            try? outRead.close()
            try? errRead.close()
            throw reason
        }
        do {
            try process.run()
            started = true
            lastBasic = Date()
        } catch let launchError {
            lock.unlock()
            try? stdoutPipe.fileHandleForWriting.close()
            try? stderrPipe.fileHandleForWriting.close()
            try? outRead.close()
            try? errRead.close()
            throw SSHError.localPreparationFailure(launchError)
        }
        lock.unlock()

        try? stdoutPipe.fileHandleForWriting.close()
        try? stderrPipe.fileHandleForWriting.close()

        let group = ioGroup
        group.enter()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            defer { try? errRead.close(); group.leave() }
            while let data = SSHStreamPipe.readChunk(from: errRead, maxBytes: 8_192) {
                guard let self else { return }
                if !self.stderrBuffer.append(data) {
                    self.cancel(reason: .outputLimitExceeded)
                    break
                }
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
                let wasStopped: Bool = {
                    self.lock.lock(); defer { self.lock.unlock() }
                    return self.stopReason != nil
                }()
                if !wasStopped {
                    try decoder.finish()
                }
            } catch {
                self?.cancel(reason: .invalidMetrics)
            }
        }

        let watchdog = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        watchdog.schedule(deadline: .now() + 1, repeating: 1)
        watchdog.setEventHandler { [weak self] in self?.checkHealth() }
        watchdog.resume()

        process.waitUntilExit()
        watchdog.cancel()
        _ = group.wait(timeout: .now() + 2)

        lock.lock()
        let reason = stopReason
        let valid = hasBasic
        lock.unlock()

        if let reason { throw reason }
        if process.terminationStatus != 0 {
            throw Self.classifyFailure(stderr: stderrBuffer.string)
        }
        guard valid else { throw SSHError.invalidMetrics }
        return SSHCommandResult(
            standardOutput: "",
            standardError: SSHOutputSanitizer.clean(stderrBuffer.string),
            exitCode: process.terminationStatus
        )
    }

    private func accept(_ frame: LinuxRawFrame) {
        var shouldFireFirst = false
        lock.lock()
        guard stopReason == nil,
              let snapshot = processor.process(frame, slowHibernated: false) else {
            lock.unlock()
            return
        }
        if frame.kind == "basic" {
            hasBasic = true
            lastBasic = Date()
            if !firedFirstFrame {
                firedFirstFrame = true
                shouldFireFirst = true
            }
        }
        onSnapshot(snapshot)
        lock.unlock()
        if shouldFireFirst {
            onFirstFrame?()
        }
    }

    private func checkHealth() {
        lock.lock()
        let stopped = stopReason != nil
        let timeout = SSHTimeoutPolicy(seconds: timeoutSeconds).streamFailure(
            hasSample: hasBasic,
            idleFor: Date().timeIntervalSince(lastBasic)
        )
        lock.unlock()
        if !stopped, let timeout {
            cancel(reason: timeout)
        }
    }

    public func cancel(reason: SSHError = .cancelled) {
        lock.lock()
        if stopReason == nil {
            stopReason = reason
        }
        lock.unlock()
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

    private static func classifyFailure(stderr: String) -> SSHError {
        let lower = stderr.lowercased()
        if lower.contains("revoked") || lower.contains("unauthorized") || lower.contains("forbidden") || lower.contains("policy") {
            return .authenticationFailed
        }
        return .connectionFailed
    }
}

private final class MeshStderrBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ chunk: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard data.count + chunk.count <= 65_536 else { return false }
        data.append(chunk)
        return true
    }

    var string: String {
        lock.lock(); defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self)
    }
}
