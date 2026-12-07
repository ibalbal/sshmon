#if os(macOS)
import Darwin
import Foundation

struct LocalSubprocessResult: Sendable {
    let stdout: Data
    let stderr: Data
    let exitCode: Int32
    let stdoutTruncated: Bool
}

enum LocalSubprocessError: Error, Sendable {
    case executableMissing(String)
    case launchFailed(String)
    case timedOut
    case outputLimitExceeded(Int)
}

/// Safe, direct-argv, SIGPIPE-free local subprocess execution helper with bounded pipes and timeout.
/// Never invokes a shell.
enum LocalSubprocessRunner {
    static func run(
        executablePath: String,
        arguments: [String],
        currentDirectoryURL: URL? = nil,
        environment: [String: String]? = nil,
        stdinData: Data? = nil,
        timeout: TimeInterval = 30,
        maxStdoutBytes: Int = 2 * 1_024 * 1_024,
        maxStderrBytes: Int = 262_144,
        truncateStdoutOnLimit: Bool = false
    ) async throws -> LocalSubprocessResult {
        guard FileManager.default.isExecutableFile(atPath: executablePath) else {
            throw LocalSubprocessError.executableMissing(executablePath)
        }
        let state = CancelState()
        return try await SSHBlockingExecutor.run(onCancel: {
            state.cancel(asTimeout: false)
        }) {
            try runBlocking(
                executablePath: executablePath,
                arguments: arguments,
                currentDirectoryURL: currentDirectoryURL,
                environment: environment,
                stdinData: stdinData,
                timeout: timeout,
                maxStdoutBytes: max(1, maxStdoutBytes),
                maxStderrBytes: max(1, maxStderrBytes),
                truncateStdoutOnLimit: truncateStdoutOnLimit,
                state: state
            )
        }
    }

    private static func runBlocking(
        executablePath: String,
        arguments: [String],
        currentDirectoryURL: URL?,
        environment: [String: String]?,
        stdinData: Data?,
        timeout: TimeInterval,
        maxStdoutBytes: Int,
        maxStderrBytes: Int,
        truncateStdoutOnLimit: Bool,
        state: CancelState
    ) throws -> LocalSubprocessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        process.currentDirectoryURL = currentDirectoryURL
        if let environment {
            process.environment = environment
        }

        let outPipe = Pipe()
        let errPipe = Pipe()
        let inPipe = Pipe()
        let outRead = outPipe.fileHandleForReading
        let errRead = errPipe.fileHandleForReading
        let inWrite = inPipe.fileHandleForWriting
        if fcntl(inWrite.fileDescriptor, F_SETNOSIGPIPE, 1) != 0 {
            let err = errno
            closeAll([outPipe.fileHandleForWriting, errPipe.fileHandleForWriting, outRead, errRead, inPipe.fileHandleForReading, inWrite])
            throw LocalSubprocessError.launchFailed("fcntl(F_SETNOSIGPIPE) failed (errno \(err))")
        }

        process.standardOutput = outPipe
        process.standardError = errPipe
        process.standardInput = inPipe

        guard state.register(process) else {
            closeAll([outPipe.fileHandleForWriting, errPipe.fileHandleForWriting, outRead, errRead, inPipe.fileHandleForReading, inWrite])
            throw CancellationError()
        }

        do {
            try process.run()
        } catch {
            closeAll([outPipe.fileHandleForWriting, errPipe.fileHandleForWriting, outRead, errRead, inPipe.fileHandleForReading, inWrite])
            throw LocalSubprocessError.launchFailed(error.localizedDescription)
        }
        state.markLaunched()

        closeAll([outPipe.fileHandleForWriting, errPipe.fileHandleForWriting, inPipe.fileHandleForReading])

        let stdoutBox = BoundedBuffer(limit: maxStdoutBytes)
        let stderrBox = BoundedBuffer(limit: maxStderrBytes)
        let group = DispatchGroup()

        group.enter()
        DispatchQueue.global(qos: .utility).async {
            defer { try? outRead.close(); group.leave() }
            readLoop(handle: outRead) { chunk in
                if !stdoutBox.append(chunk) {
                    state.terminateForLimit(truncated: truncateStdoutOnLimit)
                    return false
                }
                return true
            }
        }

        group.enter()
        DispatchQueue.global(qos: .utility).async {
            defer { try? errRead.close(); group.leave() }
            readLoop(handle: errRead) { chunk in
                _ = stderrBox.append(chunk)
                return true
            }
        }

        if let stdinData, !stdinData.isEmpty {
            group.enter()
            DispatchQueue.global(qos: .utility).async {
                defer { try? inWrite.close(); group.leave() }
                writeAllNoSigPipe(stdinData, fd: inWrite.fileDescriptor)
            }
        } else {
            try? inWrite.close()
        }

        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + max(0.2, timeout))
        timer.setEventHandler { state.cancel(asTimeout: true) }
        timer.resume()

        process.waitUntilExit()
        state.markExited()
        timer.cancel()
        _ = group.wait(timeout: .now() + 2)

        let outcome = state.snapshot()
        if outcome.cancelled { throw CancellationError() }
        if outcome.timedOut { throw LocalSubprocessError.timedOut }
        if outcome.exceededLimit && !outcome.truncated {
            throw LocalSubprocessError.outputLimitExceeded(maxStdoutBytes)
        }
        return LocalSubprocessResult(
            stdout: stdoutBox.data(),
            stderr: stderrBox.data(),
            exitCode: process.terminationStatus,
            stdoutTruncated: stdoutBox.wasTruncated
        )
    }

    private static func readLoop(handle: FileHandle, onChunk: (Data) -> Bool) {
        var buf = [UInt8](repeating: 0, count: 16_384)
        let fd = handle.fileDescriptor
        while true {
            let n = buf.withUnsafeMutableBytes { raw -> Int in
                while true {
                    let count = Darwin.read(fd, raw.baseAddress!, raw.count)
                    if count < 0 && errno == EINTR { continue }
                    return count
                }
            }
            if n <= 0 { break }
            if !onChunk(Data(buf[0..<n])) { break }
        }
    }

    private static func writeAllNoSigPipe(_ data: Data, fd: Int32) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { break }
                offset += n
            }
        }
    }

    private static func closeAll(_ handles: [FileHandle]) {
        for handle in handles { try? handle.close() }
    }
}

private final class BoundedBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var storage = Data()
    private var truncated = false

    init(limit: Int) {
        self.limit = limit
    }

    var wasTruncated: Bool {
        lock.withLock { truncated }
    }

    func append(_ chunk: Data) -> Bool {
        lock.withLock {
            let remaining = limit - storage.count
            if chunk.count <= remaining {
                storage.append(chunk)
                return true
            }
            if remaining > 0 {
                storage.append(chunk.prefix(remaining))
            }
            truncated = true
            return false
        }
    }

    func data() -> Data {
        lock.withLock { storage }
    }
}

private final class CancelState: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var launched = false
    private var exited = false
    private var cancelled = false
    private var timedOut = false
    private var exceededLimit = false
    private var truncated = false
    private var sigkillWorkItem: DispatchWorkItem?

    func register(_ proc: Process) -> Bool {
        lock.withLock {
            if cancelled { return false }
            process = proc
            return true
        }
    }

    func markLaunched() {
        let shouldKill: Process? = lock.withLock {
            launched = true
            return (cancelled || timedOut || exceededLimit) && !exited ? process : nil
        }
        terminate(shouldKill)
    }

    func markExited() {
        let pending: DispatchWorkItem? = lock.withLock {
            exited = true
            let item = sigkillWorkItem
            sigkillWorkItem = nil
            return item
        }
        pending?.cancel()
    }

    func cancel(asTimeout: Bool) {
        let proc: Process? = lock.withLock {
            if asTimeout {
                if !cancelled && !exceededLimit { timedOut = true }
            } else {
                cancelled = true
            }
            return launched && !exited ? process : nil
        }
        terminate(proc)
    }

    func terminateForLimit(truncated isTrunc: Bool) {
        let proc: Process? = lock.withLock {
            exceededLimit = true
            truncated = isTrunc
            return launched && !exited ? process : nil
        }
        terminate(proc)
    }

    func snapshot() -> (cancelled: Bool, timedOut: Bool, exceededLimit: Bool, truncated: Bool) {
        lock.withLock { (cancelled, timedOut, exceededLimit, truncated) }
    }

    private func terminate(_ proc: Process?) {
        guard let proc, proc.isRunning else { return }
        proc.terminate()
        let pid = proc.processIdentifier
        guard pid > 0 else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let stillActive = self.lock.withLock { !self.exited }
            if stillActive && proc.isRunning {
                _ = Darwin.kill(pid, SIGKILL)
            }
        }
        let (scheduled, previous): (Bool, DispatchWorkItem?) = lock.withLock {
            guard !exited else { return (false, nil) }
            let old = sigkillWorkItem
            sigkillWorkItem = work
            return (true, old)
        }
        previous?.cancel()
        if scheduled {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.8, execute: work)
        }
    }
}
#endif
