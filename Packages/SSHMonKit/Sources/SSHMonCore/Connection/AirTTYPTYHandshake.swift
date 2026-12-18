import Foundation
import os

enum AirTTYPTYDeliveryMode: Sendable { case directP1, attachment }

final class AirTTYDeliveryFlag: Sendable {
    private let delivered = OSAllocatedUnfairLock(initialState: false)
    var isDelivered: Bool { delivered.withLock { $0 } }
    func markDelivered() { delivered.withLock { $0 = true } }
}

/// Handle-bound synchronous consumer-delivery barrier for L2 handoff release & FIFO shell-replacement ACKs.
final class AirTTYPTYDeliveryGate: Sendable {
    private struct State: Sendable {
        var handoffDelivered = false; var cancelled = false
        var pendingAckGenerations: [UInt64] = []; var ackPumpActive = false
    }
    let clientInstanceID: String
    private let state = OSAllocatedUnfairLock(initialState: State())
    init(clientInstanceID: String) { self.clientInstanceID = clientInstanceID }

    var isHandoffDelivered: Bool { state.withLock { $0.handoffDelivered && !$0.cancelled } }
    var isCancelled: Bool { state.withLock { $0.cancelled } }

    @discardableResult
    func markHandoffDelivered(clientInstanceID: String) -> Bool {
        guard clientInstanceID == self.clientInstanceID else { return false }
        return state.withLock { s in
            guard !s.cancelled, !s.handoffDelivered else { return false }
            s.handoffDelivered = true; return true
        }
    }

    func enqueueShellReplacedAck(clientInstanceID: String, generation: UInt64) -> Bool {
        guard clientInstanceID == self.clientInstanceID, generation > 0 else { return false }
        return state.withLock { s in
            guard !s.cancelled else { return false }
            s.pendingAckGenerations.append(generation)
            guard !s.ackPumpActive else { return false }
            s.ackPumpActive = true; return true
        }
    }

    func nextPendingAckGeneration() -> UInt64? {
        state.withLock { s in
            if s.cancelled || s.pendingAckGenerations.isEmpty {
                s.pendingAckGenerations.removeAll(keepingCapacity: false); s.ackPumpActive = false; return nil
            }
            return s.pendingAckGenerations.removeFirst()
        }
    }

    func finishAckPumpOnError() { state.withLock { $0.pendingAckGenerations.removeAll(keepingCapacity: false); $0.ackPumpActive = false } }
    func cancel() { state.withLock { $0.cancelled = true; $0.pendingAckGenerations.removeAll(keepingCapacity: false); $0.ackPumpActive = false } }
}

/// Diagnostics hooks installed on `ConnectionClient` before opening a PTY for deterministic test barriers.
struct AirTTYPTYReadHooks: Sendable {
    var l1BufferHooks: AirTTYStreamBufferHooks?
    var onReadStart: (@Sendable (Int) -> Void)?
    var onReadComplete: (@Sendable (Int) -> Void)?
    var onBeforeAdopt: (@Sendable () async -> Void)?
    var onHandoffStaged: (@Sendable (Int) -> Void)?
    var onInputLaneWaitEnter: (@Sendable () -> Void)?
    var onBeforeWireWrite: (@Sendable (UInt8, Data) async -> Void)?
    var onHandoffWriteResult: (@Sendable (Bool) async -> Void)?
    var onCloseVerdictAccepted: (@Sendable (String?) -> Void)?

    init(
        l1BufferHooks: AirTTYStreamBufferHooks? = nil,
        onReadStart: (@Sendable (Int) -> Void)? = nil, onReadComplete: (@Sendable (Int) -> Void)? = nil,
        onBeforeAdopt: (@Sendable () async -> Void)? = nil,
        onHandoffStaged: (@Sendable (Int) -> Void)? = nil, onInputLaneWaitEnter: (@Sendable () -> Void)? = nil,
        onBeforeWireWrite: (@Sendable (UInt8, Data) async -> Void)? = nil,
        onHandoffWriteResult: (@Sendable (Bool) async -> Void)? = nil,
        onCloseVerdictAccepted: (@Sendable (String?) -> Void)? = nil
    ) {
        self.l1BufferHooks = l1BufferHooks; self.onReadStart = onReadStart; self.onReadComplete = onReadComplete
        self.onBeforeAdopt = onBeforeAdopt
        self.onHandoffStaged = onHandoffStaged; self.onInputLaneWaitEnter = onInputLaneWaitEnter
        self.onHandoffWriteResult = onHandoffWriteResult
        self.onBeforeWireWrite = onBeforeWireWrite; self.onCloseVerdictAccepted = onCloseVerdictAccepted
    }
}

/// Local input-path feedback emitted by `AirTTYPTYActivity` (and `FakePTYHandle`) without
/// altering the frozen public `AirTTYPTYInputEvent` enum (§2, B2/M1).
enum AirTTYPTYLocalFeedback: Sendable, Equatable {
    case input(AirTTYPTYInputEvent)
    case controlDenied(reason: String)

    var terminalEvent: AirTTYTerminalEvent {
        switch self {
        case .input(let event): .input(event)
        case .controlDenied(let reason): .controlDenied(reason: reason, kind: .write)
        }
    }
}

/// Bounded local input-feedback buffer replacing unbounded `AsyncStream.makeStream()` (M1).
///
/// Below `maxBuffered` items, feedback preserves exact FIFO order. Once full, coalescable
/// latest-value events (`queued`, `controlDenied`) keep the latest value while non-droppable
/// byte-count events (`flushed`, `discarded`, `queueFull`) losslessly accumulate byte totals
/// so memory stays strictly bounded and no byte count or denial is silently lost.
final class AirTTYInputFeedbackBuffer: Sendable {
    static let defaultMaxBuffered = 32

    private enum Kind: Hashable {
        case queued
        case flushed
        case discarded
        case queueFull
        case controlDenied
    }

    private struct ConsumerWaiter: Sendable {
        let id: UUID
        let continuation: CheckedContinuation<AirTTYPTYLocalFeedback?, Never>
    }

    private struct State: Sendable {
        let maxBuffered: Int
        var buffered: [AirTTYPTYLocalFeedback] = []
        var consumer: ConsumerWaiter?
        var finished = false
        var peakBufferedCount = 0
        var coalescedCount = 0

        mutating func enqueueLocked(_ feedback: AirTTYPTYLocalFeedback) {
            if buffered.count < maxBuffered {
                buffered.append(feedback)
                peakBufferedCount = max(peakBufferedCount, buffered.count)
                return
            }
            coalescedCount += 1
            let incomingKind = Self.kind(of: feedback)
            if let existingIndex = buffered.lastIndex(where: { Self.kind(of: $0) == incomingKind }) {
                buffered[existingIndex] = Self.merge(buffered[existingIndex], with: feedback)
                return
            }
            compactLocked()
            buffered.append(feedback)
            peakBufferedCount = max(peakBufferedCount, buffered.count)
        }

        mutating func compactLocked() {
            var compacted: [AirTTYPTYLocalFeedback] = []
            var indexByKind: [Kind: Int] = [:]
            for item in buffered {
                let itemKind = Self.kind(of: item)
                if let index = indexByKind[itemKind] {
                    compacted[index] = Self.merge(compacted[index], with: item)
                } else {
                    indexByKind[itemKind] = compacted.count
                    compacted.append(item)
                }
            }
            buffered = compacted
        }

        private static func kind(of feedback: AirTTYPTYLocalFeedback) -> Kind {
            switch feedback {
            case .input(.queued): .queued
            case .input(.flushed): .flushed
            case .input(.discarded): .discarded
            case .input(.queueFull): .queueFull
            case .controlDenied: .controlDenied
            }
        }

        private static func merge(
            _ existing: AirTTYPTYLocalFeedback,
            with incoming: AirTTYPTYLocalFeedback
        ) -> AirTTYPTYLocalFeedback {
            switch (existing, incoming) {
            case (.input(.queued), .input(.queued(let total))):
                return .input(.queued(totalBytes: total))
            case (.input(.flushed(let a)), .input(.flushed(let b))):
                return .input(.flushed(bytes: saturatingAdd(a, b)))
            case (.input(.discarded(let a)), .input(.discarded(let b))):
                return .input(.discarded(bytes: saturatingAdd(a, b)))
            case (.input(.queueFull(let a)), .input(.queueFull(let b))):
                return .input(.queueFull(rejectedBytes: saturatingAdd(a, b)))
            case (.controlDenied, .controlDenied(let reason)):
                return .controlDenied(reason: reason)
            default:
                return incoming
            }
        }

        private static func saturatingAdd(_ lhs: Int, _ rhs: Int) -> Int {
            let (sum, overflow) = lhs.addingReportingOverflow(rhs)
            return overflow ? Int.max : sum
        }
    }

    private let lock: OSAllocatedUnfairLock<State>

    init(maxBuffered: Int = defaultMaxBuffered) {
        precondition(maxBuffered >= 5, "AirTTYInputFeedbackBuffer requires room for all 5 feedback kinds")
        self.lock = OSAllocatedUnfairLock(initialState: State(maxBuffered: maxBuffered))
    }

    deinit {
        finish()
    }

    var isFinished: Bool { lock.withLock { $0.finished } }
    var peakBufferedCount: Int { lock.withLock { $0.peakBufferedCount } }
    var coalescedCount: Int { lock.withLock { $0.coalescedCount } }

    @discardableResult
    func yield(_ feedback: AirTTYPTYLocalFeedback) -> Bool {
        let result: (accepted: Bool, waiter: CheckedContinuation<AirTTYPTYLocalFeedback?, Never>?) = lock.withLock { state in
            guard !state.finished else { return (false, nil) }
            if let waiter = state.consumer {
                state.consumer = nil
                return (true, waiter.continuation)
            }
            state.enqueueLocked(feedback)
            return (true, nil)
        }
        result.waiter?.resume(returning: feedback)
        return result.accepted
    }

    func finish() {
        let waiter: CheckedContinuation<AirTTYPTYLocalFeedback?, Never>? = lock.withLock { state in
            guard !state.finished else { return nil }
            state.finished = true
            let existing = state.consumer?.continuation
            state.consumer = nil
            return existing
        }
        waiter?.resume(returning: nil)
    }

    nonisolated func stream() -> AsyncStream<AirTTYTerminalEvent> {
        stream(compactMap: { $0.terminalEvent })
    }

    nonisolated func inputEventsStream() -> AsyncStream<AirTTYPTYInputEvent> {
        stream(compactMap: { feedback -> AirTTYPTYInputEvent? in
            guard case .input(let event) = feedback else { return nil }
            return event
        })
    }

    private nonisolated func stream<Output: Sendable>(
        compactMap transform: @escaping @Sendable (AirTTYPTYLocalFeedback) -> Output?
    ) -> AsyncStream<Output> {
        AsyncStream(unfolding: { [weak self] in
            guard let self else { return nil }
            while let feedback = await self.next() {
                if let output = transform(feedback) { return output }
            }
            return nil
        })
    }

    private func next() async -> AirTTYPTYLocalFeedback? {
        if Task.isCancelled { return nil }
        let fast: (done: Bool, value: AirTTYPTYLocalFeedback?) = lock.withLock { state in
            if !state.buffered.isEmpty {
                return (true, state.buffered.removeFirst())
            }
            return state.finished ? (true, nil) : (false, nil)
        }
        if fast.done { return fast.value }

        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let action: (
                    immediate: (Bool, AirTTYPTYLocalFeedback?),
                    replaced: CheckedContinuation<AirTTYPTYLocalFeedback?, Never>?
                ) = lock.withLock { state in
                    if Task.isCancelled { return ((true, nil), nil) }
                    if !state.buffered.isEmpty {
                        return ((true, state.buffered.removeFirst()), nil)
                    }
                    if state.finished { return ((true, nil), nil) }
                    let replaced = state.consumer?.continuation
                    state.consumer = ConsumerWaiter(id: waiterID, continuation: continuation)
                    return ((false, nil), replaced)
                }
                action.replaced?.resume(returning: nil)
                if action.immediate.0 {
                    continuation.resume(returning: action.immediate.1)
                }
            }
        } onCancel: {
            let cancelled: CheckedContinuation<AirTTYPTYLocalFeedback?, Never>? = self.lock.withLock { state in
                guard state.consumer?.id == waiterID else { return nil }
                let existing = state.consumer?.continuation
                state.consumer = nil
                return existing
            }
            cancelled?.resume(returning: nil)
        }
    }
}

/// Immutable opening handshake metadata, ordered L1 event stream, bounded local feedback stream,
/// and unified two-step input handoff implemented by both `AirTTYClientPTY` and `FakePTYHandle`.
protocol AirTTYPTYHandshake: PTYHandle {
    var replayFrom: UInt64 { get }
    var replayUntil: UInt64 { get }
    var shellGeneration: UInt64 { get }
    var initialControl: AirTTYPTYControlState { get }
    var accessScope: AirTTYAttachAccessScope? { get }
    var orderedEvents: AsyncStream<AirTTYTerminalEvent> { get }
    /// Bounded local feedback stream delivering `.input(...)` and local `.controlDenied(reason:)`.
    var localFeedbackEvents: AsyncStream<AirTTYTerminalEvent> { get }
    var l1Metrics: AirTTYStreamBufferMetrics? { get }

    func discardInput(bytes: Int)
    func write(_ data: Data, canQueue: Bool, forGeneration: UInt64?) async throws -> Bool
    func claimControl(_ claim: AirTTYControlClaim, size: TerminalSize) async throws -> Bool
    /// Requests host termination with a unique `requestID` without locally closing the wire (Clause 6).
    func requestHostClose() async -> AirTTYHostCloseSendResult
    /// Reports whether the host has already delivered an accepted close verdict (exit or matched denial).
    func hasAcceptedHostCloseVerdict(for requestID: String) async -> Bool
    /// Latest host-confirmed control state observed on this handle (Clause 5).
    var latestControlState: AirTTYPTYControlState { get async }
    /// Records a transport write/resize failure so the read side unblocks with a unique outcome (M4).
    func noteTransportWriteFailure(_ error: AirTTYConnError) async
    /// Preserve the host but settle all input owned by this logical attachment.
    func detachForTermination() async
    /// Aborts local transport & L1 immediately without sending `PTYFrame.close` (B7 `upgradeRequired`).
    func abortTransport() async
    /// Step 2 of attachment handoff: flushes or discards staged input after L2 consumer dequeues `attached` & `controlChanged`.
    func releaseAdoptedInput() async -> (events: [AirTTYPTYInputEvent], error: (any Error)?)
    /// Clears any staged input if the attachment stops/aborts before Step 2 completes.
    func cancelAdoptedInput() async
    /// Synchronous notification bound to `clientInstanceID` fired when L2 consumer dequeues initial `.controlChanged`.
    func notifyHandoffDelivered(clientInstanceID: String)
    /// Synchronous notification bound to `(clientInstanceID, generation)` fired when L2 consumer dequeues `.shellReplaced`.
    func notifyShellReplacedDelivered(clientInstanceID: String, generation: UInt64)
}

extension AirTTYPTYHandshake {
    var latestControlState: AirTTYPTYControlState { get async { initialControl } }
    func hasAcceptedHostCloseVerdict(for requestID: String) async -> Bool { false }
    func notifyHandoffDelivered(clientInstanceID: String) {}
    func notifyShellReplacedDelivered(clientInstanceID: String, generation: UInt64) {}
}

/// Internal extension implemented by `ConnectionClient` and `FakeConnectionService` to defer
/// queued-input flush until after `AirTTYTerminalAttachment` emits `attached` and `controlChanged`,
/// and to keep wire `inputDropped` strictly inside `orderedEvents`.
protocol AirTTYDeferredHandoffService: ConnectionService {
    func openPTYForAttachment(
        _ target: AirTTYConnectionTarget,
        size: TerminalSize,
        term: String,
        name: String?,
        labels: [String: String],
        resume: AirTTYPTYResume?,
        interactive: Bool,
        credentialSource: (any AirTTYCredentialSource)?,
        requestContext: AirTTYConnectionRequestContext
    ) async throws -> any PTYHandle
}

/// Tracks hosted PTY handles, cross-handle monotonicity baselines (M6), and performs the single
/// unified input handoff (B3/M5) for both attachment and direct P1 `openPTY` callers.
actor AirTTYPTYAttachments {
    private struct Attachment {
        weak var handle: AirTTYClientPTY?
        let activity: AirTTYPTYActivity
        let replayFrom: UInt64
    }

    private struct SessionBaseline {
        var replayFrom: UInt64
        var writableShellGeneration: UInt64
    }

    private static let maxStoredBaselines = 256
    private var bySession: [String: Attachment] = [:]
    private var baselines: [String: SessionBaseline] = [:]
    private var baselineOrder: [String] = []

    func prepareResume(_ id: String) async {
        if let attachment = bySession[id] {
            let currentGen = await attachment.activity.currentShellGeneration
            recordBaseline(id: id, replayFrom: attachment.replayFrom, writableShellGeneration: currentGen)
            if !(await attachment.activity.stopped) {
                _ = await attachment.handle?.detach()
            }
        }
    }

    /// Enforces cross-handle monotonicity on same hosted session resume (M6).
    /// Resets baseline naturally when opening a new or replaced session.
    func validateResume(_ session: AirTTYPTYSessionControlMessage, for resume: AirTTYPTYResume?) async throws {
        guard let resume, session.resumed, session.ptySessionId == resume.ptySessionID else { return }
        guard session.replayFrom >= resume.resumeOffset else {
            throw AirTTYConnectionHTTP.protocolError("PTY resume replayFrom regressed below requested offset")
        }
        var minReplayFrom = resume.resumeOffset
        var minGeneration: UInt64 = 1
        if let baseline = baselines[resume.ptySessionID] {
            minReplayFrom = max(minReplayFrom, baseline.replayFrom)
            minGeneration = max(minGeneration, baseline.writableShellGeneration)
        }
        if let previous = bySession[resume.ptySessionID] {
            minReplayFrom = max(minReplayFrom, previous.replayFrom)
            minGeneration = max(minGeneration, await previous.activity.currentShellGeneration)
        }
        guard session.replayFrom >= minReplayFrom else {
            throw AirTTYConnectionHTTP.protocolError("PTY resume replayFrom regressed below previous session baseline")
        }
        guard session.shellGeneration >= minGeneration else {
            throw AirTTYConnectionHTTP.protocolError("PTY resume writable shellGeneration regressed")
        }
    }

    /// Single unified input handoff (B3/M5): adopts the new handle, finishes old input ownership,
    /// discards ineligible or unwritable queued input on the old handle before new `attached`,
    /// stages eligible input behind the FIFO barrier, and releases immediately for direct P1 callers.
    func adopt(
        _ handle: AirTTYClientPTY,
        replacing requestedID: String?,
        releaseImmediately: Bool
    ) async throws {
        await pruneReleased(except: requestedID)
        let previous = requestedID.flatMap { bySession.removeValue(forKey: $0) }
        let sameID = handle.resumed && handle.ptySessionID == requestedID
        if let requestedID, !sameID { removeBaseline(id: requestedID) }
        if let id = handle.ptySessionID {
            bySession[id] = Attachment(handle: handle, activity: handle.activity, replayFrom: handle.replayFrom)
            let generation = await handle.activity.currentShellGeneration
            recordBaseline(id: id, replayFrom: handle.replayFrom, writableShellGeneration: generation)
        }
        if let previous {
            let eligibleGeneration: UInt64? = if sameID,
                await handle.activity.canAdoptInitialInput(generation: handle.shellGeneration) {
                handle.shellGeneration
            } else {
                nil
            }
            if let pending = await previous.activity.relinquish(resuming: eligibleGeneration, finishImmediately: false),
               let generation = eligibleGeneration {
                if await handle.activity.stageAdoptedInput(pending, generation: generation) {
                    if releaseImmediately {
                        let handoff = await handle.activity.releaseHandoffForDirectCaller()
                        await previous.activity.finishTransfer(handoff.events)
                        if let error = handoff.error { throw error }
                        return
                    }
                    await previous.activity.finishTransfer()
                    return
                }
                await previous.activity.finishTransfer([.discarded(bytes: pending.count)])
            }
        }
        if releaseImmediately {
            _ = await handle.activity.releaseHandoffForDirectCaller()
        }
    }

    func sessionLost(_ id: String) async {
        removeBaseline(id: id)
        if let previous = bySession.removeValue(forKey: id) {
            _ = await previous.activity.relinquish(resuming: nil, finishImmediately: true)
        }
    }

    private func recordBaseline(id: String, replayFrom: UInt64, writableShellGeneration: UInt64) {
        if var existing = baselines[id] {
            existing.replayFrom = max(existing.replayFrom, replayFrom)
            existing.writableShellGeneration = max(existing.writableShellGeneration, writableShellGeneration)
            baselines[id] = existing
            return
        }
        baselines[id] = SessionBaseline(replayFrom: replayFrom, writableShellGeneration: writableShellGeneration)
        baselineOrder.append(id)
        if baselineOrder.count > Self.maxStoredBaselines {
            baselines.removeValue(forKey: baselineOrder.removeFirst())
        }
    }

    private func removeBaseline(id: String) {
        baselines.removeValue(forKey: id)
        if let index = baselineOrder.firstIndex(of: id) { baselineOrder.remove(at: index) }
    }

    private func pruneReleased(except requestedID: String?) async {
        for (id, attachment) in bySession where attachment.handle == nil && id != requestedID {
            let currentGen = await attachment.activity.currentShellGeneration
            recordBaseline(id: id, replayFrom: attachment.replayFrom, writableShellGeneration: currentGen)
            if !(await attachment.activity.hasPendingInput()), bySession[id]?.activity === attachment.activity {
                bySession.removeValue(forKey: id)
            }
        }
    }
}
