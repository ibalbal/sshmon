import Darwin
import Dispatch
import Foundation
import SSHMonCore
import SSHMonShared
import SSHMonSSHMac
import Synchronization

#if !SSHMON_MAS
struct AirTTYControlSocketIdentity: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let birthSeconds: Int
    let birthNanoseconds: Int

    init?(path: String) {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK else { return nil }
        device = info.st_dev
        inode = info.st_ino
        birthSeconds = info.st_birthtimespec.tv_sec
        birthNanoseconds = info.st_birthtimespec.tv_nsec
    }
}

/// Event-only directory watcher for the control socket's parent directory.
/// Registers the DispatchSource before checking the current socket identity so
/// atomic socket publication during setup is never missed. Never decides
/// readiness on its own; consumers react to changes while sharing a single
/// round deadline.
final class AirTTYSocketDirectoryWatcher: Sendable {
    private struct WatcherState: Sendable {
        var lastPublished: AirTTYControlSocketIdentity?
        var source: (any DispatchSourceFileSystemObject)?
        var cancelled = false
    }

    let events: AsyncStream<AirTTYControlSocketIdentity>
    private let state: Mutex<WatcherState>

    init?(socketPath: String, initialIdentity: AirTTYControlSocketIdentity?) {
        let directory = (socketPath as NSString).deletingLastPathComponent
        let fd = Darwin.open(directory, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }

        let (stream, continuation) = AsyncStream<AirTTYControlSocketIdentity>.makeStream(
            bufferingPolicy: .bufferingNewest(1)
        )
        self.events = stream
        self.state = Mutex(WatcherState(lastPublished: initialIdentity))

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .link],
            queue: .global()
        )
        state.withLock { $0.source = source }

        let publishIfChanged: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            guard let current = AirTTYControlSocketIdentity(path: socketPath) else { return }
            let shouldYield = self.state.withLock { watcher -> Bool in
                guard !watcher.cancelled, watcher.lastPublished != current else { return false }
                watcher.lastPublished = current
                return true
            }
            if shouldYield {
                continuation.yield(current)
            }
        }

        source.setEventHandler(handler: publishIfChanged)
        source.setRegistrationHandler(handler: publishIfChanged)
        source.setCancelHandler {
            _ = Darwin.close(fd)
            continuation.finish()
        }
        continuation.onTermination = { [weak self] _ in
            self?.cancel()
        }
        source.activate()
    }

    deinit {
        cancel()
    }

    func cancel() {
        let sourceToCancel = state.withLock { watcher -> (any DispatchSourceFileSystemObject)? in
            guard !watcher.cancelled else { return nil }
            watcher.cancelled = true
            let held = watcher.source
            watcher.source = nil
            return held
        }
        sourceToCancel?.cancel()
    }
}

enum AirTTYReadinessWakeReason: Sendable {
    case socketChanged
    case childExited(AirTTYDaemonExit)
    case timer
    case deadline
    case cancelled
}

/// Thread-safe latch multiplexing socket-directory events, child exit events,
/// poll timers, and task cancellation without capturing non-Sendable iterators.
final class AirTTYReadinessWakeSignal: Sendable {
    private struct SignalState: Sendable {
        var childExit: AirTTYDaemonExit?
        var socketChanged = false
        var waiters: [UUID: CheckedContinuation<AirTTYReadinessWakeReason, Never>] = [:]
    }

    private let state = Mutex(SignalState())

    func notifySocketChanged() {
        let waiters = state.withLock { current -> [CheckedContinuation<AirTTYReadinessWakeReason, Never>] in
            guard current.childExit == nil else { return [] }
            if current.waiters.isEmpty {
                current.socketChanged = true
                return []
            }
            let pending = Array(current.waiters.values)
            current.waiters.removeAll()
            return pending
        }
        for waiter in waiters {
            waiter.resume(returning: .socketChanged)
        }
    }

    func notifyChildExited(_ exit: AirTTYDaemonExit) {
        let waiters = state.withLock { current -> [CheckedContinuation<AirTTYReadinessWakeReason, Never>] in
            guard current.childExit == nil else { return [] }
            current.childExit = exit
            let pending = Array(current.waiters.values)
            current.waiters.removeAll()
            return pending
        }
        for waiter in waiters {
            waiter.resume(returning: .childExited(exit))
        }
    }

    func wait(
        until wakeTarget: ContinuousClock.Instant,
        roundDeadline: ContinuousClock.Instant
    ) async -> AirTTYReadinessWakeReason {
        if let immediate = state.withLock({ current -> AirTTYReadinessWakeReason? in
            if let exit = current.childExit { return .childExited(exit) }
            if current.socketChanged {
                current.socketChanged = false
                return .socketChanged
            }
            return nil
        }) {
            return immediate
        }
        let waiterID = UUID()
        let timerTask = Task { [weak self] in
            do {
                try await ContinuousClock().sleep(until: wakeTarget)
                let reason: AirTTYReadinessWakeReason = ContinuousClock.now >= roundDeadline ? .deadline : .timer
                self?.resumeWaiter(waiterID, with: reason)
            } catch {
                self?.resumeWaiter(waiterID, with: .cancelled)
            }
        }
        defer { timerTask.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let immediate = state.withLock { current -> AirTTYReadinessWakeReason? in
                    if let exit = current.childExit { return .childExited(exit) }
                    if current.socketChanged {
                        current.socketChanged = false
                        return .socketChanged
                    }
                    if Task.isCancelled { return .cancelled }
                    if ContinuousClock.now >= roundDeadline { return .deadline }
                    if ContinuousClock.now >= wakeTarget { return .timer }
                    current.waiters[waiterID] = continuation
                    return nil
                }
                if let immediate {
                    continuation.resume(returning: immediate)
                }
            }
        } onCancel: { [weak self] in
            self?.resumeWaiter(waiterID, with: .cancelled)
        }
    }

    private func resumeWaiter(_ id: UUID, with reason: AirTTYReadinessWakeReason) {
        let waiter = state.withLock { $0.waiters.removeValue(forKey: id) }
        waiter?.resume(returning: reason)
    }
}

enum AirTTYDaemonStartupError: LocalizedError, Equatable, Sendable {
    case exited(AirTTYDaemonExit)
    case deadline

    var errorDescription: String? {
        switch self {
        case .exited(.status(let code)):
            return L10n.format("进程退出码 %d", code)
        case .deadline:
            return L10n.tr("守护进程启动后一直未就绪")
        }
    }
}

extension AirTTYNetdLifecycle {
    enum WaitReadinessOutcome {
        case ready(ReadinessObservation)
        case incompatible(UpgradeObservation)
        case fatal(any Error)
        case childExited(AirTTYDaemonExit)
        case deadline
        case cancelled
    }

    /// Event-driven readiness waiter sharing one round deadline across
    /// same-socket recovery, atomic socket replacement, and child exit (§4.1 #3–4).
    func waitForReadiness(
        observing child: SpawnedDaemonHandle?,
        until deadline: ContinuousClock.Instant
    ) async -> WaitReadinessOutcome {
        let baselineSocket = AirTTYControlSocketIdentity(path: config.controlSocketPath)
        if !config.usesInjectedIPCClient {
            do {
                try MeshDaemonController.prepareDirectories(
                    stateDirectory: config.stateDirectory,
                    controlSocketPath: config.controlSocketPath
                )
            } catch { return .fatal(error) }
        }
        let watcher = AirTTYSocketDirectoryWatcher(
            socketPath: config.controlSocketPath,
            initialIdentity: baselineSocket
        )
        let signal = AirTTYReadinessWakeSignal()
        let watcherTask: Task<Void, Never>? = watcher.map { activeWatcher in
            Task {
                for await _ in activeWatcher.events {
                    signal.notifySocketChanged()
                }
            }
        }
        let exitTask: Task<Void, Never>? = child.map { handle in
            Task {
                var iterator = handle.exitEvents().makeAsyncIterator()
                if let exit = await iterator.next() {
                    signal.notifyChildExited(exit)
                }
            }
        }
        defer {
            watcher?.cancel()
            watcherTask?.cancel()
            exitTask?.cancel()
        }

        let pollIntervalsMs: [Int64] = [100, 200, 400, 600, 800]
        var attempt = 0

        while !state.isShuttingDown && !Task.isCancelled {
            if let child, !child.isRunning {
                var exitIter = child.exitEvents().makeAsyncIterator()
                if let exit = await exitIter.next() {
                    return .childExited(exit)
                }
            }
            guard Self.remainingSeconds(until: deadline) > 0 else { return .deadline }

            if child != nil, watcher != nil, AirTTYControlSocketIdentity(path: config.controlSocketPath) == nil {
                switch await signal.wait(until: deadline, roundDeadline: deadline) {
                case .childExited(let exit): return .childExited(exit)
                case .socketChanged, .timer: continue
                case .deadline: return .deadline
                case .cancelled: return .cancelled
                }
            }
            switch await probeReadiness(until: deadline) {
            case .ready(let readiness):
                return .ready(readiness)
            case .incompatible(let error):
                return .incompatible(error)
            case .fatal(let error):
                return .fatal(error)
            case .cancelled:
                return .cancelled
            case .retryable:
                break
            }

            let remainingMs = Int64(Self.remainingSeconds(until: deadline) * 1000)
            guard remainingMs > 0 else { return .deadline }

            let delayMs = min(pollIntervalsMs[min(attempt, pollIntervalsMs.count - 1)], remainingMs)
            attempt += 1
            let wakeTarget = min(deadline, ContinuousClock.now + .milliseconds(max(1, delayMs)))

            switch await signal.wait(until: wakeTarget, roundDeadline: deadline) {
            case .childExited(let exit):
                return .childExited(exit)
            case .socketChanged, .timer:
                continue
            case .deadline:
                return .deadline
            case .cancelled:
                return .cancelled
            }
        }
        return .cancelled
    }
}
#endif
