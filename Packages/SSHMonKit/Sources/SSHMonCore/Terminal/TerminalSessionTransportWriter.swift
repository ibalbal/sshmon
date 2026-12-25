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
        let layoutRevision: UInt64
        let admission: WriteAdmission
        let liveTarget: LiveConnectionTarget
        let controllerTarget: ControllerTarget?
        let requiredControllerArbitrationEpoch: UInt64?
        let obligationID: UInt64?
    }

    /// Online connection identity that binds explicit live shared-writer resize intents.
    /// Requiring `online` and matching `connectionEpoch` ensures offline or pre-disconnect
    /// shared-observer layout changes NEVER auto-submit on same-handle `.reconnected`.
    private struct LiveConnectionTarget: Sendable, Equatable {
        let attachEpoch: UInt64
        let handleID: String?
        let sessionID: String
        let permissionEpoch: UInt64
        let connectionEpoch: UInt64

        init?(recording state: ResizeAdmissionState) {
            let parsed = state.parsed
            let delivered = state.deliveredSnapshot.current
            guard !parsed.isUnattached,
                  let sessionID = parsed.sessionID,
                  parsed.online, delivered.online,
                  parsed.connectionEpoch == delivered.connectionEpoch,
                  state.deliveredWritable,
                  state.deliveredAttachEpoch == parsed.attachEpoch,
                  state.deliveredPermissionEpoch == parsed.permissionEpoch else {
                return nil
            }
            self.attachEpoch = parsed.attachEpoch
            self.handleID = parsed.handleID
            self.sessionID = sessionID
            self.permissionEpoch = parsed.permissionEpoch
            self.connectionEpoch = parsed.connectionEpoch
        }

        func matches(_ state: ResizeAdmissionState) -> Bool {
            let parsed = state.parsed
            let delivered = state.deliveredSnapshot.current
            return state.deliveredWritable
                && parsed.online && delivered.online
                && connectionEpoch == parsed.connectionEpoch
                && connectionEpoch == delivered.connectionEpoch
                && attachEpoch == parsed.attachEpoch
                && state.deliveredAttachEpoch == attachEpoch
                && handleID == parsed.handleID
                && sessionID == parsed.sessionID
                && permissionEpoch == parsed.permissionEpoch
                && permissionEpoch == state.deliveredPermissionEpoch
        }
    }

    /// Confirmed controller ownership identity bound to its Connection-minted arbitration epoch
    /// (independent of transient reconnects on the same handle, invalidated on any demotion or ABA).
    private struct ControllerTarget: Sendable, Equatable {
        let attachEpoch: UInt64
        let handleID: String?
        let sessionID: String
        let permissionEpoch: UInt64
        let arbitrationEpoch: UInt64

        init?(recording state: ResizeAdmissionState) {
            let parsed = state.parsed
            guard !parsed.isUnattached,
                  let sessionID = parsed.sessionID,
                  state.parsedRole == .controller,
                  state.deliveredRole == .controller,
                  state.parsedArbitrationEpoch > 0,
                  state.parsedArbitrationEpoch == state.deliveredArbitrationEpoch,
                  state.deliveredWritable,
                  state.deliveredAttachEpoch == parsed.attachEpoch,
                  state.deliveredPermissionEpoch == parsed.permissionEpoch else {
                return nil
            }
            self.attachEpoch = parsed.attachEpoch
            self.handleID = parsed.handleID
            self.sessionID = sessionID
            self.permissionEpoch = parsed.permissionEpoch
            self.arbitrationEpoch = state.parsedArbitrationEpoch
        }

        func matches(_ state: ResizeAdmissionState) -> Bool {
            let parsed = state.parsed
            return state.parsedRole == .controller
                && state.deliveredRole == .controller
                && arbitrationEpoch == state.parsedArbitrationEpoch
                && arbitrationEpoch == state.deliveredArbitrationEpoch
                && state.deliveredWritable
                && attachEpoch == parsed.attachEpoch
                && state.deliveredAttachEpoch == attachEpoch
                && handleID == parsed.handleID
                && sessionID == parsed.sessionID
                && permissionEpoch == parsed.permissionEpoch
                && permissionEpoch == state.deliveredPermissionEpoch
        }
    }

    private struct FailedResizeAttempt: Sendable, Equatable {
        let layoutRevision: UInt64
        let stamp: WriteAdmissionStamp
        let requiredControllerArbitrationEpoch: UInt64?
    }

    private struct ControllerSyncObligation: Sendable, Equatable {
        let id: UInt64
        let target: ControllerTarget
        let layoutRevision: UInt64
    }

    private struct ConfirmedControllerSync: Sendable, Equatable {
        let target: ControllerTarget
        let layoutRevision: UInt64
    }

    private struct ResizeQueueState: Sendable {
        /// Explicit live local resize intent bound to an online connection identity (needed so live
        /// shared-writer resizes submit while offline/reconnect shared-observer revisions never do).
        var explicitLocalResize: LiveConnectionTarget?
        var nextObligationID: UInt64 = 0
        /// Sole owner of forced `observer -> controller` promotion synchronization. Retained across
        /// transient failures (e.g., lagged `replayLeg`) and retired immediately when submitted or
        /// when controller ownership ends (including `controller -> shared observer` demotion).
        var controllerObligation: ControllerSyncObligation?
        /// Tracks the latest confirmed controller resize `(target, layoutRevision)` so a promotion
        /// resize already sent (or in-flight) for the exact same controller arbitration epoch &
        /// layout revision never schedules a duplicate forced submission.
        var lastConfirmedControllerSync: ConfirmedControllerSync?
        var lastFailed: FailedResizeAttempt?
        var inFlight = false
        var closed = false
        var consumerWaiter: CheckedContinuation<Void, Never>?
        var drainWaiters: [CheckedContinuation<Void, Never>] = []

        mutating func pruneStaleState(using admissionState: ResizeAdmissionState) {
            if let obligation = controllerObligation {
                if admissionState.isTerminated || admissionState.isHistoryOnly
                    || !obligation.target.matches(admissionState) {
                    controllerObligation = nil
                }
            }
            if let explicit = explicitLocalResize {
                if admissionState.isTerminated || admissionState.isHistoryOnly
                    || !explicit.matches(admissionState)
                    || admissionState.localLayoutRevision == admissionState.lastSubmittedResizeRevision {
                    explicitLocalResize = nil
                }
            }
        }

        mutating func resolve(using admissionState: ResizeAdmissionState) -> AdmittedResize? {
            pruneStaleState(using: admissionState)
            guard !closed, !admissionState.isTerminated, !admissionState.isHistoryOnly else {
                explicitLocalResize = nil
                return nil
            }
            let isController = admissionState.parsedRole == .controller
                && admissionState.deliveredRole == .controller
                && admissionState.parsedArbitrationEpoch > 0
                && admissionState.parsedArbitrationEpoch == admissionState.deliveredArbitrationEpoch
            let activeObligationID = isController ? controllerObligation?.id : nil
            let controllerHasUnsubmitted = isController
                && admissionState.localLayoutRevision != admissionState.lastSubmittedResizeRevision
            let needsSend = (activeObligationID != nil) || controllerHasUnsubmitted || (explicitLocalResize != nil)
            guard needsSend else { return nil }
            // Controller resizes (forced promotion, reconciliation, or live) always carry their originating
            // controller arbitration epoch through final wire admission; explicit live shared-writer resizes
            // (`!isController`) retain ordinary writable semantics (`nil`).
            let requiredControllerEpoch: UInt64? = isController ? admissionState.parsedArbitrationEpoch : nil
            guard let admission = admissionState.deliveredSnapshot.capture(
                .resize(controllerArbitrationEpoch: requiredControllerEpoch),
                from: admissionState.parsed
            ),
                  let liveTarget = LiveConnectionTarget(recording: admissionState) else {
                return nil
            }
            if let failed = lastFailed,
               failed.layoutRevision == admissionState.localLayoutRevision,
               failed.stamp == admission.stamp,
               failed.requiredControllerArbitrationEpoch == requiredControllerEpoch {
                explicitLocalResize = nil
                return nil
            }
            return AdmittedResize(
                size: admissionState.latestLocalLayoutSize,
                layoutRevision: admissionState.localLayoutRevision,
                admission: admission,
                liveTarget: liveTarget,
                controllerTarget: isController ? ControllerTarget(recording: admissionState) : nil,
                requiredControllerArbitrationEpoch: requiredControllerEpoch,
                obligationID: activeObligationID
            )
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
                    let bound = TerminalWriteToken(
                        handleID: token.handleID,
                        generation: token.generation,
                        replayLeg: token.replayLeg
                    ) {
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
                let token = inputGate.token(for: request.admission)
                let sent: Bool
                if token.isCurrent() {
                    sent = await transport.resize(request.size, token: token)
                    if sent {
                        inputGate.markResizeSubmitted(revision: request.layoutRevision)
                    }
                } else {
                    sent = false
                }
                let wakeups = resizeLock.withLock { state -> [CheckedContinuation<Void, Never>] in
                    state.inFlight = false
                    if sent {
                        state.lastFailed = nil
                        if let controllerTarget = request.controllerTarget {
                            state.lastConfirmedControllerSync = ConfirmedControllerSync(
                                target: controllerTarget,
                                layoutRevision: request.layoutRevision
                            )
                        }
                        if let obligation = state.controllerObligation {
                            let matchedByID = (request.obligationID == obligation.id)
                            let matchedByControllerLayout = (request.controllerTarget == obligation.target)
                                && (request.layoutRevision >= obligation.layoutRevision)
                            if matchedByID || matchedByControllerLayout {
                                state.controllerObligation = nil
                            }
                        }
                    } else {
                        state.lastFailed = FailedResizeAttempt(
                            layoutRevision: request.layoutRevision,
                            stamp: request.admission.stamp,
                            requiredControllerArbitrationEpoch: request.requiredControllerArbitrationEpoch
                        )
                    }
                    let admissionState = inputGate.resizeAdmissionState()
                    if state.explicitLocalResize == nil,
                       admissionState.localLayoutRevision > request.layoutRevision,
                       let liveTarget = LiveConnectionTarget(recording: admissionState),
                       liveTarget == request.liveTarget {
                        // A newer live local resize arrived on the same online connection while in-flight.
                        state.explicitLocalResize = liveTarget
                    }
                    let ready = state.resolve(using: admissionState) != nil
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

    /// Arms an explicit live local resize bound strictly to the current online connection identity
    /// (offline or pre-disconnect shared-observer revisions never survive reconnect).
    func notifyLocalLayoutChanged() {
        let wakeups = resizeLock.withLock { state -> [CheckedContinuation<Void, Never>] in
            guard !state.closed else { return [] }
            let admissionState = inputGate.resizeAdmissionState()
            guard !admissionState.isTerminated, !admissionState.isHistoryOnly else { return [] }
            if let liveTarget = LiveConnectionTarget(recording: admissionState) {
                state.explicitLocalResize = liveTarget
            }
            let ready = state.resolve(using: admissionState) != nil
            return state.takeWakeups(ready: ready)
        }
        for waiter in wakeups { waiter.resume() }
    }

    /// Requests syncing the latest local layout size to the host on the current confirmed controller.
    /// `force: true` creates the sole `controllerObligation` for `observer -> controller` promotions so
    /// the host converges even if `localLayoutRevision` was previously submitted, and retires immediately
    /// if controller ownership ends before submission.
    func requestControllerLayoutSync(force: Bool) {
        let wakeups = resizeLock.withLock { state -> [CheckedContinuation<Void, Never>] in
            guard !state.closed else { return [] }
            let admissionState = inputGate.resizeAdmissionState()
            guard !admissionState.isTerminated, !admissionState.isHistoryOnly else { return [] }
            if force, let controllerTarget = ControllerTarget(recording: admissionState) {
                let alreadyConfirmed = state.lastConfirmedControllerSync.map {
                    $0.target == controllerTarget && $0.layoutRevision >= admissionState.localLayoutRevision
                } ?? false
                if !alreadyConfirmed {
                    state.nextObligationID &+= 1
                    state.controllerObligation = ControllerSyncObligation(
                        id: state.nextObligationID,
                        target: controllerTarget,
                        layoutRevision: admissionState.localLayoutRevision
                    )
                    state.lastFailed = nil
                }
            }
            let ready = state.resolve(using: admissionState) != nil
            return state.takeWakeups(ready: ready)
        }
        for waiter in wakeups { waiter.resume() }
    }

    private func reevaluatePending() {
        writes.purge()
        let wakeups = resizeLock.withLock { state -> [CheckedContinuation<Void, Never>] in
            let admissionState = inputGate.resizeAdmissionState()
            let ready = state.resolve(using: admissionState) != nil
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
            state.explicitLocalResize = nil
            state.controllerObligation = nil
            state.lastConfirmedControllerSync = nil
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
                state.explicitLocalResize = nil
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
