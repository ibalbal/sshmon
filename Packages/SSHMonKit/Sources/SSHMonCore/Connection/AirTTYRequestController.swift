import Foundation
import os

/// Coordinates a single call-wide deadline and atomic cancellation across
/// connection, shared hello wait, request write, 428 replay, and body read.
package final class AirTTYRequestController: Sendable {
    private enum Outcome: Sendable {
        case active
        case cancelled
        case timedOut
    }

    private struct State: Sendable {
        var outcome: Outcome = .active
        var finished = false
        var sockets: [ObjectIdentifier: FileDescriptorStream] = [:]
        var abortHooks: [UUID: @Sendable () -> Void] = [:]
        var timerTask: Task<Void, Never>?
    }

    package let deadline: ContinuousClock.Instant?
    private let state = OSAllocatedUnfairLock(initialState: State())

    package init(deadline: ContinuousClock.Instant?) {
        self.deadline = deadline
    }

    package func start() {
        guard let deadline else { return }
        if ContinuousClock.now >= deadline {
            triggerTimeout()
            return
        }
        let task = Task { [weak self] in
            do {
                try await ContinuousClock().sleep(until: deadline)
            } catch {
                return
            }
            self?.triggerTimeout()
        }
        let shouldCancel = state.withLock { s -> Bool in
            guard !s.finished, s.outcome == .active else { return true }
            s.timerTask = task
            return false
        }
        if shouldCancel { task.cancel() }
    }

    package var abortError: (any Error)? {
        state.withLock { s in
            switch s.outcome {
            case .active: nil
            case .cancelled: CancellationError()
            case .timedOut: AirTTYSocketError.timedOut
            }
        }
    }

    package func remainingSeconds() -> TimeInterval? {
        guard let deadline else { return nil }
        let parts = ContinuousClock.now.duration(to: deadline).components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }

    package func checkState() throws {
        if Task.isCancelled {
            cancel()
            throw CancellationError()
        }
        switch state.withLock({ $0.outcome }) {
        case .cancelled:
            throw CancellationError()
        case .timedOut:
            throw AirTTYSocketError.timedOut
        case .active:
            if let deadline, ContinuousClock.now >= deadline {
                triggerTimeout()
                throw AirTTYSocketError.timedOut
            }
        }
    }

    package func attach(_ socket: FileDescriptorStream) throws {
        if Task.isCancelled {
            cancel()
            socket.close()
            throw CancellationError()
        }
        if let deadline, ContinuousClock.now >= deadline {
            triggerTimeout()
            socket.close()
            throw AirTTYSocketError.timedOut
        }
        let rejected: Outcome? = state.withLock { s in
            if s.outcome != .active { return s.outcome }
            s.sockets[ObjectIdentifier(socket)] = socket
            return nil
        }
        if let rejected {
            socket.close()
            throw rejected == .cancelled ? CancellationError() : AirTTYSocketError.timedOut
        }
    }

    package func detach(_ socket: FileDescriptorStream) {
        state.withLock { _ = $0.sockets.removeValue(forKey: ObjectIdentifier(socket)) }
    }

    package func addAbortHook(_ hook: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID()
        let fireNow = state.withLock { s -> Bool in
            if s.outcome != .active { return true }
            s.abortHooks[id] = hook
            return false
        }
        if fireNow { hook() }
        return id
    }

    package func removeAbortHook(_ id: UUID) {
        state.withLock { _ = $0.abortHooks.removeValue(forKey: id) }
    }

    package func cancel() {
        abort(with: .cancelled)
    }

    private func triggerTimeout() {
        abort(with: .timedOut)
    }

    private func abort(with next: Outcome) {
        let (sockets, hooks, timer) = state.withLock {
            s -> ([FileDescriptorStream], [@Sendable () -> Void], Task<Void, Never>?) in
            guard !s.finished, s.outcome == .active else { return ([], [], nil) }
            s.outcome = next
            let sockets = Array(s.sockets.values)
            s.sockets.removeAll()
            let hooks = Array(s.abortHooks.values)
            s.abortHooks.removeAll()
            let timer = s.timerTask
            s.timerTask = nil
            return (sockets, hooks, timer)
        }
        timer?.cancel()
        for socket in sockets { socket.close() }
        for hook in hooks { hook() }
    }

    package func mapError(_ error: any Error) -> any Error {
        if Task.isCancelled || error is CancellationError {
            return CancellationError()
        }
        return state.withLock { s in
            switch s.outcome {
            case .cancelled: CancellationError()
            case .timedOut: AirTTYSocketError.timedOut
            case .active: error
            }
        }
    }

    package func finish() {
        let timer = state.withLock { s -> Task<Void, Never>? in
            s.finished = true
            s.sockets.removeAll()
            s.abortHooks.removeAll()
            let timer = s.timerTask
            s.timerTask = nil
            return timer
        }
        timer?.cancel()
    }
}

final class ConnectLatch: Sendable {
    private struct State: Sendable {
        var continuation: CheckedContinuation<FileDescriptorStream, any Error>?
        var resolution: Result<FileDescriptorStream, any Error>?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func install(_ continuation: CheckedContinuation<FileDescriptorStream, any Error>) {
        let immediate = state.withLock { s -> Result<FileDescriptorStream, any Error>? in
            if let resolution = s.resolution { return resolution }
            s.continuation = continuation
            return nil
        }
        if let immediate { continuation.resume(with: immediate) }
    }

    func complete(_ result: Result<FileDescriptorStream, any Error>) {
        let (won, continuation) = state.withLock {
            s -> (Bool, CheckedContinuation<FileDescriptorStream, any Error>?) in
            guard s.resolution == nil else { return (false, nil) }
            s.resolution = result
            let cont = s.continuation
            s.continuation = nil
            return (true, cont)
        }
        if won {
            continuation?.resume(with: result)
        } else if case .success(let stream) = result {
            stream.close()
        }
    }
}
