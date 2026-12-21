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
    fileprivate(set) var connectionEpoch: UInt64 = 0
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
            writable = false
            role = nil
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
        case .output, .streamGap, .replayEnded, .routeChanged, .input, .reconnectFailed:
            break
        }
    }
}

struct WriteAdmission: Sendable, Equatable {
    enum Kind: Sendable, Equatable {
        case user, reply(generation: UInt64?), delivery
    }

    let kind: Kind
    fileprivate let stamp: WriteAdmissionStamp

    var sessionID: String? { stamp.sessionID }
    var generation: UInt64? { stamp.writableGeneration }
    var immediateSessionID: String? {
        switch kind {
        case .reply, .delivery: sessionID
        case .user: nil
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
        }
        guard stamp.generationEpoch == current.generationEpoch,
              stamp.writableGeneration == current.writableGeneration,
              let generation = current.writableGeneration else { return .staleGeneration }
        if case .reply(let expected?) = admission.kind, expected != generation { return .staleGeneration }
        guard writable, stamp.permissionEpoch == current.permissionEpoch else { return .notWritable }
        return nil
    }
}

/// Single authoritative atomic admission gate shared by `runEventReader`, `@MainActor` callers,
/// `parserQueue`, and `TerminalSessionTransportWriter` (B1, B4, Structural #4).
///
/// Tracks two epoch perspectives under one `OSAllocatedUnfairLock`:
/// - `delivered`: updated synchronously in `runEventReader` the instant `iterator.next()` returns
///   an event (BEFORE enqueueing into `TerminalOutputCoalescer`).
/// - `parsed`: updated on `parserQueue` when the corresponding barrier executes.
final class TerminalSessionInputGate: Sendable {
    private struct State: Sendable {
        var delivered = InputCursor()
        var parsed = InputCursor()
        var admissionChanged: (@Sendable () -> Void)?

        func snapshot(closed: Bool = false) -> WriteAdmissionSnapshot {
            WriteAdmissionSnapshot(isOpen: !closed && isWriteOpen, current: delivered.stamp,
                                   writable: delivered.writable)
        }

        var inputClosed = false
        var isDetaching = false
        var isEnded = false
        var isRestoring = false
        var isHistoryOnly = false

        var isWriteOpen: Bool {
            !inputClosed && !isDetaching && !isEnded && !isRestoring && !isHistoryOnly
        }

        var allowsLocalResize: Bool {
            (!isDetaching && !isEnded && !isRestoring) && (!inputClosed || isHistoryOnly)
        }
    }

    private let lock: OSAllocatedUnfairLock<State>
    private let scope: TerminalSessionScope?

    init(startsInRestorePreparation: Bool = false, startsInHistoryOnly: Bool = false, scope: TerminalSessionScope? = nil) {
        self.scope = scope
        var initial = State()
        if startsInHistoryOnly {
            initial.isHistoryOnly = true
            initial.inputClosed = true
        } else if startsInRestorePreparation {
            initial.isRestoring = true
        }
        self.lock = OSAllocatedUnfairLock(initialState: initial)
    }

    var isInputClosed: Bool {
        lock.withLock { !$0.isWriteOpen }
    }

    var isHistoryOnly: Bool {
        lock.withLock { $0.isHistoryOnly }
    }

    var allowsLocalResize: Bool {
        lock.withLock { $0.allowsLocalResize }
    }

    /// Per-event atomic side-effect check (B4): must be checked before EACH individual
    /// `.bell`, `.send`, `.clipboardCopy`, `.notification`, and remote `.sizeChanged`.
    var canEmitLiveSideEffect: Bool {
        scope?.isLive != false && lock.withLock { !$0.isDetaching && !$0.isEnded && !$0.isRestoring && !$0.isHistoryOnly }
    }

    func currentAdmissionSnapshot(queueClosed: Bool = false) -> WriteAdmissionSnapshot {
        let live = scope?.isLive != false
        return lock.withLock { $0.snapshot(closed: queueClosed || !live) }
    }

    func onAdmissionChanged(_ handler: @escaping @Sendable () -> Void) {
        lock.withLock { $0.admissionChanged = handler }
    }

    // Queue operations take the gate lock. Notify only after unlocking, and let
    // the writer re-read the current snapshot even if notifications overlap.
    private func update<Result: Sendable>(_ change: @Sendable (inout State) -> Result) -> Result {
        let (result, notify) = lock.withLock { state in
            let previous = state.snapshot()
            let result = change(&state)
            return (result, previous == state.snapshot() ? nil : state.admissionChanged)
        }
        notify?()
        return result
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
