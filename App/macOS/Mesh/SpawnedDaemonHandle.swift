import Darwin
import Dispatch
import Foundation
import Synchronization

enum AirTTYDaemonExit: Equatable, Sendable {
    case status(Int32)
    case unavailable
}

/// A process source remains registered until exit so a detached child is reaped
/// even after the controller has released its handle.
final class SpawnedDaemonHandle: Sendable {
    private struct ExitState: Sendable {
        var source: (any DispatchSourceProcess)?
        var result: AirTTYDaemonExit?
        var waiters: [UUID: AsyncStream<AirTTYDaemonExit>.Continuation] = [:]
    }

    static let stopGracePeriod: Duration = .milliseconds(800)

    let pid: pid_t
    private let reapsChild: Bool
    private let state = Mutex(ExitState())

    convenience init(pid: pid_t) {
        self.init(pid: pid, reapsChild: true)
    }

    static func observingExternal(pid: pid_t) -> SpawnedDaemonHandle {
        SpawnedDaemonHandle(pid: pid, reapsChild: false)
    }

    private init(pid: pid_t, reapsChild: Bool) {
        self.pid = pid
        self.reapsChild = reapsChild
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global())
        state.withLock { $0.source = source }
        let record: @Sendable () -> Void
        if reapsChild {
            record = { self.recordExit() }
        } else {
            record = { [weak self] in self?.recordExit() }
        }
        source.setEventHandler(handler: record)
        source.setRegistrationHandler {
            // Registration closes the gap for children that exited before the
            // process source was installed, and external PIDs already gone.
            if reapsChild || (Darwin.kill(pid, 0) == -1 && errno == ESRCH) { record() }
        }
        source.activate()
    }

    deinit {
        state.withLock { $0.source?.cancel() }
    }

    var isRunning: Bool {
        state.withLock { $0.result == nil }
    }

    var terminationStatus: Int32? {
        state.withLock {
            guard case .status(let code) = $0.result else { return nil }
            return code
        }
    }

    /// Checks for an exited child once when status fails before the process
    /// source has delivered its event.
    func exitIfAvailable() -> AirTTYDaemonExit? {
        if reapsChild { recordExit() }
        return state.withLock { $0.result }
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

    @discardableResult
    func stop(forceOnTimeout: Bool) async -> Bool {
        let deadline = ContinuousClock.now + Self.stopGracePeriod
        guard send(SIGTERM) else { return false }
        if await waitForExit(until: deadline) { return true }

        guard forceOnTimeout, !Task.isCancelled, send(SIGKILL) else { return false }
        return await waitForExit(until: ContinuousClock.now + Self.stopGracePeriod)
    }

    private func waitForExit(until deadline: ContinuousClock.Instant) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                var events = self.exitEvents().makeAsyncIterator()
                return await events.next() != nil
            }
            group.addTask {
                do {
                    try await ContinuousClock().sleep(until: deadline)
                } catch {
                    return false
                }
                return false
            }
            let exited = await group.next()
            group.cancelAll()
            return exited == true
        }
    }

    private func send(_ signal: Int32) -> Bool {
        state.withLock { state in
            // Serialize signaling with reaping so an exited child's PID cannot
            // be reused between checking its state and signaling it.
            guard state.result == nil else { return true }
            if Darwin.kill(pid, signal) == 0 { return true }
            return errno == ESRCH
        }
    }

    private func recordExit() {
        let notification = state.withLock { state -> (AirTTYDaemonExit, [AsyncStream<AirTTYDaemonExit>.Continuation])? in
            guard state.result == nil else { return nil }
            var rawStatus: Int32 = 0
            var waited: pid_t
            if reapsChild {
                repeat {
                    waited = Darwin.waitpid(pid, &rawStatus, WNOHANG)
                } while waited == -1 && errno == EINTR
            } else {
                waited = -1
            }

            let result: AirTTYDaemonExit
            if waited == pid {
                let signal = rawStatus & 0x7f
                let code = signal == 0 ? (rawStatus >> 8) & 0xff : 128 + signal
                result = .status(code)
            } else if waited == -1 {
                // launchd reaps its own children. Their process source still
                // reports exit even though we cannot obtain the wait status.
                result = .unavailable
            } else {
                return nil
            }
            state.result = result
            state.source?.cancel()
            state.source = nil
            let waiters = Array(state.waiters.values)
            state.waiters.removeAll()
            return (result, waiters)
        }
        if let (result, waiters) = notification {
            for waiter in waiters {
                waiter.yield(result)
                waiter.finish()
            }
        }
    }
}
