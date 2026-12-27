import Darwin
import Dispatch
import Foundation
import os

public protocol ConnectionTransport: Sendable {
    func connect() async throws -> FileDescriptorStream
}

public enum AirTTYSocketError: Error, Sendable {
    case unavailable
    case invalidSocketPath
    case permissionDenied
    case peerUIDMismatch
    case timedOut

    init(errno: Int32) {
        switch errno {
        case EAGAIN, ETIMEDOUT:
            self = .timedOut
        case EACCES, EPERM:
            self = .permissionDenied
        default:
            self = .unavailable
        }
    }
}

/// Preserves the exact POSIX `errno` alongside its `AirTTYSocketError` category so
/// `MeshIPCClient` can apply the strict transient-vs-fatal boundary while
/// `AirTTYConnectionHTTP` retains its existing `AirTTYSocketError` mapping.
package struct AirTTYPOSIXSocketError: Error, Sendable, Equatable {
    package let errno: Int32
    package let socketError: AirTTYSocketError

    package init(errno: Int32) {
        self.errno = errno
        self.socketError = AirTTYSocketError(errno: errno)
    }
}

/// Owns a connected socket and serializes each direction independently.
public final class FileDescriptorStream: Sendable {
    private struct State {
        var operations = 0
        var closed = false
        var beforeReceive: (@Sendable () -> Void)?
        var beforeSend: (@Sendable (Int) -> Void)?
    }

    private let fd: Int32
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let readQueue = DispatchQueue(label: "airtty.socket.read")
    private let writeQueue = DispatchQueue(label: "airtty.socket.write")
    let httpHeaders: [String: String]

    public convenience init(owning fd: Int32) throws {
        try self.init(owning: fd, httpHeaders: [:])
    }

    init(owning fd: Int32, httpHeaders: [String: String], configured: Bool = false) throws {
        guard fd >= 0 else { throw AirTTYSocketError.unavailable }
        self.fd = fd
        self.httpHeaders = httpHeaders

        if !configured {
            do {
                try Self.configure(fd)
            } catch {
                close()
                throw error
            }
        }
    }

    // Socket setup is shared with SFTP and has no HTTP response phase.
    // Preserve its public error type. Only connection and data transfer
    // need the underlying errno to classify failed IPC requests.
    static func configure(_ fd: Int32) throws {
        var enabled: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0,
              fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else {
            throw AirTTYSocketError(errno: errno)
        }
    }

    deinit { close() }

    /// Shuts down both directions immediately. The last active syscall releases the descriptor.
    public func close() {
        state.withLock { state in
            guard !state.closed else { return }
            state.closed = true
            _ = Darwin.shutdown(fd, SHUT_RDWR)
            if state.operations == 0 {
                Darwin.close(fd)
            }
        }
    }

    public func read(maxBytes: Int) async throws -> Data {
        guard maxBytes > 0 else { return Data() }
        return try await run(on: readQueue) {
            guard self.beginOperation() else { return Data() }
            defer { self.endOperation() }
            return try self.receive(maxBytes: maxBytes)
        }
    }

    public func write(_ data: Data) async throws {
        guard !data.isEmpty else { return }
        try await run(on: writeQueue) {
            guard self.beginOperation() else { throw AirTTYSocketError.unavailable }
            defer { self.endOperation() }
            try self.send(data)
        }
    }

    func setTimeout(_ seconds: TimeInterval) throws {
        guard !seconds.isNaN, seconds > 0 else { throw AirTTYSocketError.timedOut }
        guard beginOperation() else { throw AirTTYSocketError.unavailable }
        defer { endOperation() }
        let clamped = min(seconds, Double(Int32.max))
        let wholeSeconds = Int(clamped.rounded(.down))
        let rawMicroseconds = Int32(((clamped - Double(wholeSeconds)) * 1_000_000).rounded(.up))
        let sec: Int
        let usec: Int32
        if rawMicroseconds >= 1_000_000 {
            sec = wholeSeconds + 1
            usec = 0
        } else if wholeSeconds == 0 && rawMicroseconds == 0 {
            sec = 0
            usec = 1_000
        } else {
            sec = wholeSeconds
            usec = rawMicroseconds
        }
        var value = timeval(tv_sec: sec, tv_usec: usec)
        let size = socklen_t(MemoryLayout<timeval>.size)
        guard setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &value, size) == 0,
              setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &value, size) == 0 else {
            throw AirTTYSocketError(errno: errno)
        }
    }

    #if os(macOS)
    /// Queries the connected Unix domain peer PID (`LOCAL_PEERPID`) while holding an active
    /// operation refcount so the descriptor cannot be closed or reused underneath `getsockopt`.
    package func peerProcessID() -> Int32? {
        guard beginOperation() else { return nil }
        defer { endOperation() }
        var pid: pid_t = 0
        var size = socklen_t(MemoryLayout<pid_t>.size)
        // XNU `uipc_ctloutput` expects level 0 (`SOL_LOCAL` is not exported in macOS `<sys/un.h>`).
        guard getsockopt(fd, 0, LOCAL_PEERPID, &pid, &size) == 0,
              size == socklen_t(MemoryLayout<pid_t>.size),
              pid > 0 else {
            return nil
        }
        return pid
    }
    #endif

    private func run<T: Sendable>(
        on queue: DispatchQueue,
        operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            let result = await withCheckedContinuation { continuation in
                queue.async { continuation.resume(returning: Result(catching: operation)) }
            }
            try Task.checkCancellation()
            return try result.get()
        } onCancel: {
            self.close()
        }
    }

    private func beginOperation() -> Bool {
        state.withLock { state in
            guard !state.closed else { return false }
            state.operations += 1
            return true
        }
    }

    private func endOperation() {
        state.withLock { state in
            state.operations -= 1
            if state.closed && state.operations == 0 {
                Darwin.close(fd)
            }
        }
    }

    func setBeforeReceiveHook(_ hook: (@Sendable () -> Void)?) {
        state.withLock { $0.beforeReceive = hook }
    }

    func setBeforeSendHook(_ hook: (@Sendable (Int) -> Void)?) {
        state.withLock { $0.beforeSend = hook }
    }

    func shutdownWrite() {
        state.withLock { state in
            guard !state.closed else { return }
            _ = Darwin.shutdown(fd, SHUT_WR)
        }
    }

    private func receive(maxBytes: Int) throws -> Data {
        let hook = state.withLock { $0.beforeReceive }
        hook?()
        var data = Data(count: min(maxBytes, 64 * 1_024))
        let count = data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            var result: Int
            repeat {
                result = Darwin.recv(fd, buffer.baseAddress, buffer.count, 0)
            } while result < 0 && errno == EINTR
            return result
        }
        if count < 0 {
            let code = errno
            if state.withLock({ $0.closed }) { return Data() }
            throw AirTTYPOSIXSocketError(errno: code)
        }
        data.removeLast(data.count - count)
        return data
    }

    private func send(_ data: Data) throws {
        let hook = state.withLock { $0.beforeSend }
        hook?(data.count)
        try data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            guard let base = buffer.baseAddress else { return }
            var sent = 0
            while sent < buffer.count {
                let count = Darwin.send(fd, base.advanced(by: sent), buffer.count - sent, 0)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else {
                    let code = count < 0 ? errno : ECONNRESET
                    throw AirTTYPOSIXSocketError(errno: code)
                }
                sent += count
            }
        }
    }
}

public struct CBridgeTransport: ConnectionTransport {
    private let fdProvider: @Sendable () throws -> Int32

    public init(fdProvider: @escaping @Sendable () throws -> Int32) {
        self.fdProvider = fdProvider
    }

    public func connect() async throws -> FileDescriptorStream {
        try await connectOnBlockingQueue {
            try FileDescriptorStream(owning: fdProvider())
        }
    }
}

func connectOnBlockingQueue(
    _ connect: @escaping @Sendable () throws -> FileDescriptorStream
) async throws -> FileDescriptorStream {
    try Task.checkCancellation()
    let latch = ConnectLatch()
    let stream = try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            latch.install(continuation)
            DispatchQueue.global(qos: .userInitiated).async {
                latch.complete(Result(catching: connect))
            }
        }
    } onCancel: {
        latch.complete(.failure(CancellationError()))
    }
    if Task.isCancelled {
        stream.close()
        throw CancellationError()
    }
    return stream
}
