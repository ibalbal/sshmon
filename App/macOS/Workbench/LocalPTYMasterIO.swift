import Darwin
import Foundation

/// Thread-safe non-blocking master PTY descriptor with bounded `DispatchSourceWrite` buffering.
/// Holds `lock` across `ioctl`, non-blocking `read`/`write`, and final `close` so FD reuse races
/// are impossible, cancels `readSource` immediately on EOF, and never calls `usleep` on `ioQueue`.
final class PTYMasterDescriptorBox: @unchecked Sendable {
    static let maxPendingWriteBytes = 1_048_576

    private let lock = NSLock()
    private let ioQueue: DispatchQueue
    private var fd: Int32
    private var closed = false
    private var pendingWrite = Data()
    private var readSource: (any DispatchSourceRead)?
    private var writeSource: (any DispatchSourceWrite)?
    private var writeSuspended = false
    private var readCancelled = false
    private var writeCancelled = false
    private var activeSourceCount = 0

    init(fd: Int32, ioQueue: DispatchQueue) {
        self.fd = fd
        self.ioQueue = ioQueue
    }

    deinit {
        closeOnce()
    }

    var pendingWriteCount: Int { lock.withLock { pendingWrite.count } }

    func foregroundProcessGroup() -> pid_t? {
        lock.withLock {
            guard !closed, fd >= 0 else { return nil }
            var pgrp: pid_t = 0
            return ioctl(fd, TIOCGPGRP, &pgrp) == 0 ? pgrp : nil
        }
    }

    func startIO(
        onData: @escaping @Sendable ([UInt8]) -> Void,
        onEOF: @escaping @Sendable () -> Void
    ) {
        lock.lock()
        guard !closed, fd >= 0, readSource == nil else { lock.unlock(); return }
        let descriptor = fd
        let reader = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: ioQueue)
        let writer = DispatchSource.makeWriteSource(fileDescriptor: descriptor, queue: ioQueue)
        readSource = reader
        writeSource = writer
        writeSuspended = true
        activeSourceCount = 2
        lock.unlock()

        reader.setEventHandler { [weak self] in
            guard let self else { return }
            let chunk = self.readAvailable()
            if !chunk.bytes.isEmpty { onData(chunk.bytes) }
            if chunk.eof {
                self.cancelReadSource()
                onEOF()
            }
        }
        reader.setCancelHandler { [self] in self.sourceDidCancel() }

        writer.setEventHandler { [weak self] in self?.flushPendingWrites() }
        writer.setCancelHandler { [self] in self.sourceDidCancel() }

        reader.resume()
    }

    func readAvailable() -> (bytes: [UInt8], eof: Bool) {
        var collected: [UInt8] = []
        var buf = [UInt8](repeating: 0, count: 16_384)
        while collected.count < 131_072 {
            let outcome: (Int, Int32) = lock.withLock {
                guard !closed, fd >= 0 else { return (0, 0) }
                let n = buf.withUnsafeMutableBytes { raw in Darwin.read(fd, raw.baseAddress!, raw.count) }
                return (n, n < 0 ? errno : 0)
            }
            if outcome.0 > 0 {
                collected.append(contentsOf: buf[0..<outcome.0])
                if outcome.0 < buf.count { break }
            } else if outcome.0 == 0 {
                return (collected, true)
            } else if outcome.1 == EINTR {
                continue
            } else if outcome.1 == EAGAIN || outcome.1 == EWOULDBLOCK {
                break
            } else {
                return (collected, true)
            }
        }
        return (collected, false)
    }

    func enqueueWrite(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        var sourceToResume: (any DispatchSourceWrite)?
        lock.lock()
        guard !closed, fd >= 0 else { lock.unlock(); return }
        var offset = 0
        if pendingWrite.isEmpty {
            offset = writeNonBlockingLocked(bytes)
        }
        if offset >= 0 && offset < bytes.count {
            let room = max(0, Self.maxPendingWriteBytes - pendingWrite.count)
            if room > 0 {
                pendingWrite.append(contentsOf: bytes[offset..<min(bytes.count, offset + room)])
            }
            if !pendingWrite.isEmpty && writeSuspended && !writeCancelled, let w = writeSource {
                writeSuspended = false
                sourceToResume = w
            }
        }
        lock.unlock()
        sourceToResume?.resume()
    }

    func flushPendingWrites() {
        var sourceToSuspend: (any DispatchSourceWrite)?
        lock.lock()
        guard !closed, fd >= 0 else { lock.unlock(); return }
        if !pendingWrite.isEmpty {
            let snapshot = Array(pendingWrite)
            let written = writeNonBlockingLocked(snapshot)
            if written < 0 {
                pendingWrite.removeAll(keepingCapacity: false)
            } else if written > 0 {
                pendingWrite.removeFirst(min(written, pendingWrite.count))
            }
        }
        if pendingWrite.isEmpty && !writeSuspended && !writeCancelled, let w = writeSource {
            writeSuspended = true
            sourceToSuspend = w
        }
        lock.unlock()
        sourceToSuspend?.suspend()
    }

    private func writeNonBlockingLocked(_ bytes: [UInt8]) -> Int {
        var offset = 0
        bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            while offset < raw.count {
                let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if n > 0 { offset += n }
                else if n < 0 && errno == EINTR { continue }
                else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) { break }
                else { offset = -1; break }
            }
        }
        return offset
    }

    func resize(cols: UInt16, rows: UInt16) {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, fd >= 0 else { return }
        var ws = winsize(ws_row: rows, ws_col: cols, ws_xpixel: 0, ws_ypixel: 0)
        _ = ioctl(fd, TIOCSWINSZ, &ws)
    }

    func cancelReadSource() {
        let reader: (any DispatchSourceRead)? = lock.withLock {
            guard !readCancelled, let r = readSource else { return nil }
            readCancelled = true; readSource = nil; return r
        }
        reader?.cancel()
    }

    func closeOnce() {
        var reader: (any DispatchSourceRead)?
        var writer: (any DispatchSourceWrite)?
        var wasSuspended = false
        lock.lock()
        closed = true
        pendingWrite.removeAll(keepingCapacity: false)
        if !readCancelled, let r = readSource {
            readCancelled = true; readSource = nil; reader = r
        }
        if !writeCancelled, let w = writeSource {
            writeCancelled = true; wasSuspended = writeSuspended
            writeSuspended = false; writeSource = nil; writer = w
        }
        if activeSourceCount == 0 && fd >= 0 {
            let closing = fd; fd = -1
            Darwin.close(closing)
        }
        lock.unlock()
        reader?.cancel()
        if let writer {
            writer.cancel()
            if wasSuspended { writer.resume() }
        }
    }

    private func sourceDidCancel() {
        lock.lock()
        activeSourceCount = max(0, activeSourceCount - 1)
        if activeSourceCount == 0 && fd >= 0 {
            let closing = fd; fd = -1
            Darwin.close(closing)
        }
        lock.unlock()
    }
}

/// Thread-safe handle binding a spawned PTY child PID to its I/O box and exit source so
/// `stop()` and `nonisolated deinit` safely cancel sources and reap without zombies.
final class LocalPTYChildHandle: @unchecked Sendable {
    let initialPID: pid_t
    let box: PTYMasterDescriptorBox
    private let ioQueue: DispatchQueue
    private let lock = NSLock()
    private var activePID: pid_t
    private var exitSource: (any DispatchSourceProcess)?

    init(pid: pid_t, box: PTYMasterDescriptorBox, ioQueue: DispatchQueue) {
        self.initialPID = pid
        self.activePID = pid
        self.box = box
        self.ioQueue = ioQueue
    }

    deinit {
        terminateAndReap()
    }

    func start(
        onData: @escaping @Sendable ([UInt8]) -> Void,
        onExit: @escaping @Sendable ([UInt8], Int32) -> Void
    ) {
        #if !SSHMON_MAS
        box.startIO(onData: onData, onEOF: {})
        let source = DispatchSource.makeProcessSource(identifier: initialPID, eventMask: .exit, queue: ioQueue)
        let installed: Bool = lock.withLock {
            guard activePID > 0 else { return false }
            exitSource = source
            return true
        }
        guard installed else { source.cancel(); return }
        source.setEventHandler { [weak self] in
            guard let self else { return }
            self.cancelExitSource()
            guard let pid = self.claimPID() else { return }
            LocalPTYProcessTransport.reapQueue.async {
                var rawStatus: Int32 = 0
                while true {
                    let rc = Darwin.waitpid(pid, &rawStatus, 0)
                    if rc == pid { break }
                    if rc == -1 && errno == EINTR { continue }
                    return
                }
                let code = LocalPTYProcessTransport.decodeWaitStatus(rawStatus)
                self.ioQueue.async {
                    let tail = self.box.readAvailable().bytes
                    self.box.closeOnce()
                    onExit(tail, code)
                }
            }
        }
        source.resume()
        #endif
    }

    func terminateAndReap() {
        cancelExitSource()
        let pid = claimPID()
        box.closeOnce()
        #if !SSHMON_MAS
        if let pid { LocalPTYProcessTransport.terminateAndReapAsync(pid: pid) }
        #endif
    }

    private func claimPID() -> pid_t? {
        lock.withLock {
            guard activePID > 0 else { return nil }
            let claimed = activePID; activePID = 0; return claimed
        }
    }

    private func cancelExitSource() {
        let src: (any DispatchSourceProcess)? = lock.withLock {
            let current = exitSource; exitSource = nil; return current
        }
        src?.cancel()
    }
}

/// Lock-protected slot allowing `@MainActor` `LocalPTYSession.deinit` to terminate & reap cleanly.
final class LocalPTYChildSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var current: LocalPTYChildHandle?

    var activePID: pid_t? { lock.withLock { current?.initialPID } }

    func replace(with next: LocalPTYChildHandle?) -> LocalPTYChildHandle? {
        lock.withLock { let prev = current; current = next; return prev }
    }

    func clearIfMatching(_ handle: LocalPTYChildHandle) -> Bool {
        lock.withLock {
            guard current === handle else { return false }
            current = nil
            return true
        }
    }

    func terminateAndReap() {
        replace(with: nil)?.terminateAndReap()
    }
}
