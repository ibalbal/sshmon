import Darwin
import Dispatch
import Foundation
import Synchronization

enum AirTTYDaemonExit: Equatable, Sendable {
    case status(Int32)

    /// Another netd still owned the state directory after the lock wait
    /// (Go `netd.ExitCodeStateDirLocked`).
    static let stateDirectoryLocked = AirTTYDaemonExit.status(75)
    /// netd found its executable replaced and restarted itself with no PTY
    /// session to end (Go `netd.ExitCodeBinaryReplaced`).
    static let binaryReplaced = AirTTYDaemonExit.status(76)
}

/// The netd this App runs as its child (P2-11 patch F.1, "with App" mode).
/// The App never signals it: closing the App's end of its stdin pipe asks it
/// to exit (`--exit-with-parent`), and the kernel closes that end when the App
/// exits or crashes. The handle reaps the child, so its PID cannot be reused
/// while the handle observes it.
final class SpawnedDaemonHandle: Sendable {
    private struct ExitState: Sendable {
        var source: (any DispatchSourceProcess)?
        var result: AirTTYDaemonExit?
        var waiters: [UUID: AsyncStream<AirTTYDaemonExit>.Continuation] = [:]
    }

    let pid: pid_t
    private let parentPipe: Mutex<FileHandle?>
    private let state = Mutex(ExitState())

    init(pid: pid_t, parentPipe: FileHandle) {
        self.pid = pid
        self.parentPipe = Mutex(parentPipe)
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global())
        state.withLock { $0.source = source }
        // The source keeps the handle until the child exits, so it is reaped
        // even after the controller has released the handle.
        source.setEventHandler { self.recordExit() }
        // Registration closes the gap for a child that exited before the source was installed.
        source.setRegistrationHandler { self.recordExit() }
        source.activate()
    }

    var isRunning: Bool {
        state.withLock { $0.result == nil }
    }

    /// Atomically verifies under the exit/reap lock that this handle has not
    /// been reaped and matches the given Unix peer PID. Used to bind handoff
    /// restarts (`POST /v1/restart`) and service ownership to an unreaped child.
    func matchesUnreapedPeer(pid peerPID: Int32) -> Bool {
        state.withLock { $0.result == nil && self.pid == peerPID }
    }

    /// Closes the App's end of the child's stdin pipe: netd shuts down at EOF.
    func releaseParentPipe() {
        let pipe = parentPipe.withLock { held -> FileHandle? in
            defer { held = nil }
            return held
        }
        do {
            try pipe?.close()
        } catch {
            // Closing a pipe end fails only for a descriptor that is already invalid.
            assertionFailure("closing the netd stdin pipe: \(error)")
        }
    }

    /// Every subscriber receives the same exit event, including late subscribers.
    /// Cancellation removes only that subscriber and leaves the process source active.
    func exitEvents() -> AsyncStream<AirTTYDaemonExit> {
        let (events, waiter) = AsyncStream<AirTTYDaemonExit>.makeStream()
        let id = UUID()
        let result = state.withLock { state in
            if state.result == nil { state.waiters[id] = waiter }
            return state.result
        }
        if let result {
            waiter.yield(result)
            waiter.finish()
        } else {
            waiter.onTermination = { [weak self] _ in
                self?.state.withLock { _ = $0.waiters.removeValue(forKey: id) }
            }
        }
        return events
    }

    private func recordExit() {
        // The lock body reaps and records only. Reaping under the lock means
        // no reader sees a running child whose PID is already free.
        let notification = state.withLock { state -> (AirTTYDaemonExit, (any DispatchSourceProcess)?, [AsyncStream<AirTTYDaemonExit>.Continuation])? in
            guard state.result == nil else { return nil }
            var rawStatus: Int32 = 0
            var waited: pid_t
            repeat {
                waited = Darwin.waitpid(pid, &rawStatus, WNOHANG)
            } while waited == -1 && errno == EINTR
            guard waited == pid else { return nil }
            let signal = rawStatus & 0x7f
            let result = AirTTYDaemonExit.status(signal == 0 ? (rawStatus >> 8) & 0xff : 128 + signal)
            state.result = result
            defer { state.source = nil; state.waiters.removeAll() }
            return (result, state.source, Array(state.waiters.values))
        }
        guard let (result, source, waiters) = notification else { return }
        source?.cancel()
        releaseParentPipe()
        for waiter in waiters {
            waiter.yield(result)
            waiter.finish()
        }
    }

    func exit(before deadline: ContinuousClock.Instant) async -> AirTTYDaemonExit? {
        await withTaskGroup(of: AirTTYDaemonExit?.self) { group in
            group.addTask {
                var events = self.exitEvents().makeAsyncIterator()
                return await events.next()
            }
            group.addTask {
                do {
                    try await ContinuousClock().sleep(until: deadline)
                } catch {
                    return nil
                }
                return nil
            }
            defer { group.cancelAll() }
            return await group.next() ?? nil
        }
    }
}
