import Foundation
import os

/// Identity installed with the displayed frame. Permission itself belongs to delivered.
struct WriteAdmissionStamp: Sendable, Equatable {
    fileprivate(set) var handleID: String?
    fileprivate(set) var attachEpoch: UInt64 = 0
    fileprivate(set) var sessionID: String?
    fileprivate(set) var writableGeneration: UInt64?
    fileprivate(set) var generationEpoch: UInt64 = 0
    fileprivate(set) var permissionEpoch: UInt64 = 0
    fileprivate(set) var online = false
    fileprivate(set) var inReplay = false
    fileprivate(set) var connectionEpoch: UInt64 = 0

    var attachmentStamp: AttachmentIdentityStamp? {
        guard online, let sessionID, let generation = writableGeneration else { return nil }
        return AttachmentIdentityStamp(
            attachEpoch: attachEpoch,
            handleID: handleID,
            sessionID: sessionID,
            generation: generation,
            generationEpoch: generationEpoch
        )
    }
}

struct AttachmentIdentityStamp: Sendable, Equatable {
    let attachEpoch: UInt64
    let handleID: String?
    let sessionID: String
    let generation: UInt64
    let generationEpoch: UInt64
}

struct TerminalControlTarget: Sendable, Equatable {
    let sessionID: String
    let generation: UInt64
    let attachEpoch: UInt64
    let generationEpoch: UInt64
    let connectionEpoch: UInt64
}

struct TerminalControlAdmission: Sendable {
    let target: TerminalControlTarget
    let role: AirTTYPTYControlState.Role
    let arbitrationEpoch: UInt64
}

private struct InputCursor: Sendable, Equatable {
    var stamp = WriteAdmissionStamp()
    var role: AirTTYPTYControlState.Role?
    var writable = false
    var arbitrationEpoch: UInt64 = 0

    mutating func advance(_ event: AirTTYTerminalEvent) {
        switch event {
        case .attached(let info):
            stamp.attachEpoch &+= 1
            stamp.handleID = info.writeHandleID
            stamp.sessionID = info.sessionID
            stamp.writableGeneration = info.shellGeneration
            stamp.online = true
            stamp.inReplay = info.replayUntil > info.replayFrom
            writable = false
            role = nil
        case .replayEnded:
            stamp.inReplay = false
        case .shellReplaced(let generation):
            stamp.writableGeneration = generation
            stamp.generationEpoch &+= 1
        case .controlChanged(let control):
            if role != control.role { arbitrationEpoch &+= 1 }
            role = control.role
            // A grant must not authorize input from an earlier read-only frame.
            if writable != control.canWrite { stamp.permissionEpoch &+= 1 }
            writable = control.canWrite
        case .controlDenied:
            arbitrationEpoch &+= 1
        case .reconnecting, .daemonRestarting:
            // The original handle still owns Q40 until replacement or end.
            if stamp.online { stamp.connectionEpoch &+= 1 }
            stamp.online = false
        case .reconnected:
            stamp.online = true
        case .ended:
            stamp.sessionID = nil
            role = nil
            writable = false
            stamp.online = false
            stamp.inReplay = false
        case .output, .streamGap, .routeChanged, .input, .reconnectFailed:
            break
        }
    }
}

struct WriteAdmission: Sendable, Equatable {
    enum Kind: Sendable, Equatable {
        case user, reply(generation: UInt64?), delivery, resize
    }

    let kind: Kind
    fileprivate let stamp: WriteAdmissionStamp

    var sessionID: String? { stamp.sessionID }
    var generation: UInt64? { stamp.writableGeneration }
    var attachmentStamp: AttachmentIdentityStamp? { stamp.attachmentStamp }
    var immediateSessionID: String? {
        switch kind {
        case .reply, .delivery: sessionID
        case .user, .resize: nil
        }
    }
}

struct WriteAdmissionSnapshot: Sendable, Equatable {
    let isOpen: Bool
    fileprivate let current: WriteAdmissionStamp
    fileprivate let writable: Bool

    var permitsUnboundReservation: Bool { isOpen && current.attachEpoch == 0 }

    func capture(_ kind: WriteAdmission.Kind, from stamp: WriteAdmissionStamp) -> WriteAdmission? {
        let admission = WriteAdmission(kind: kind, stamp: stamp)
        return validate(admission) == nil ? admission : nil
    }

    var currentAttachmentStamp: AttachmentIdentityStamp? { current.attachmentStamp }

    func captureAttachmentIdentity(from stamp: WriteAdmissionStamp) -> AttachmentIdentityStamp? {
        guard let candidate = stamp.attachmentStamp, matchesAttachmentIdentity(candidate) else { return nil }
        return candidate
    }

    func matchesAttachmentIdentity(_ identity: AttachmentIdentityStamp) -> Bool {
        guard isOpen, let current = current.attachmentStamp else { return false }
        return current == identity
    }

    /// A nil rejection means valid. Only Connection decides how to queue offline input.
    func validate(_ admission: WriteAdmission) -> TerminalDeliveryRejection? {
        guard isOpen else { return .closed }
        let stamp = admission.stamp
        guard stamp.attachEpoch == current.attachEpoch, stamp.handleID == current.handleID,
              current.sessionID != nil, stamp.sessionID == current.sessionID else { return .notAttached }
        switch admission.kind {
        case .user:
            break
        case .reply, .delivery:
            guard stamp.online, current.online,
                  stamp.connectionEpoch == current.connectionEpoch else { return .notAttached }
        case .resize:
            guard !stamp.inReplay, !current.inReplay, stamp.online, current.online,
                  stamp.connectionEpoch == current.connectionEpoch else { return .notAttached }
            return nil
        }
        guard stamp.generationEpoch == current.generationEpoch,
              stamp.writableGeneration == current.writableGeneration,
              let generation = current.writableGeneration else { return .staleGeneration }
        if case .reply(let expected?) = admission.kind, expected != generation { return .staleGeneration }
        guard writable, stamp.permissionEpoch == current.permissionEpoch else { return .notWritable }
        return nil
    }
}

struct ResizeAdmissionState: Sendable, Equatable {
    let isTerminated: Bool
    let isHistoryOnly: Bool
    let parsed: WriteAdmissionStamp
    let deliveredAttachEpoch: UInt64
    let deliveredSnapshot: WriteAdmissionSnapshot
}

/// Single authoritative atomic admission gate shared by `runEventReader`, `@MainActor` callers,
/// `parserQueue`, and `TerminalSessionTransportWriter` (B1, B4, Structural #4).
///
/// Tracks two epoch perspectives under one `OSAllocatedUnfairLock`:
/// - `delivered`: updated synchronously in `runEventReader` the instant `iterator.next()` returns
///   an event (BEFORE enqueueing into `TerminalOutputCoalescer`).
/// - `parsed`: updated on `parserQueue` when the corresponding barrier executes.
/// Also owns session lifecycle termination and the single configuration queue so first entry into
/// any terminal state (detaching / ended / revoked) settles pending configuration once off-lock.
final class TerminalSessionInputGate: Sendable {
    private struct State: Sendable {
        var delivered = InputCursor()
        var parsed = InputCursor()
        var onAdmissionChanged: (@Sendable () -> Void)?
        var configuration: TerminalSessionConfigurationQueue

        func snapshot(closed: Bool = false) -> WriteAdmissionSnapshot {
            WriteAdmissionSnapshot(isOpen: !closed && isWriteOpen, current: delivered.stamp,
                                   writable: delivered.writable)
        }

        var inputClosed = false
        var isDetaching = false
        var isEnded = false
        var isRevoked = false
        var isRestoring = false
        var isHistoryOnly = false

        var isTerminated: Bool {
            isDetaching || isEnded || isRevoked
        }

        var isWriteOpen: Bool {
            !inputClosed && !isTerminated && !isRestoring && !isHistoryOnly
        }

        var allowsLocalResize: Bool {
            (!isTerminated && !isRestoring) && (!inputClosed || isHistoryOnly)
        }
    }

    private let lock: OSAllocatedUnfairLock<State>
    private let scope: TerminalSessionScope?

    init(
        startsInRestorePreparation: Bool = false,
        startsInHistoryOnly: Bool = false,
        awaitingRestorePublish: Bool = false,
        scope: TerminalSessionScope? = nil
    ) {
        self.scope = scope
        var initial = State(configuration: TerminalSessionConfigurationQueue(awaitingRestorePublish: awaitingRestorePublish))
        if startsInHistoryOnly {
            initial.isHistoryOnly = true
            initial.inputClosed = true
        } else if startsInRestorePreparation {
            initial.isRestoring = true
        }
        if scope?.isLive == false {
            initial.isRevoked = true
            initial.inputClosed = true
            initial.configuration.awaitingRestorePublish = false
        }
        self.lock = OSAllocatedUnfairLock(initialState: initial)
    }

    var isInputClosed: Bool {
        lock.withLock { !$0.isWriteOpen }
    }

    var isHistoryOnly: Bool {
        lock.withLock { $0.isHistoryOnly }
    }

    var isTerminated: Bool {
        scope?.isLive == false || lock.withLock { $0.isTerminated }
    }

    var allowsLocalResize: Bool {
        lock.withLock { $0.allowsLocalResize }
    }

    /// Per-event atomic side-effect check (B4): must be checked before EACH individual
    /// `.bell`, `.send`, `.clipboardCopy`, `.notification`, and remote `.sizeChanged`.
    var canEmitLiveSideEffect: Bool {
        scope?.isLive != false && lock.withLock { !$0.isTerminated && !$0.isRestoring && !$0.isHistoryOnly }
    }

    func currentAdmissionSnapshot(queueClosed: Bool = false) -> WriteAdmissionSnapshot {
        let live = scope?.isLive != false
        return lock.withLock { $0.snapshot(closed: queueClosed || !live) }
    }

    func resizeAdmissionState() -> ResizeAdmissionState {
        let live = scope?.isLive != false
        return lock.withLock { state in
            ResizeAdmissionState(
                isTerminated: state.isTerminated || !live,
                isHistoryOnly: state.isHistoryOnly,
                parsed: state.parsed.stamp,
                deliveredAttachEpoch: state.delivered.stamp.attachEpoch,
                deliveredSnapshot: state.snapshot(closed: !live)
            )
        }
    }

    func onAdmissionChanged(_ handler: @escaping @Sendable () -> Void) {
        lock.withLock { $0.onAdmissionChanged = handler }
    }

    // Queue operations take the gate lock. Notify and settle continuations only after
    // unlocking, and let the writer re-read the current snapshot even if notifications overlap.
    private func update<Result: Sendable>(_ change: @Sendable (inout State) -> Result) -> Result {
        let (result, observer, droppedConfig) = lock.withLock {
            state -> (Result, (@Sendable () -> Void)?, CheckedContinuation<TerminalConfigurationResult, Never>?) in
            let previous = state.snapshot()
            let previousParsed = state.parsed.stamp
            let wasTerminated = state.isTerminated
            let result = change(&state)
            let terminatedNow = !wasTerminated && state.isTerminated
            let dropped = terminatedNow ? state.configuration.close() : nil
            let notify = (previous != state.snapshot() || previousParsed != state.parsed.stamp || terminatedNow)
                ? state.onAdmissionChanged
                : nil
            return (result, notify, dropped)
        }
        droppedConfig?.resume(returning: .closed)
        observer?()
        return result
    }

    func submitConfiguration(
        _ configuration: TerminalEngineConfiguration,
        continuation: CheckedContinuation<TerminalConfigurationResult, Never>,
        schedule: () -> Void
    ) {
        if scope?.isLive == false {
            markRevoked()
            continuation.resume(returning: .closed)
            return
        }
        let action = lock.withLock { state in
            state.configuration.submit(configuration, continuation: continuation, isClosed: state.isTerminated)
        }
        switch action {
        case .settleNow(let result):
            continuation.resume(returning: result)
        case .queued(let replaced, let shouldSchedule):
            replaced?.resume(returning: .superseded)
            if shouldSchedule { schedule() }
        }
    }

    func submitLayoutResize(_ size: TerminalSize, schedule: () -> Void) {
        guard scope?.isLive != false else { markRevoked(); return }
        let shouldSchedule = lock.withLock { state in
            state.configuration.submitLayoutResize(size, isClosed: state.isTerminated)
        }
        if shouldSchedule { schedule() }
    }

    func releaseRestoreConfigurationGate(schedule: () -> Void) {
        guard scope?.isLive != false else { markRevoked(); return }
        let shouldSchedule = lock.withLock { state in
            state.configuration.releaseRestoreGate(isClosed: state.isTerminated)
        }
        if shouldSchedule { schedule() }
    }

    func takeNextConfiguration() -> TerminalSessionConfigurationQueue.PendingBatch? {
        if scope?.isLive == false {
            markRevoked()
            return nil
        }
        return lock.withLock { state in
            state.configuration.takeNext(isClosed: state.isTerminated)
        }
    }

    func token(for admission: WriteAdmission) -> TerminalWriteToken {
        TerminalWriteToken(handleID: admission.stamp.handleID, generation: admission.generation) {
            self.currentAdmissionSnapshot().validate(admission) == nil
        }
    }

    var parsedStamp: WriteAdmissionStamp { lock.withLock { $0.parsed.stamp } }

    func captureParsed(_ kind: WriteAdmission.Kind) -> WriteAdmission? {
        let stamp = parsedStamp
        return currentAdmissionSnapshot().capture(kind, from: stamp)
    }

    func observeDeliveredEvent(_ event: AirTTYTerminalEvent) {
        update { state in
            state.delivered.advance(event)
            if case .ended = event { state.inputClosed = true }
        }
    }

    func observeParsedEvent(_ event: AirTTYTerminalEvent) {
        update { state in
            state.parsed.advance(event)
            if case .ended = event { state.isEnded = true }
        }
    }

    func controlAdmission(requireParsed: Bool = true) -> TerminalControlAdmission? {
        guard scope?.isLive != false else { return nil }
        return lock.withLock { state in
            let cursor = state.delivered
            let stamp = cursor.stamp
            guard state.isWriteOpen, (!requireParsed || cursor == state.parsed), stamp.online, let role = cursor.role,
                  let sessionID = stamp.sessionID, let generation = stamp.writableGeneration else { return nil }
            let target = TerminalControlTarget(sessionID: sessionID, generation: generation,
                                               attachEpoch: stamp.attachEpoch, generationEpoch: stamp.generationEpoch,
                                               connectionEpoch: stamp.connectionEpoch)
            return TerminalControlAdmission(target: target, role: role, arbitrationEpoch: cursor.arbitrationEpoch)
        }
    }

    func beginRestorePreparation() {
        update { state in
            state.isRestoring = true
        }
    }

    func finishRestorePreparation() {
        update { state in
            state.isRestoring = false
        }
    }

    func enterHistoryOnlyMode() {
        update { state in
            state.isRestoring = false
            state.isHistoryOnly = true
            state.inputClosed = true
        }
    }

    /// A delivered end fences writes immediately. Side effects follow the parser barrier
    /// unless the user has explicitly detached.
    func beginDetaching() -> Bool {
        update { state in
            guard !state.isEnded, !state.isDetaching else { return false }
            state.inputClosed = true
            state.isDetaching = true
            return true
        }
    }

    func markEnded() {
        update { state in
            state.inputClosed = true
            state.isEnded = true
        }
    }

    func markRevoked() {
        update { state in
            state.inputClosed = true
            state.isRevoked = true
        }
    }

    func closeWithoutStart() {
        update { state in
            state.inputClosed = true
            state.isDetaching = true
            state.isEnded = true
        }
    }

    func shutdownOnDeinit() {
        update { state in
            state.inputClosed = true
            state.isEnded = true
        }
    }
}
