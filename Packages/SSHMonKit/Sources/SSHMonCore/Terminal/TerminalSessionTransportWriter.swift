import Foundation
import os

/// Bounded off-MainActor transport writer for `TerminalSessionCore`.
///
/// Separates three transport lanes so stalled writes can NEVER block lifecycle teardown or pile up
/// unbounded memory (B1, B5, Structural #4):
/// - **Writes & `.send` replies**: strictly bounded FIFO ring buffer stamped with `WriteAdmission`
///   and purged immediately on epoch invalidation or detach.
/// - **Resize**: dedicated O(1) latest-value coalesced lane.
/// - **Protocol-error detach**: dedicated detached task independent of any blocked write.
final class TerminalSessionTransportWriter: Sendable {
    static let maxQueuedBytes = 64 * 1024
    static let maxQueuedEntries = 128

    private struct ResizeQueueState: Sendable {
        var pending: TerminalSize?
        var inFlight = false
        var closed = false
        var consumerWaiter: CheckedContinuation<TerminalSize?, Never>?
        var drainWaiters: [CheckedContinuation<Void, Never>] = []

        mutating func takeDrainWaitersIfIdle() -> [CheckedContinuation<Void, Never>] {
            guard !inFlight, pending == nil || closed, !drainWaiters.isEmpty else { return [] }
            let list = drainWaiters
            drainWaiters.removeAll(keepingCapacity: true)
            return list
        }
    }

    private let transport: any TerminalPTYTransport
    private let inputGate: TerminalSessionInputGate
    let writes: TerminalSessionWriteQueue
    private let resizeLock = OSAllocatedUnfairLock(initialState: ResizeQueueState())
    private let detachTaskLock = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
    private let writeTask: Task<Void, Never>
    private let resizeTask: Task<Void, Never>

    init(transport: any TerminalPTYTransport, inputGate: TerminalSessionInputGate) {
        self.transport = transport
        self.inputGate = inputGate
        let writes = TerminalSessionWriteQueue(gate: inputGate)
        self.writes = writes
        let resizeLock = self.resizeLock

        self.writeTask = Task.detached(priority: .userInitiated) {
            while let entry = await writes.next() {
                let token = inputGate.token(for: entry.admission)
                if let delivery = entry.delivery {
                    let bound = TerminalWriteToken(handleID: token.handleID, generation: token.generation) {
                        writes.isActive(delivery.id) && token.isCurrent()
                    }
                    let input = TerminalAdmittedInput(data: entry.data, sessionID: entry.admission.immediateSessionID, token: bound)
                    do {
                        let sent = try await input.submit(to: transport)
                        writes.didWrite(sent ? .written(bytes: entry.data.count) : .rejected(.notSent))
                    } catch {
                        let failure = error as? AirTTYConnError ?? .init(code: .internal, message: error.localizedDescription)
                        writes.didWrite(.indeterminate(failure))
                    }
                } else {
                    let input = TerminalAdmittedInput(data: entry.data, sessionID: entry.admission.immediateSessionID, token: token)
                    // Interactive feedback comes from transport events. Replies are best effort.
                    do { try await input.submit(to: transport) } catch { }
                    writes.didWrite(nil)
                }
            }
        }

        self.resizeTask = Task.detached(priority: .userInitiated) {
            while let size = await Self.nextResize(lock: resizeLock) {
                if !inputGate.isInputClosed {
                    await transport.resize(size)
                }
                let drained = resizeLock.withLock { state -> [CheckedContinuation<Void, Never>] in
                    state.inFlight = false
                    return state.takeDrainWaitersIfIdle()
                }
                for waiter in drained { waiter.resume() }
            }
        }
        inputGate.onAdmissionChanged { [weak self] in self?.reevaluatePending() }
    }

    @discardableResult
    func enqueueWriteImmediately(_ data: Data, admission: WriteAdmission) -> Bool {
        writes.enqueueReply(data, admission: admission)
    }

    func enqueueResize(_ size: TerminalSize) {
        guard !inputGate.isInputClosed else { return }
        let waiter: CheckedContinuation<TerminalSize?, Never>? = resizeLock.withLock { state in
            guard !state.closed else { return nil }
            if let parked = state.consumerWaiter {
                state.consumerWaiter = nil
                state.inFlight = true
                return parked
            }
            state.pending = size
            return nil
        }
        waiter?.resume(returning: size)
    }

    private func reevaluatePending() {
        writes.purge()
        if inputGate.isInputClosed {
            let resizeDrained = resizeLock.withLock { state -> [CheckedContinuation<Void, Never>] in
                state.pending = nil
                return state.takeDrainWaitersIfIdle()
            }
            for waiter in resizeDrained { waiter.resume() }
        }
    }

    func closeWithoutStart() {
        closeQueues()
    }

    func finish() {
        closeQueues()
    }

    /// Both public detach and protocol failure join this release, independently of writes.
    func detachOnce() -> Task<Void, Never> {
        detachTaskLock.withLock { existing in
            if let existing { return existing }
            let task = Task.detached(priority: .userInitiated) { [transport] in
                await transport.detach()
            }
            existing = task
            return task
        }
    }

    func shutdownOnDeinit() {
        closeQueues()
    }

    private func closeQueues() {
        writes.purge(close: true)

        let resizeWake = resizeLock.withLock { state -> (CheckedContinuation<TerminalSize?, Never>?, [CheckedContinuation<Void, Never>]) in
            state.closed = true
            state.pending = nil
            let consumer = state.consumerWaiter
            state.consumerWaiter = nil
            let drained = state.takeDrainWaitersIfIdle()
            return (consumer, drained)
        }
        resizeWake.0?.resume(returning: nil)
        for waiter in resizeWake.1 { waiter.resume() }
    }

    /// Waits until all queued & in-flight writes, resizes, and any protocol-error detach complete.
    func drain() async {
        await writes.drain()
        if writes.closed { await writeTask.value }

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let ready = resizeLock.withLock { state -> Bool in
                if !state.inFlight && (state.pending == nil || state.closed) { return true }
                state.drainWaiters.append(cont)
                return false
            }
            if ready { cont.resume() }
        }
        if resizeLock.withLock({ $0.closed }) {
            await resizeTask.value
        }

        if let detachTask = detachTaskLock.withLock({ $0 }) {
            await detachTask.value
        }
    }

    private static func nextResize(
        lock: OSAllocatedUnfairLock<ResizeQueueState>
    ) async -> TerminalSize? {
        await withCheckedContinuation { (cont: CheckedContinuation<TerminalSize?, Never>) in
            let outcome: (ready: Bool, size: TerminalSize?) = lock.withLock { state in
                if state.closed { return (true, nil) }
                if let size = state.pending {
                    state.pending = nil
                    state.inFlight = true
                    return (true, size)
                }
                state.consumerWaiter = cont
                return (false, nil)
            }
            if outcome.ready {
                cont.resume(returning: outcome.size)
            }
        }
    }
}
