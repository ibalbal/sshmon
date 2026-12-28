import Foundation
import os

enum InitialCreatorControlAdmission: Equatable, Sendable {
    case eligible(version: UInt64, admission: TerminalControlAdmission)
    case waiting(version: UInt64)
    case ineligible
}

private struct InputCursor: Sendable, Equatable {
    struct ControlStateKey: Sendable, Equatable {
        let admission: TerminalControlAdmission
        let handleID: String?
        let ptySessionID: String?
        let replacedSession: Bool
        let accessScope: AirTTYAttachAccessScope?
        let writable: Bool
        let hasActiveController: Bool
        let permissionEpoch: UInt64
    }

    var stamp = WriteAdmissionStamp()
    var ptySessionID: String?
    var replacedSession = false
    var accessScope: AirTTYAttachAccessScope?
    var role: AirTTYPTYControlState.Role?
    var writable = false
    var hasActiveController = false
    var arbitrationEpoch: UInt64 = 0
    var controlDeniedSeq: UInt64 = 0
    var otherControllerObservedSeq: UInt64 = 0
    /// Irreversible per-core fact: true once ANY `.controlChanged` event arrived on the raw stream.
    var hasReceivedInitialControlState = false

    /// Authoritative control-state projection shared by `controlAdmission` and
    /// `initialCreatorControlAdmission` (excludes `stamp.inReplay` and `controlDeniedSeq`).
    var controlStateKey: ControlStateKey? {
        guard stamp.online, let role, let sessionID = stamp.sessionID,
              let generation = stamp.writableGeneration else { return nil }
        let target = TerminalControlTarget(
            sessionID: sessionID, generation: generation,
            attachEpoch: stamp.attachEpoch, generationEpoch: stamp.generationEpoch,
            connectionEpoch: stamp.connectionEpoch, replayLeg: stamp.replayLeg
        )
        return ControlStateKey(
            admission: TerminalControlAdmission(target: target, role: role, arbitrationEpoch: arbitrationEpoch),
            handleID: stamp.handleID, ptySessionID: ptySessionID, replacedSession: replacedSession,
            accessScope: accessScope, writable: writable, hasActiveController: hasActiveController,
            permissionEpoch: stamp.permissionEpoch
        )
    }

    mutating func advance(_ event: AirTTYTerminalEvent) {
        switch event {
        case .attached(let info):
            stamp.attachEpoch &+= 1
            stamp.handleID = info.writeHandleID
            stamp.sessionID = info.sessionID
            ptySessionID = info.ptySessionID
            replacedSession = info.replacedSession
            accessScope = info.accessScope
            stamp.writableGeneration = info.shellGeneration
            stamp.online = true
            stamp.inReplay = info.replayUntil > info.replayFrom
            stamp.replayLeg = 0
            writable = false
            hasActiveController = false
            role = nil
            arbitrationEpoch = 0
            otherControllerObservedSeq = 0
        case .replayLegChanged(let leg, let inReplay):
            stamp.replayLeg = leg
            stamp.inReplay = inReplay
        case .replayEnded:
            stamp.inReplay = false
        case .shellReplaced(let generation):
            stamp.writableGeneration = generation
            stamp.generationEpoch &+= 1
        case .controlChanged(let control):
            if let connectionEpoch = control.arbitrationEpoch {
                arbitrationEpoch = connectionEpoch
            } else if role != control.role {
                arbitrationEpoch &+= 1
            }
            role = control.role
            hasActiveController = control.hasActiveController
            hasReceivedInitialControlState = true
            if control.role == .observer && control.hasActiveController {
                otherControllerObservedSeq &+= 1
            }
            // A grant must not authorize input from an earlier read-only frame.
            if writable != control.canWrite { stamp.permissionEpoch &+= 1 }
            writable = control.canWrite
        case .controlDenied:
            controlDeniedSeq &+= 1
        case .reconnecting, .daemonRestarting:
            // The original handle still owns Q40 until replacement or end.
            if stamp.online { stamp.connectionEpoch &+= 1 }
            stamp.online = false
        case .reconnected:
            stamp.online = true
        case .ended:
            stamp.sessionID = nil
            ptySessionID = nil
            replacedSession = false
            accessScope = nil
            role = nil
            writable = false
            hasActiveController = false
            stamp.online = false
            stamp.inReplay = false
        case .output, .outputSize, .streamGap, .routeChanged, .input, .reconnectFailed:
            break
        }
    }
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
        /// Single owner of the local view's desired layout size and monotonic revision.
        var latestLocalLayoutSize: TerminalSize
        var localLayoutRevision: UInt64 = 0
        var lastSubmittedResizeRevision: UInt64 = 0

        func snapshot(closed: Bool = false) -> WriteAdmissionSnapshot {
            WriteAdmissionSnapshot(
                isOpen: !closed && isWriteOpen,
                current: delivered.stamp,
                writable: delivered.writable,
                role: delivered.role,
                arbitrationEpoch: delivered.arbitrationEpoch
            )
        }

        var inputClosed = false
        var isDetaching = false
        var isEnded = false
        var isRevoked = false
        var isRestoring = false
        var isHistoryOnly = false
        var admissionVersion: UInt64 = 0
        var admissionWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
        var cancelledWaiterIDs: Set<UUID> = []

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
        initialLocalLayoutSize: TerminalSize = TerminalSize(cols: 80, rows: 24),
        startsInRestorePreparation: Bool = false,
        startsInHistoryOnly: Bool = false,
        awaitingRestorePublish: Bool = false,
        scope: TerminalSessionScope? = nil
    ) {
        self.scope = scope
        var initial = State(
            configuration: TerminalSessionConfigurationQueue(awaitingRestorePublish: awaitingRestorePublish),
            latestLocalLayoutSize: initialLocalLayoutSize
        )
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

    var isInputClosed: Bool { lock.withLock { !$0.isWriteOpen } }
    var isHistoryOnly: Bool { lock.withLock { $0.isHistoryOnly } }
    var isTerminated: Bool { scope?.isLive == false || lock.withLock { $0.isTerminated } }
    var allowsLocalResize: Bool { lock.withLock { $0.allowsLocalResize } }
    var canEmitLiveSideEffect: Bool { scope?.isLive != false && lock.withLock { !$0.isTerminated && !$0.isRestoring && !$0.isHistoryOnly } }
    func currentAdmissionSnapshot(queueClosed: Bool = false) -> WriteAdmissionSnapshot {
        let live = scope?.isLive != false
        return lock.withLock { $0.snapshot(closed: queueClosed || !live) }
    }
    var latestLocalLayoutSize: TerminalSize { lock.withLock { $0.latestLocalLayoutSize } }
    var hasUnsubmittedLocalLayout: Bool { lock.withLock { $0.localLayoutRevision != $0.lastSubmittedResizeRevision } }
    var deliveredArbitrationSnapshot: DeliveredArbitrationSnapshot {
        lock.withLock {
            .init(role: $0.delivered.role, hasActiveController: $0.delivered.hasActiveController,
                  controlDeniedSeq: $0.delivered.controlDeniedSeq, otherControllerObservedSeq: $0.delivered.otherControllerObservedSeq)
        }
    }
    var hasObservedDeliveredControlState: Bool { lock.withLock { $0.delivered.hasReceivedInitialControlState } }

    func recordLocalLayoutResizeIntent(_ size: TerminalSize) -> Bool {
        guard scope?.isLive != false else { markRevoked(); return false }
        return lock.withLock { state in
            guard !state.isTerminated, !state.isHistoryOnly, state.latestLocalLayoutSize != size else { return false }
            state.latestLocalLayoutSize = size; state.localLayoutRevision &+= 1; return true
        }
    }

    func markResizeSubmitted(revision: UInt64) {
        lock.withLock { if revision > $0.lastSubmittedResizeRevision { $0.lastSubmittedResizeRevision = revision } }
    }

    func resizeAdmissionState() -> ResizeAdmissionState {
        let live = scope?.isLive != false
        return lock.withLock { state in
            ResizeAdmissionState(
                isTerminated: state.isTerminated || !live,
                isHistoryOnly: state.isHistoryOnly,
                parsed: state.parsed.stamp,
                parsedRole: state.parsed.role,
                parsedArbitrationEpoch: state.parsed.arbitrationEpoch,
                deliveredAttachEpoch: state.delivered.stamp.attachEpoch,
                deliveredWritable: state.delivered.writable,
                deliveredRole: state.delivered.role,
                deliveredArbitrationEpoch: state.delivered.arbitrationEpoch,
                deliveredPermissionEpoch: state.delivered.stamp.permissionEpoch,
                latestLocalLayoutSize: state.latestLocalLayoutSize,
                localLayoutRevision: state.localLayoutRevision,
                lastSubmittedResizeRevision: state.lastSubmittedResizeRevision,
                deliveredSnapshot: state.snapshot(closed: !live)
            )
        }
    }

    func onAdmissionChanged(_ handler: @escaping @Sendable () -> Void) { lock.withLock { $0.onAdmissionChanged = handler } }

    // Queue operations take the gate lock. Notify and settle continuations only after
    // unlocking, and let the writer re-read the current snapshot even if notifications overlap.
    private func update<Result: Sendable>(_ change: @Sendable (inout State) -> Result) -> Result {
        let (result, observer, droppedConfig, waiters) = lock.withLock {
            state -> (Result, (@Sendable () -> Void)?, CheckedContinuation<TerminalConfigurationResult, Never>?, [CheckedContinuation<Void, Never>]) in
            let previous = state.snapshot()
            let previousDelivered = state.delivered
            let previousParsed = state.parsed
            let wasTerminated = state.isTerminated
            let result = change(&state)
            let terminatedNow = !wasTerminated && state.isTerminated
            let dropped = terminatedNow ? state.configuration.close() : nil
            let parsedControlChanged = previousParsed.role != state.parsed.role
                || previousParsed.arbitrationEpoch != state.parsed.arbitrationEpoch
            let stateChanged = previous != state.snapshot()
                || previousDelivered != state.delivered
                || previousParsed != state.parsed
                || terminatedNow
            let notify = (previous != state.snapshot() || previousParsed.stamp != state.parsed.stamp || parsedControlChanged || terminatedNow)
                ? state.onAdmissionChanged
                : nil
            let readyWaiters: [CheckedContinuation<Void, Never>]
            if stateChanged {
                state.admissionVersion &+= 1
                readyWaiters = Array(state.admissionWaiters.values)
                state.admissionWaiters.removeAll(keepingCapacity: false)
            } else {
                readyWaiters = []
            }
            return (result, notify, dropped, readyWaiters)
        }
        droppedConfig?.resume(returning: .closed)
        for waiter in waiters { waiter.resume() }
        observer?()
        return result
    }

    @discardableResult
    func submitConfiguration(
        _ configuration: TerminalEngineConfiguration,
        continuation: CheckedContinuation<TerminalConfigurationResult, Never>,
        schedule: () -> Void
    ) -> Bool {
        if scope?.isLive == false {
            markRevoked()
            continuation.resume(returning: .closed)
            return false
        }
        let (action, layoutChanged) = lock.withLock { state -> (TerminalSessionConfigurationQueue.SubmitAction, Bool) in
            let action = state.configuration.submit(configuration, continuation: continuation, isClosed: state.isTerminated)
            var changed = false
            if case .queued = action, !state.isHistoryOnly {
                let requested = TerminalSize(cols: configuration.layout.columns, rows: configuration.layout.rows)
                if state.latestLocalLayoutSize != requested {
                    state.latestLocalLayoutSize = requested
                    state.localLayoutRevision &+= 1
                    changed = true
                }
            }
            return (action, changed)
        }
        switch action {
        case .settleNow(let result):
            continuation.resume(returning: result)
        case .queued(let replaced, let shouldSchedule):
            replaced?.resume(returning: .superseded)
            if shouldSchedule { schedule() }
        }
        return layoutChanged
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
        let requiredControllerEpoch: UInt64?
        if case .resize(let epoch) = admission.kind {
            requiredControllerEpoch = epoch
        } else {
            requiredControllerEpoch = nil
        }
        return TerminalWriteToken(
            handleID: admission.stamp.handleID,
            generation: admission.generation,
            replayLeg: admission.stamp.replayLeg,
            requiredControllerArbitrationEpoch: requiredControllerEpoch
        ) {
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

    /// Single authoritative gate check for one-shot initial control claim:
    /// eligible strictly during the initial non-replaced owner attachment with zero reconnects
    /// (`connectionEpoch == 0`), zero shell replacements (`generationEpoch == 0`), and strict
    /// non-empty `expectedPTYSessionID` equality; when `requireUncontrolled`, also rejects when
    /// another active controller already holds the PTY.
    func initialCreatorControlAdmission(
        expectedPTYSessionID: String,
        requireUncontrolled: Bool = false,
        requireParsed: Bool = true
    ) -> InitialCreatorControlAdmission {
        guard scope?.isLive != false, !expectedPTYSessionID.isEmpty else { return .ineligible }
        return lock.withLock { state in
            guard state.isWriteOpen, !state.isTerminated, !state.isRestoring, !state.isHistoryOnly else {
                return .ineligible
            }
            let version = state.admissionVersion
            let cursor = state.delivered
            let stamp = cursor.stamp
            if stamp.attachEpoch > 1 || stamp.connectionEpoch > 0 || stamp.generationEpoch > 0 || cursor.replacedSession {
                return .ineligible
            }
            if stamp.attachEpoch == 1,
               cursor.ptySessionID != expectedPTYSessionID || cursor.accessScope == .guest {
                return .ineligible
            }
            if stamp.attachEpoch == 1, requireUncontrolled,
               cursor.role == .observer,
               (cursor.hasActiveController || cursor.otherControllerObservedSeq > 0) {
                return .ineligible
            }
            guard stamp.attachEpoch == 1,
                  let key = cursor.controlStateKey,
                  (!requireParsed || key == state.parsed.controlStateKey) else {
                return .waiting(version: version)
            }
            return .eligible(version: version, admission: key.admission)
        }
    }

    func controlAdmission(requireParsed: Bool = true) -> TerminalControlAdmission? {
        guard scope?.isLive != false else { return nil }
        return lock.withLock { state in
            guard state.isWriteOpen,
                  let key = state.delivered.controlStateKey,
                  (!requireParsed || key == state.parsed.controlStateKey) else {
                return nil
            }
            return key.admission
        }
    }

    var currentAdmissionVersion: UInt64 { lock.withLock { $0.admissionVersion } }

    /// Single-lock cancellation-safe wait until `admissionVersion` advances past `version` or the
    /// session terminates. Never hangs even if cancellation races before continuation registration.
    func waitUntilAdmissionVersionChanges(from version: UInt64) async {
        let waiterID = UUID()
        defer { lock.withLock { _ = $0.cancelledWaiterIDs.remove(waiterID) } }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resumeImmediately = lock.withLock { state -> Bool in
                    if state.cancelledWaiterIDs.remove(waiterID) != nil
                        || Task.isCancelled
                        || scope?.isLive == false
                        || state.isTerminated
                        || state.isRestoring
                        || state.isHistoryOnly
                        || state.admissionVersion != version {
                        return true
                    }
                    state.admissionWaiters[waiterID] = continuation
                    return false
                }
                if resumeImmediately { continuation.resume() }
            }
        } onCancel: {
            let cont = lock.withLock { state -> CheckedContinuation<Void, Never>? in
                if let existing = state.admissionWaiters.removeValue(forKey: waiterID) {
                    return existing
                }
                state.cancelledWaiterIDs.insert(waiterID)
                return nil
            }
            cont?.resume()
        }
    }

    func beginRestorePreparation() { update { $0.isRestoring = true } }
    func finishRestorePreparation() { update { $0.isRestoring = false } }
    func enterHistoryOnlyMode() { update { $0.isRestoring = false; $0.isHistoryOnly = true; $0.inputClosed = true } }
    func beginDetaching() -> Bool {
        update { state in
            guard !state.isEnded, !state.isDetaching else { return false }
            state.inputClosed = true; state.isDetaching = true; return true
        }
    }
    func markEnded() { update { $0.inputClosed = true; $0.isEnded = true } }
    func markRevoked() { update { $0.inputClosed = true; $0.isRevoked = true } }
    func closeWithoutStart() { update { $0.inputClosed = true; $0.isDetaching = true; $0.isEnded = true } }
    func shutdownOnDeinit() { update { $0.inputClosed = true; $0.isEnded = true } }
}
