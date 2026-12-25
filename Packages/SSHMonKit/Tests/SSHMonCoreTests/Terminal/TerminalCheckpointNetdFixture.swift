#if os(macOS)
import Darwin
import Dispatch
import Foundation
import os
import SSHMonTestSupport
import SwiftTerm
import XCTest
@testable import SSHMonCore

struct R3ClientEvidence: Codable, Sendable {
    let clientPID: Int32
    let ptySessionID: String
    let attachAccessScope: String
    let controlRole: String
    let replayFrom: UInt64
    let replayUntil: UInt64
    let attachedShellGeneration: UInt64
    let pausedAtOffset: UInt64
    let streamGapResumeOffsets: [UInt64]
    let syntheticSegmentCount: Int
    let syntheticByteCount: Int
    let syntheticAnchors: [UInt64]
    let syntheticBeforeGeneration: UInt64?
    let syntheticAfterGeneration: UInt64?
    let syntheticBeforeOffset: UInt64
    let syntheticAfterOffset: UInt64
    let consumerParkedInPause: Bool
    let l2CapacityWaitCount: Int
    let l2PeakBufferedBytes: Int
    let preGapLastRealOffset: UInt64
    let postGapFirstRealOffset: UInt64?
    let postGapLastRealOffset: UInt64
    let totalRealBytes: UInt64
    let parsedOffset: UInt64
    let parsedShellGeneration: UInt64?
    let writableShellGeneration: UInt64?
    let checkpointStreamOffset: UInt64
    let checkpointShellGeneration: UInt64?
    let checkpointSavedAtEpoch: Double
    let restoreGap: Bool
}

/// Counts `claim_control` payloads that reach the wire write hook. A missing log must not be read as zero.
final class AirTTYWireClaimLog: @unchecked Sendable {
    private let frames = OSAllocatedUnfairLock(initialState: 0)

    func observe(frameType: UInt8, payload: Data) {
        guard frameType == AirTTYPTYFrame.control,
              String(decoding: payload, as: UTF8.self).contains("claim_control") else { return }
        frames.withLock { $0 += 1 }
    }

    var claimControlFrames: Int { frames.withLock { $0 } }

    var hooks: AirTTYPTYReadHooks {
        AirTTYPTYReadHooks(onBeforeWireWrite: { [self] type, payload in
            self.observe(frameType: type, payload: payload)
        })
    }
}

/// Single-consumer recording wrapper around real `AirTTYTerminalAttachment` preserving exact order and backpressure.
final class RecordingAttachmentTransport: TerminalPTYTransport {
    struct Summary: Sendable {
        var startedIntents: [AirTTYTerminalOpenIntent] = []
        var claimControlCount = 0
        var attachedInfos: [AirTTYTerminalAttachedInfo] = []
        var streamGapResumeOffsets: [UInt64] = []
        var syntheticSegmentCount = 0
        var syntheticByteCount = 0
        var realSegmentCount = 0
        var firstRealOffset: UInt64?
        var lastRealOffset: UInt64 = 0
        var totalRealBytes: UInt64 = 0
        var maxOutputShellGeneration: UInt64?
        var observedOutputText = ""
    }

    /// `AsyncStream(unfolding:)` invokes `next()` strictly serially from its single consumer.
    private final class Puller: @unchecked Sendable {
        private var iterator: AsyncStream<AirTTYTerminalEvent>.AsyncIterator
        private let owner: RecordingAttachmentTransport
        init(_ stream: AsyncStream<AirTTYTerminalEvent>, owner: RecordingAttachmentTransport) {
            self.iterator = stream.makeAsyncIterator()
            self.owner = owner
        }
        func next() async -> AirTTYTerminalEvent? {
            guard let event = await iterator.next() else { return nil }
            owner.record(event)
            return event
        }
    }

    let wireClaims: AirTTYWireClaimLog?
    private let inner: AirTTYTerminalAttachment
    private let onStart: (@Sendable (AirTTYTerminalOpenIntent) async -> Void)?
    private let lock = OSAllocatedUnfairLock(initialState: Summary())

    init(
        inner: AirTTYTerminalAttachment,
        wireClaims: AirTTYWireClaimLog? = nil,
        onStart: (@Sendable (AirTTYTerminalOpenIntent) async -> Void)? = nil
    ) {
        self.inner = inner
        self.wireClaims = wireClaims
        self.onStart = onStart
    }

    nonisolated var events: AsyncStream<AirTTYTerminalEvent> {
        let puller = Puller(inner.events, owner: self)
        return AsyncStream(unfolding: { await puller.next() })
    }

    func summary() -> Summary { lock.withLock { $0 } }

    fileprivate func record(_ event: AirTTYTerminalEvent) {
        lock.withLock { s in
            switch event {
            case .attached(let info):
                s.attachedInfos.append(info)
            case .streamGap(let resumeAt):
                s.streamGapResumeOffsets.append(resumeAt)
            case .output(let seg):
                if seg.kind == .synthetic {
                    s.syntheticSegmentCount += 1
                    s.syntheticByteCount += seg.bytes.count
                } else {
                    s.realSegmentCount += 1
                    if s.firstRealOffset == nil { s.firstRealOffset = seg.offsets.lowerBound }
                    s.lastRealOffset = seg.offsets.upperBound
                    s.totalRealBytes &+= UInt64(seg.bytes.count)
                    s.maxOutputShellGeneration = max(s.maxOutputShellGeneration ?? 0, seg.shellGeneration)
                    if s.observedOutputText.count < 262_144 {
                        s.observedOutputText.append(String(decoding: seg.bytes, as: UTF8.self))
                    }
                }
            default:
                break
            }
        }
    }

    func start(_ intent: AirTTYTerminalOpenIntent, permit: AirTTYTerminalStartPermit) async -> AirTTYTerminalStartResult {
        lock.withLock { $0.startedIntents.append(intent) }
        if let onStart { await onStart(intent) }
        return await inner.start(intent, permit: permit)
    }

    func write(_ data: Data, token: TerminalWriteToken) async { await inner.write(data, token: token) }
    func claimControl(forSessionID id: String, expectedGeneration gen: UInt64, size: TerminalSize) async throws -> Bool {
        lock.withLock { $0.claimControlCount += 1 }
        return try await inner.claimControl(forSessionID: id, expectedGeneration: gen, size: size)
    }
    func writeImmediately(_ data: Data, forSessionID id: String, token: TerminalWriteToken) async throws -> Bool { try await inner.writeImmediately(data, forSessionID: id, token: token) }
    func resize(_ size: TerminalSize) async { await inner.resize(size) }
    func reconnectNow() async { await inner.reconnectNow() }
    func detach() async { await inner.detach() }
    func close() async { await inner.close() }
}

/// Continuously drains a real `PTYHandle` controller stream so netd's ring never stalls.
final class RealControllerPTYDriver: Sendable {
    private struct State: Sendable {
        var tail = ""
        var totalBytes: UInt64 = 0
        var ended = false
        var waiters: [(marker: String, cont: CheckedContinuation<Bool, Never>)] = []
    }

    let handle: any PTYHandle
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let readerTask: Task<Void, Never>

    init(handle: any PTYHandle) {
        self.handle = handle
        let state = self.state
        self.readerTask = Task.detached(priority: .userInitiated) {
            for await chunk in handle.output {
                let text = String(decoding: chunk, as: UTF8.self)
                let ready: [CheckedContinuation<Bool, Never>] = state.withLock { s in
                    s.totalBytes &+= UInt64(chunk.count)
                    s.tail.append(text)
                    if s.tail.count > 65_536 {
                        s.tail = String(s.tail.suffix(32_768))
                    }
                    var woke: [CheckedContinuation<Bool, Never>] = []
                    s.waiters.removeAll { entry in
                        if s.tail.contains(entry.marker) { woke.append(entry.cont); return true }
                        return false
                    }
                    return woke
                }
                for cont in ready { cont.resume(returning: true) }
            }
            let remaining = state.withLock { s -> [CheckedContinuation<Bool, Never>] in
                s.ended = true
                let list = s.waiters.map(\.cont)
                s.waiters.removeAll()
                return list
            }
            for cont in remaining { cont.resume(returning: false) }
        }
    }

    var totalBytes: UInt64 { state.withLock { $0.totalBytes } }
    var currentTail: String { state.withLock { $0.tail } }

    func sendCommand(_ command: String) async throws {
        try await handle.write(Data((command + "\n").utf8))
    }

    func waitForOutput(containing marker: String, timeout: Duration = airTTYRealProcessTestHangLimit) async throws {
        let matched: Bool = try await withAirTTYTestDeadline("controller output '\(marker)'", timeout: timeout) { [self] in
            if self.state.withLock({ $0.tail.contains(marker) }) { return true }
            return await withCheckedContinuation { cont in
                let immediate: Bool? = self.state.withLock { s in
                    if s.tail.contains(marker) { return true }
                    if s.ended { return false }
                    s.waiters.append((marker, cont))
                    return nil
                }
                if let immediate { cont.resume(returning: immediate) }
            }
        }
        guard matched else {
            throw AirTTYTestWaitError.streamFinished(label: "controller output '\(marker)'")
        }
    }

    func close() async {
        await handle.close()
        await readerTask.value
    }
}

final class PipeLineReader: Sendable {
    let lines: AsyncStream<String>
    init(fileHandle: FileHandle) {
        let (stream, cont) = AsyncStream<String>.makeStream()
        self.lines = stream
        DispatchQueue(label: "com.airtty.test.pipereader").async {
            var buffer = Data()
            while true {
                let chunk = fileHandle.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                while let nl = buffer.firstIndex(of: 0x0A) {
                    let lineData = buffer[..<nl]
                    buffer.removeSubrange(...nl)
                    let line = String(decoding: lineData, as: UTF8.self)
                        .trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
                    cont.yield(line)
                }
            }
            if !buffer.isEmpty {
                cont.yield(String(decoding: buffer, as: UTF8.self))
            }
            cont.finish()
        }
    }
}

@MainActor
final class TerminalCheckpointNetdFixture {
    let root: URL
    let scratch: URL
    let stateDirectory: URL
    let checkpointDirectory: URL
    let socketPath: String
    private var processes: [Process] = []

    init(tag: String) throws {
        root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        scratch = URL(fileURLWithPath: "/tmp/airtty-cp-\(tag)-\(String(UUID().uuidString.prefix(10)))")
        stateDirectory = scratch.appendingPathComponent("state", isDirectory: true)
        checkpointDirectory = scratch.appendingPathComponent("checkpoints", isDirectory: true)
        socketPath = scratch.appendingPathComponent("netd.sock").path
        try FileManager.default.createDirectory(
            at: stateDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.createDirectory(
            at: checkpointDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
    }

    func startNetd() async throws -> Process {
        let netdBinary = try ensureNetdBinary()
        var env = ProcessInfo.processInfo.environment
        env["SHELL"] = "/bin/sh"
        env["HOME"] = scratch.path
        env["PS1"] = "$ "
        return try await launchReady(
            netdBinary,
            arguments: ["daemon", "--state-dir", stateDirectory.path, "--control-socket", socketPath],
            logName: "netd",
            readyPath: socketPath,
            environment: env
        )
    }

    func makeClient() -> ConnectionClient {
        ConnectionClient(transport: UnixSocketTransport(socketPath: socketPath, stateDirectory: stateDirectory.path))
    }

    func ensureCheckpointClientBinary() throws -> URL {
        // `swift test` builds executable targets alongside the test bundle in the active scratch products dir.
        let sibling = Bundle(for: TerminalCheckpointNetdFixture.self)
            .bundleURL.deletingLastPathComponent().appendingPathComponent("TerminalCheckpointClient")
        if FileManager.default.isExecutableFile(atPath: sibling.path) { return sibling }

        let clientScratch = root.appendingPathComponent(".build/p2-02b1b-ii-netd-client", isDirectory: true)
        let swiftPath = findExecutable("swift", fallback: "/usr/bin/swift")
        let pkgPath = root.appendingPathComponent("Packages/SSHMonKit", isDirectory: true).path
        var env = ProcessInfo.processInfo.environment
        let modCache = root.appendingPathComponent(".build/spm-module-cache", isDirectory: true).path
        env["CLANG_MODULE_CACHE_PATH"] = env["CLANG_MODULE_CACHE_PATH"] ?? modCache
        env["SWIFTPM_MODULECACHE_OVERRIDE"] = env["SWIFTPM_MODULECACHE_OVERRIDE"] ?? modCache
        if env["EXTERNAL_TOOLCHAINS_DIR"]?.isEmpty != false, let metalDir = resolveMetalToolchainsDir(environment: env) {
            env["EXTERNAL_TOOLCHAINS_DIR"] = metalDir
        }
        try FileManager.default.createDirectory(atPath: modCache, withIntermediateDirectories: true)

        let buildArgs = [
            "build", "--disable-sandbox",
            "--package-path", pkgPath, "--scratch-path", clientScratch.path,
            "--product", "TerminalCheckpointClient"
        ]
        let buildProc = try launch(
            URL(fileURLWithPath: swiftPath), arguments: buildArgs,
            logName: "build-cp-client", directory: root, environment: env
        )
        buildProc.waitUntilExit()
        guard buildProc.terminationStatus == 0 else { throw failure("build-cp-client") }

        let binPathProc = Process()
        let outPipe = Pipe()
        binPathProc.executableURL = URL(fileURLWithPath: swiftPath)
        binPathProc.arguments = ["build", "--disable-sandbox", "--show-bin-path", "--package-path", pkgPath, "--scratch-path", clientScratch.path]
        binPathProc.currentDirectoryURL = root
        binPathProc.environment = env
        binPathProc.standardOutput = outPipe
        binPathProc.standardError = FileHandle.nullDevice
        try binPathProc.run()
        let binDirData = outPipe.fileHandleForReading.readDataToEndOfFile()
        binPathProc.waitUntilExit()
        let binDir = String(decoding: binDirData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = URL(fileURLWithPath: binDir).appendingPathComponent("TerminalCheckpointClient")
        guard FileManager.default.isExecutableFile(atPath: candidate.path) else {
            throw NSError(domain: "TerminalCheckpointNetdFixture", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "TerminalCheckpointClient binary missing at \(candidate.path)"
            ])
        }
        return candidate
    }

    private func resolveMetalToolchainsDir(environment: [String: String]) -> String? {
        let proc = Process(); let outPipe = Pipe()
        proc.executableURL = URL(fileURLWithPath: findExecutable("xcodebuild", fallback: "/usr/bin/xcodebuild"))
        proc.arguments = ["-showComponent", "MetalToolchain"]
        proc.environment = environment; proc.standardOutput = outPipe; proc.standardError = FileHandle.nullDevice
        do { try proc.run() } catch { return nil }
        let raw = String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else { return nil }
        for line in raw.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("Toolchain Search Path:") {
                let path = trimmed.dropFirst("Toolchain Search Path:".count).trimmingCharacters(in: .whitespaces)
                if !path.isEmpty { return path }
            }
        }
        return nil
    }

    func launchCrashClient(
        binary: URL, sessionID: UUID, ptySessionID: String, accountID: String, hostNodeID: String,
        initialMarker: String, burstDoneMarker: String, postOverflowMarker: String
    ) throws -> (process: Process, stdin: FileHandle, stdoutLines: PipeLineReader, stderrLog: URL) {
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrLog = scratch.appendingPathComponent("crash-client-stderr.log")
        try Data().write(to: stderrLog)
        let errHandle = try FileHandle(forWritingTo: stderrLog)
        defer { do { try errHandle.close() } catch {} }

        let proc = Process()
        proc.executableURL = binary
        proc.arguments = [
            "--socket", socketPath, "--state-dir", stateDirectory.path,
            "--checkpoint-dir", checkpointDirectory.path, "--session-id", sessionID.uuidString,
            "--pty-session-id", ptySessionID, "--account-id", accountID, "--host-node-id", hostNodeID,
            "--initial-marker", initialMarker, "--burst-done-marker", burstDoneMarker,
            "--post-overflow-marker", postOverflowMarker
        ]
        proc.standardInput = stdinPipe; proc.standardOutput = stdoutPipe; proc.standardError = errHandle
        try proc.run()
        processes.append(proc)
        return (proc, stdinPipe.fileHandleForWriting, PipeLineReader(fileHandle: stdoutPipe.fileHandleForReading), stderrLog)
    }

    func stop() {
        for process in processes.reversed() where process.isRunning {
            let sem = DispatchSemaphore(value: 0)
            process.terminationHandler = { _ in sem.signal() }
            process.terminate()
            if sem.wait(timeout: .now() + .seconds(2)) == .timedOut, process.isRunning {
                Darwin.kill(process.processIdentifier, SIGKILL)
            }
            process.waitUntilExit()
        }
        do { try FileManager.default.removeItem(at: scratch) } catch {}
    }

    func diagnostics() -> String {
        ["netd", "build-netd", "build-cp-client", "crash-client-stderr"].compactMap { name -> String? in
            let url = scratch.appendingPathComponent(name + ".log")
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            do { return "=== \(name).log ===\n" + (try String(contentsOf: url, encoding: .utf8)) }
            catch { return nil }
        }.joined(separator: "\n")
    }

    private func ensureNetdBinary() throws -> URL {
        let fixtureDir = root.appendingPathComponent(".build/p2-02b1b-ii-netd-fixture", isDirectory: true)
        let netdURL = fixtureDir.appendingPathComponent("sshmon-netd")
        if FileManager.default.isExecutableFile(atPath: netdURL.path) { return netdURL }

        try FileManager.default.createDirectory(at: fixtureDir, withIntermediateDirectories: true)
        let script = root.appendingPathComponent("scripts/build-netd-fixture.sh").path
        let proc = try launch(
            URL(fileURLWithPath: "/bin/bash"),
            arguments: [script, fixtureDir.path],
            logName: "build-netd",
            directory: root,
            environment: ProcessInfo.processInfo.environment
        )
        proc.waitUntilExit()
        if proc.terminationStatus == 0, FileManager.default.isExecutableFile(atPath: netdURL.path) {
            return netdURL
        }
        // Worktrees without a populated .build/gopath fall back to building from current mesh source via host Go cache.
        var env = ProcessInfo.processInfo.environment
        env["GOTOOLCHAIN"] = env["GOTOOLCHAIN"] ?? "local"
        env["GOSUMDB"] = env["GOSUMDB"] ?? "off"
        let goBin = URL(fileURLWithPath: findExecutable("go", fallback: "/opt/homebrew/bin/go"))
        let fallback = try launch(
            goBin,
            arguments: ["build", "-mod=readonly", "-o", netdURL.path, "./netd/cmd/sshmon-netd"],
            logName: "build-netd",
            directory: root.appendingPathComponent("mesh", isDirectory: true),
            environment: env
        )
        fallback.waitUntilExit()
        guard fallback.terminationStatus == 0, FileManager.default.isExecutableFile(atPath: netdURL.path) else {
            throw failure("build-netd")
        }
        return netdURL
    }

    private func findExecutable(_ name: String, fallback: String) -> String {
        let paths = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        for dir in paths {
            let candidate = URL(fileURLWithPath: dir).appendingPathComponent(name).path
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return fallback
    }

    private func launchReady(
        _ binary: URL, arguments: [String], logName: String, readyPath: String, environment: [String: String]
    ) async throws -> Process {
        let dirFD = Darwin.open(scratch.path, O_EVTONLY | O_CLOEXEC)
        guard dirFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let (events, cont) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: dirFD, eventMask: .write, queue: .global())
        let check: @Sendable () -> Void = { if FileManager.default.fileExists(atPath: readyPath) { cont.yield(()) } }
        source.setRegistrationHandler(handler: check)
        source.setEventHandler(handler: check)
        source.setCancelHandler { @Sendable in _ = Darwin.close(dirFD) }
        source.activate()
        defer { source.cancel(); cont.finish() }
        let proc = try launch(binary, arguments: arguments, logName: logName, environment: environment) { _ in cont.finish() }
        do {
            try await nextAirTTYTestEvent(events, "\(logName) ready at \(readyPath)", timeout: airTTYRealProcessTestHangLimit)
        } catch AirTTYTestWaitError.streamFinished {
            throw failure(logName)
        }
        guard proc.isRunning else { throw failure(logName) }
        return proc
    }

    private func launch(
        _ binary: URL, arguments: [String], logName: String, directory: URL? = nil,
        environment: [String: String]? = nil, onExit: (@Sendable (Process) -> Void)? = nil
    ) throws -> Process {
        let logFile = scratch.appendingPathComponent(logName + ".log")
        try Data().write(to: logFile)
        let out = try FileHandle(forWritingTo: logFile)
        defer { do { try out.close() } catch {} }
        let proc = Process()
        proc.executableURL = binary
        proc.arguments = arguments
        proc.currentDirectoryURL = directory ?? scratch
        proc.environment = environment
        proc.standardOutput = out
        proc.standardError = out
        proc.terminationHandler = onExit
        try proc.run()
        processes.append(proc)
        return proc
    }

    private func failure(_ logName: String) -> NSError {
        let url = scratch.appendingPathComponent(logName + ".log")
        let body: String
        do { body = try String(contentsOf: url, encoding: .utf8) } catch { body = "(no log)" }
        return NSError(domain: "TerminalCheckpointNetdFixture", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "\(logName) failed:\n\(body)"
        ])
    }
}
#endif
