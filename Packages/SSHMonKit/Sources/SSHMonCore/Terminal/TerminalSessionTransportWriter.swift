import Foundation
import os

private extension WriteAdmissionStamp {
    static let unattachedEpoch: UInt64 = 0
    static let firstAttachmentEpoch: UInt64 = unattachedEpoch + 1

    var isUnattached: Bool { attachEpoch == Self.unattachedEpoch }
    var isFirstAttachment: Bool { attachEpoch == Self.firstAttachmentEpoch }
}

/// Bounded off-MainActor transport writer for `TerminalSessionCore`.
///
/// Separates three transport lanes so stalled writes can NEVER block lifecycle teardown or pile up
/// unbounded memory (B1, B5, Structural #4):
/// - **Writes & `.send` replies**: strictly bounded FIFO ring buffer stamped with `WriteAdmission`
///   and purged immediately on epoch invalidation or detach.
/// - **Resize**: dedicated O(1) latest-value coalesced lane owning the single-slot local layout
///   change intent bound to its target PTY identity (lock order: `resizeLock` → `inputGate.lock`).
/// - **Protocol-error detach**: dedicated detached task independent of any blocked write.
final class TerminalSessionTransportWriter: Sendable {
    static let maxQueuedBytes = 64 * 1024
    static let maxQueuedEntries = 128

    private struct AdmittedResize: Sendable {
        let size: TerminalSize
        let admission: WriteAdmission
    }

    private enum LocalResizeTarget: Sendable, Equatable {
        /// Recorded before the session's first attachment; binds exclusively to that first
        /// attachment and is discarded once attachment advances past it.
        case awaitingFirstAttachment
        /// Bound to a specific parsed PTY attachment identity.
        case attached(attachEpoch: UInt64, handleID: String?, sessionID: String)

        enum Resolution: Equatable {
            case wait
            case bound(LocalResizeTarget)
            case drop
        }

        init?(recording stamp: WriteAdmissionStamp) {
            if stamp.isUnattached {
                self = .awaitingFirstAttachment
            } else if let sessionID = stamp.sessionID {
                self = .attached(
                    attachEpoch: stamp.attachEpoch,
                    handleID: stamp.handleID,
                    sessionID: sessionID
                )
            } else {
                return nil
            }
        }

        func resolve(using admissionState: ResizeAdmissionState) -> Resolution {
            let parsed = admissionState.parsed
            switch self {
            case .awaitingFirstAttachment:
                if parsed.isUnattached {
                    return admissionState.deliveredAttachEpoch > WriteAdmissionStamp.firstAttachmentEpoch
                        ? .drop
                        : .wait
                }
                guard parsed.isFirstAttachment,
                      admissionState.deliveredAttachEpoch <= parsed.attachEpoch,
                      let sessionID = parsed.sessionID else {
                    return .drop
                }
                return .bound(.attached(
                    attachEpoch: parsed.attachEpoch,
                    handleID: parsed.handleID,
                    sessionID: sessionID
                ))

            case .attached(let attachEpoch, let handleID, let sessionID):
                guard attachEpoch == parsed.attachEpoch,
                      admissionState.deliveredAttachEpoch <= attachEpoch,
                      handleID == parsed.handleID,
                      sessionID == parsed.sessionID else {
                    return .drop
                }
                return .bound(self)
            }
        }
    }

    private enum ResizeSlot: Sendable {
        case direct(AdmittedResize)
        case localIntent(size: TerminalSize, target: LocalResizeTarget)
    }

    private struct ResizeQueueState: Sendable {
        var slot: ResizeSlot?
        var inFlight = false
        var closed = false
        var consumerWaiter: CheckedContinuation<Void, Never>?
        var drainWaiters: [CheckedContinuation<Void, Never>] = []

        mutating func resolve(using admissionState: ResizeAdmissionState) -> AdmittedResize? {
            guard !closed, let current = slot else {
                slot = nil
                return nil
            }
            if admissionState.isTerminated || admissionState.isHistoryOnly {
                slot = nil
                return nil
            }
            switch current {
            case .direct(let admitted):
                if admissionState.deliveredSnapshot.validate(admitted.admission) == nil {
                    return admitted
                }
                slot = nil
                return nil

            case .localIntent(let size, let target):
                switch target.resolve(using: admissionState) {
                case .wait:
                    return nil
                case .drop:
                    slot = nil
                    return nil
                case .bound(let boundTarget):
                    if boundTarget != target {
                        slot = .localIntent(size: size, target: boundTarget)
                    }
                    guard let admission = admissionState.deliveredSnapshot.capture(.resize, from: admissionState.parsed) else {
                        return nil
                    }
                    return AdmittedResize(size: size, admission: admission)
                }
            }
        }

        mutating func takeWakeups(ready: Bool) -> [CheckedContinuation<Void, Never>] {
            var wakeups: [CheckedContinuation<Void, Never>] = []
            if !inFlight && (closed || !ready) && !drainWaiters.isEmpty {
                wakeups.append(contentsOf: drainWaiters)
                drainWaiters.removeAll(keepingCapacity: true)
            }
            if (closed || ready), let parked = consumerWaiter {
                consumerWaiter = nil
                wakeups.append(parked)
            }
            return wakeups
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
            while let request = await Self.nextResize(lock: resizeLock, inputGate: inputGate) {
                if inputGate.currentAdmissionSnapshot().validate(request.admission) == nil {
                    await transport.resize(request.size)
                }
                let wakeups = resizeLock.withLock { state -> [CheckedContinuation<Void, Never>] in
                    state.inFlight = false
                    let ready = state.resolve(using: inputGate.resizeAdmissionState()) != nil
                    return state.takeWakeups(ready: ready)
                }
                for waiter in wakeups { waiter.resume() }
            }
        }
        inputGate.onAdmissionChanged { [weak self] in self?.reevaluatePending() }
    }

    @discardableResult
    func enqueueWriteImmediately(_ data: Data, admission: WriteAdmission) -> Bool {
        writes.enqueueReply(data, admission: admission)
    }

    /// Records a local layout change intent bound to the current parsed PTY identity
    /// (awaiting the first attachment before attach; automatically invalidated by key when `attachEpoch` changes).
    func recordLocalLayoutResize(_ size: TerminalSize) {
        let wakeups = resizeLock.withLock { state -> [CheckedContinuation<Void, Never>] in
            guard !state.closed else { return [] }
            let admissionState = inputGate.resizeAdmissionState()
            guard !admissionState.isTerminated, !admissionState.isHistoryOnly else { return [] }
            guard let target = LocalResizeTarget(recording: admissionState.parsed) else {
                state.slot = nil
                return state.takeWakeups(ready: false)
            }
            state.slot = .localIntent(size: size, target: target)
            let ready = state.resolve(using: admissionState) != nil
            return state.takeWakeups(ready: ready)
        }
        for waiter in wakeups { waiter.resume() }
    }

    func enqueueResize(_ size: TerminalSize, admission: WriteAdmission) {
        let wakeups = resizeLock.withLock { state -> [CheckedContinuation<Void, Never>] in
            guard !state.closed else { return [] }
            let admissionState = inputGate.resizeAdmissionState()
            guard admissionState.deliveredSnapshot.validate(admission) == nil else { return [] }
            state.slot = .direct(AdmittedResize(size: size, admission: admission))
            return state.takeWakeups(ready: true)
        }
        for waiter in wakeups { waiter.resume() }
    }

    private func reevaluatePending() {
        writes.purge()
        let wakeups = resizeLock.withLock { state -> [CheckedContinuation<Void, Never>] in
            let ready = state.resolve(using: inputGate.resizeAdmissionState()) != nil
            return state.takeWakeups(ready: ready)
        }
        for waiter in wakeups { waiter.resume() }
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
        let wakeups = resizeLock.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.closed = true
            state.slot = nil
            return state.takeWakeups(ready: false)
        }
        for waiter in wakeups { waiter.resume() }
    }

    /// Waits until all queued & in-flight writes, admitted resizes, and any protocol-error detach complete.
    func drain() async {
        await writes.drain()
        if writes.closed { await writeTask.value }

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let ready = resizeLock.withLock { state -> Bool in
                let hasReady = state.resolve(using: inputGate.resizeAdmissionState()) != nil
                if !state.inFlight && (state.closed || !hasReady) { return true }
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
        lock: OSAllocatedUnfairLock<ResizeQueueState>,
        inputGate: TerminalSessionInputGate
    ) async -> AdmittedResize? {
        while true {
            let (closed, request) = lock.withLock { state -> (Bool, AdmittedResize?) in
                if state.closed { return (true, nil) }
                guard let ready = state.resolve(using: inputGate.resizeAdmissionState()) else {
                    return (false, nil)
                }
                state.slot = nil
                state.inFlight = true
                return (false, ready)
            }
            if closed || request != nil { return request }
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let wakeNow = lock.withLock { state -> Bool in
                    if state.closed { return true }
                    if state.resolve(using: inputGate.resizeAdmissionState()) != nil { return true }
                    state.consumerWaiter = cont
                    return false
                }
                if wakeNow { cont.resume() }
            }
        }
    }
}
