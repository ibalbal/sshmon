#if os(macOS)
import Darwin
import Foundation
import SSHMonCore

/// Lock-protected incremental parser sink used by `BotCLIRunner.runRemoteStreamingTurn`.
final class BotSynchronizedRemoteParser: @unchecked Sendable {
    private let lock = NSLock()
    private var parser: BotCLIStreamParser
    private let continuation: AsyncStream<BotCLIStreamEvent>.Continuation
    private var stderrTail = Data()
    private let maxStderrTailBytes: Int

    init(
        engine: String,
        continuation: AsyncStream<BotCLIStreamEvent>.Continuation,
        maxStderrTailBytes: Int
    ) {
        self.parser = BotCLIStreamParser(engine: engine)
        self.continuation = continuation
        self.maxStderrTailBytes = maxStderrTailBytes
    }

    func consume(line: String, isStderr: Bool) {
        let events: [BotCLIStreamEvent] = lock.withLock {
            if isStderr { appendBoundedTail(&stderrTail, chunk: Data((line + "\n").utf8), limit: maxStderrTailBytes) }
            return parser.parseLine(line, isStderr: isStderr).map { $0.redacted() }
        }
        for event in events { continuation.yield(event) }
    }

    func finish(exitCode: Int32) {
        let events: [BotCLIStreamEvent] = lock.withLock {
            let tail = BotSecretRedactor.redactExcerpt(
                String(decoding: stderrTail, as: UTF8.self),
                maxCharacters: 4_000
            )
            return parser.finish(exitCode: exitCode, stderrTail: tail).map { $0.redacted() }
        }
        for event in events { continuation.yield(event) }
    }

    func finishCancelled() {
        let shouldEmit: Bool = lock.withLock { !parser.didEmitTerminalEvent }
        if shouldEmit { continuation.yield(.failed(message: "已取消执行", exitCode: nil)) }
    }

    func finish(errorMessage: String) {
        let redacted = BotSecretRedactor.redact(errorMessage)
        let events: [BotCLIStreamEvent] = lock.withLock {
            var out = parser.parseLine(redacted, isStderr: true).map { $0.redacted() }
            if !parser.didEmitTerminalEvent {
                out.append(.failed(message: redacted, exitCode: nil))
            }
            return out
        }
        for event in events { continuation.yield(event) }
    }
}

/// Strictly bounded newline splitter enforcing `BotCLIStreamParser.maxLineBytes` (256 KiB).
struct BotBoundedLineAccumulator {
    let maxBytes: Int
    private var buffer = Data()
    private var discardingOversized = false

    init(maxBytes: Int = BotCLIStreamParser.maxLineBytes) {
        self.maxBytes = maxBytes
    }

    mutating func append(_ chunk: Data, onLine: (Data) -> Void) {
        var cursor = chunk.startIndex
        while cursor < chunk.endIndex {
            if let nl = chunk[cursor...].firstIndex(of: 0x0A) {
                let piece = chunk[cursor..<nl]
                if discardingOversized {
                    onLine(oversizedMarkerPayload())
                    buffer.removeAll(keepingCapacity: true)
                    discardingOversized = false
                } else if buffer.count + piece.count > maxBytes {
                    buffer.append(piece.prefix(max(0, maxBytes - buffer.count)))
                    onLine(oversizedMarkerPayload())
                    buffer.removeAll(keepingCapacity: true)
                } else {
                    buffer.append(piece)
                    onLine(buffer)
                    buffer.removeAll(keepingCapacity: true)
                }
                cursor = chunk.index(after: nl)
            } else {
                let piece = chunk[cursor...]
                if !discardingOversized {
                    if buffer.count + piece.count > maxBytes {
                        buffer.append(piece.prefix(max(0, maxBytes - buffer.count)))
                        discardingOversized = true
                    } else {
                        buffer.append(piece)
                    }
                }
                break
            }
        }
    }

    mutating func flush(onLine: (Data) -> Void) {
        if discardingOversized {
            onLine(oversizedMarkerPayload())
            buffer.removeAll(keepingCapacity: false)
            discardingOversized = false
        } else if !buffer.isEmpty {
            onLine(buffer)
            buffer.removeAll(keepingCapacity: false)
        }
    }

    private func oversizedMarkerPayload() -> Data {
        var out = buffer
        if out.count <= maxBytes {
            out.append(contentsOf: repeatElement(UInt8(0x20), count: (maxBytes - out.count) + 1))
        }
        return out
    }
}

/// Non-blocking `Foundation.Process` lifecycle controller backed by `Pipe.readabilityHandler`
/// with graceful `SIGINT` -> grace -> `SIGTERM` -> `SIGKILL` escalation and clean reaping.
final class BotLocalProcessRun: @unchecked Sendable {
    private let lock = NSLock()
    private let stdoutReadLock = NSLock()
    private let stderrReadLock = NSLock()
    private let process = Process()
    private let outPipe = Pipe()
    private let errPipe = Pipe()
    private let continuation: AsyncStream<BotCLIStreamEvent>.Continuation
    private let maxStderrTailBytes: Int
    private let postExitDrainSeconds: TimeInterval
    private let postTermKillDelaySeconds: TimeInterval
    private let onFinished: @Sendable () -> Void

    private var parser: BotCLIStreamParser
    private var stdoutAcc = BotBoundedLineAccumulator()
    private var stderrAcc = BotBoundedLineAccumulator()
    private var stderrTail = Data()
    private var launched = false
    private var stdoutClosed = false
    private var stderrClosed = false
    private var processExited = false
    private var exitCode: Int32 = 0
    private var cancelled = false
    private var cancelEscalated = false
    private var finalized = false
    private var termWorkItem: DispatchWorkItem?
    private var killWorkItem: DispatchWorkItem?
    private var drainWorkItem: DispatchWorkItem?
    private var exitWaiters: [CheckedContinuation<Void, Never>] = []

    init(
        engine: String,
        continuation: AsyncStream<BotCLIStreamEvent>.Continuation,
        maxStderrTailBytes: Int,
        postExitDrainSeconds: TimeInterval,
        postTermKillDelaySeconds: TimeInterval,
        onFinished: @escaping @Sendable () -> Void
    ) {
        self.parser = BotCLIStreamParser(engine: engine)
        self.continuation = continuation
        self.maxStderrTailBytes = maxStderrTailBytes
        self.postExitDrainSeconds = postExitDrainSeconds
        self.postTermKillDelaySeconds = postTermKillDelaySeconds
        self.onFinished = onFinished
    }

    func launch(
        binaryPath: String,
        arguments: [String],
        currentDirectoryURL: URL,
        environment: [String: String],
        defaultCancelGraceSeconds: TimeInterval
    ) -> String? {
        process.executableURL = URL(fileURLWithPath: binaryPath)
        process.arguments = arguments
        process.currentDirectoryURL = currentDirectoryURL
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = outPipe
        process.standardError = errPipe

        let outRead = outPipe.fileHandleForReading
        let errRead = errPipe.fileHandleForReading

        outRead.readabilityHandler = { [weak self] handle in
            self?.handleReadable(handle, isStderr: false)
        }
        errRead.readabilityHandler = { [weak self] handle in
            self?.handleReadable(handle, isStderr: true)
        }
        process.terminationHandler = { [weak self] proc in
            self?.handleTermination(status: proc.terminationStatus)
        }

        do {
            try process.run()
        } catch {
            outRead.readabilityHandler = nil
            errRead.readabilityHandler = nil
            closePipeHandles()
            markAbortedBeforeLaunch()
            return "Failed to launch CLI: \(error.localizedDescription)"
        }

        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()

        let shouldCancelNow: Bool = lock.withLock {
            launched = true
            guard cancelled && !processExited && !cancelEscalated else { return false }
            cancelEscalated = true
            return true
        }
        if shouldCancelNow {
            startCancelSequence(graceSeconds: defaultCancelGraceSeconds)
        }
        return nil
    }

    func requestCancel(graceSeconds: TimeInterval) {
        let shouldStart: Bool = lock.withLock {
            cancelled = true
            guard launched, !processExited, !cancelEscalated else { return false }
            cancelEscalated = true
            return true
        }
        if shouldStart {
            startCancelSequence(graceSeconds: graceSeconds)
        }
    }

    func waitForExit() async {
        await withCheckedContinuation { cont in
            let alreadyDone: Bool = lock.withLock {
                if finalized { return true }
                exitWaiters.append(cont)
                return false
            }
            if alreadyDone { cont.resume() }
        }
    }

    private func startCancelSequence(graceSeconds: TimeInterval) {
        let pid = process.processIdentifier
        guard pid > 0, process.isRunning else { return }
        _ = Darwin.kill(pid, SIGINT)

        let termItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let stillAlive = self.lock.withLock { !self.processExited }
            guard stillAlive, self.process.isRunning else { return }
            _ = Darwin.kill(pid, SIGTERM)

            let killItem = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let aliveAfterTerm = self.lock.withLock { !self.processExited }
                if aliveAfterTerm && self.process.isRunning {
                    _ = Darwin.kill(pid, SIGKILL)
                }
            }
            self.lock.withLock {
                if !self.processExited { self.killWorkItem = killItem }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(
                deadline: .now() + self.postTermKillDelaySeconds,
                execute: killItem
            )
        }
        lock.withLock {
            if !processExited { termWorkItem = termItem }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + graceSeconds, execute: termItem)
    }

    private func handleReadable(_ handle: FileHandle, isStderr: Bool) {
        let readLock = isStderr ? stderrReadLock : stdoutReadLock
        let chunk: Data? = readLock.withLock {
            let alreadyClosed = lock.withLock { isStderr ? stderrClosed : stdoutClosed }
            guard !alreadyClosed else { return nil }
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            return data
        }
        guard let chunk else { return }

        if chunk.isEmpty {
            let flushed = lock.withLock { () -> [BotCLIStreamEvent] in
                var out: [BotCLIStreamEvent] = []
                if isStderr {
                    stderrAcc.flush { out.append(contentsOf: parser.parseLineData($0, isStderr: true)) }
                    stderrClosed = true
                } else {
                    stdoutAcc.flush { out.append(contentsOf: parser.parseLineData($0, isStderr: false)) }
                    stdoutClosed = true
                }
                return out.map { $0.redacted() }
            }
            for ev in flushed { continuation.yield(ev) }
            tryFinalize(forceClosePipes: false)
            return
        }

        let events = lock.withLock { () -> [BotCLIStreamEvent] in
            var out: [BotCLIStreamEvent] = []
            if isStderr {
                appendBoundedTail(&stderrTail, chunk: chunk, limit: maxStderrTailBytes)
                stderrAcc.append(chunk) { out.append(contentsOf: parser.parseLineData($0, isStderr: true)) }
            } else {
                stdoutAcc.append(chunk) { out.append(contentsOf: parser.parseLineData($0, isStderr: false)) }
            }
            return out.map { $0.redacted() }
        }
        for ev in events { continuation.yield(ev) }
    }

    private func handleTermination(status: Int32) {
        let (pendingTerm, pendingKill, needDrainTimer): (DispatchWorkItem?, DispatchWorkItem?, Bool) = lock.withLock {
            processExited = true
            exitCode = status
            let t = termWorkItem; termWorkItem = nil
            let k = killWorkItem; killWorkItem = nil
            return (t, k, !(stdoutClosed && stderrClosed))
        }
        pendingTerm?.cancel()
        pendingKill?.cancel()

        if needDrainTimer {
            let drain = DispatchWorkItem { [weak self] in
                self?.tryFinalize(forceClosePipes: true)
            }
            lock.withLock {
                if !finalized { drainWorkItem = drain }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + postExitDrainSeconds, execute: drain)
        }
        tryFinalize(forceClosePipes: false)
    }

    private func tryFinalize(forceClosePipes: Bool) {
        if forceClosePipes {
            stdoutReadLock.withLock {
                outPipe.fileHandleForReading.readabilityHandler = nil
                lock.withLock { stdoutClosed = true }
            }
            stderrReadLock.withLock {
                errPipe.fileHandleForReading.readabilityHandler = nil
                lock.withLock { stderrClosed = true }
            }
        }

        let payload: (events: [BotCLIStreamEvent], waiters: [CheckedContinuation<Void, Never>], drain: DispatchWorkItem?)? =
            lock.withLock {
                guard !finalized, processExited, stdoutClosed, stderrClosed else { return nil }
                finalized = true
                let drain = drainWorkItem; drainWorkItem = nil
                var out: [BotCLIStreamEvent] = []
                stdoutAcc.flush { out.append(contentsOf: parser.parseLineData($0, isStderr: false)) }
                stderrAcc.flush { out.append(contentsOf: parser.parseLineData($0, isStderr: true)) }
                let tail = BotSecretRedactor.redactExcerpt(
                    String(decoding: stderrTail, as: UTF8.self),
                    maxCharacters: 4_000
                )
                if cancelled {
                    if !parser.didEmitTerminalEvent {
                        out.append(.failed(message: "已取消执行", exitCode: Int(exitCode)))
                    }
                } else {
                    out.append(contentsOf: parser.finish(exitCode: exitCode, stderrTail: tail))
                }
                let waiters = exitWaiters
                exitWaiters.removeAll()
                return (out.map { $0.redacted() }, waiters, drain)
            }

        guard let payload else { return }
        payload.drain?.cancel()
        stdoutReadLock.withLock { try? outPipe.fileHandleForReading.close() }
        stderrReadLock.withLock { try? errPipe.fileHandleForReading.close() }
        for ev in payload.events { continuation.yield(ev) }
        // The runner finishes the stream after retiring this run from its registry.
        for waiter in payload.waiters { waiter.resume() }
        onFinished()
    }

    private func closePipeHandles() {
        try? outPipe.fileHandleForReading.close()
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForReading.close()
        try? errPipe.fileHandleForWriting.close()
    }

    private func markAbortedBeforeLaunch() {
        let waiters: [CheckedContinuation<Void, Never>] = lock.withLock {
            finalized = true
            processExited = true
            stdoutClosed = true
            stderrClosed = true
            let w = exitWaiters; exitWaiters.removeAll()
            return w
        }
        for waiter in waiters { waiter.resume() }
    }
}

private func appendBoundedTail(_ buffer: inout Data, chunk: Data, limit: Int) {
    guard limit > 0, !chunk.isEmpty else { return }
    if chunk.count >= limit {
        buffer = Data(chunk.suffix(limit))
        return
    }
    let overflow = (buffer.count + chunk.count) - limit
    if overflow > 0 { buffer.removeFirst(overflow) }
    buffer.append(chunk)
}
#endif
