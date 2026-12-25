import Foundation
import os

/// Per-subscriber O(1) bounded link-edge and fatal-error latch updated synchronously inside
/// `ConnectionEventStore` BEFORE lossy `.bufferingNewest(16)` state coalescing (P2-00 §2 Clause 9).
///
/// - Detects `.down -> .up` recovery edges (including same-epoch reconnects) at the event source.
/// - Ignores initial `.up`, duplicate `.up`, and ordinary `.up -> .up` status updates.
/// - Verifies the link is STILL `.up` upon consumption (dropping stale latches if `.up -> .down` occurred).
/// - Coalesces manual reconnect and automatic recovery into a single bounded slot (no double open).
/// - Latches `upgradeRequired` separately with highest priority; never overwritten by later compatible states.
final class AirTTYLinkEdgeLatch: Sendable {
    typealias Trigger = AirTTYAttachmentLinkEdges.Trigger
    typealias Outcome = AirTTYAttachmentLinkEdges.Outcome

    private struct State: Sendable {
        var observedLink: AirTTYDaemonLink
        var currentLink: AirTTYDaemonLink
        var latchedRecovery = false
        var pendingReconnect = false
        var latchedError: AirTTYConnError?
        var waiter: CheckedContinuation<Outcome?, Never>?
        var onProtocolError: (@Sendable (AirTTYConnError) -> Void)?
        var onCancel: (@Sendable () -> Void)?
        var onWaitEnter: (@Sendable () -> Void)?
        var cancelled = false
    }

    private let state: OSAllocatedUnfairLock<State>

    init(
        initialLink: AirTTYDaemonLink,
        initialError: AirTTYConnError?,
        onProtocolError: (@Sendable (AirTTYConnError) -> Void)?,
        onCancel: @escaping @Sendable () -> Void
    ) {
        self.state = OSAllocatedUnfairLock(initialState: State(
            observedLink: initialLink,
            currentLink: initialLink,
            latchedError: initialError,
            onProtocolError: onProtocolError,
            onCancel: onCancel
        ))
    }

    var latchedProtocolError: AirTTYConnError? {
        state.withLock { $0.latchedError }
    }

    func setOnWaitEnter(_ handler: (@Sendable () -> Void)?) {
        state.withLock { $0.onWaitEnter = handler }
    }

    func fireInitialProtocolErrorIfNeeded() {
        let initial: ((@Sendable (AirTTYConnError) -> Void), AirTTYConnError)? = state.withLock { current in
            guard !current.cancelled, let error = current.latchedError, let callback = current.onProtocolError else {
                return nil
            }
            current.onProtocolError = nil
            return (callback, error)
        }
        if let (callback, error) = initial {
            callback(error)
        }
    }

    func observe(link: AirTTYDaemonLink, protocolError: AirTTYConnError?) {
        let actions: (
            waiter: (CheckedContinuation<Outcome?, Never>, Outcome)?,
            errorCallback: ((@Sendable (AirTTYConnError) -> Void), AirTTYConnError)?
        ) = state.withLock { current in
            current.currentLink = link
            guard !current.cancelled else { return (nil, nil) }

            if let error = protocolError, current.latchedError == nil {
                current.latchedError = error
                current.latchedRecovery = false
                current.pendingReconnect = false
                let callback = current.onProtocolError
                current.onProtocolError = nil
                let waiter = current.waiter
                current.waiter = nil
                if waiter != nil {
                    current.cancelled = true
                }
                return (
                    waiter.map { ($0, .failure(error)) },
                    callback.map { ($0, error) }
                )
            }

            let previous = current.observedLink
            current.observedLink = link
            guard current.latchedError == nil else { return (nil, nil) }

            switch (previous, link) {
            case (.down, .up):
                if let waiter = current.waiter {
                    current.waiter = nil
                    current.latchedRecovery = false
                    let trigger: Trigger = current.pendingReconnect ? .reconnect : .linkReady
                    current.pendingReconnect = false
                    return ((waiter, .success(trigger)), nil)
                }
                current.latchedRecovery = true
                return (nil, nil)
            case (.up, .down):
                current.latchedRecovery = false
                return (nil, nil)
            case (.down, .down), (.up, .up):
                return (nil, nil)
            }
        }
        if let (waiter, outcome) = actions.waiter {
            waiter.resume(returning: outcome)
        }
        if let (callback, error) = actions.errorCallback {
            callback(error)
        }
    }

    func next() async -> Outcome? {
        if Task.isCancelled { return nil }
        enum FastResult { case value(Outcome?), wait }
        let fast: FastResult = state.withLock { current in
            if current.cancelled { return .value(nil) }
            if let error = current.latchedError {
                current.latchedRecovery = false
                current.pendingReconnect = false
                current.cancelled = true
                return .value(.failure(error))
            }
            if current.pendingReconnect {
                current.pendingReconnect = false
                current.latchedRecovery = false
                return .value(.success(.reconnect))
            }
            if current.latchedRecovery {
                current.latchedRecovery = false
                if case .up = current.currentLink {
                    return .value(.success(.linkReady))
                }
            }
            return .wait
        }
        if case .value(let outcome) = fast { return outcome }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let action: (immediate: (Bool, Outcome?), waitHook: (@Sendable () -> Void)?) = state.withLock { current in
                    if Task.isCancelled || current.cancelled { return ((true, nil), nil) }
                    if let error = current.latchedError {
                        current.latchedRecovery = false
                        current.pendingReconnect = false
                        current.cancelled = true
                        return ((true, .failure(error)), nil)
                    }
                    if current.pendingReconnect {
                        current.pendingReconnect = false
                        current.latchedRecovery = false
                        return ((true, .success(.reconnect)), nil)
                    }
                    if current.latchedRecovery {
                        current.latchedRecovery = false
                        if case .up = current.currentLink {
                            return ((true, .success(.linkReady)), nil)
                        }
                    }
                    current.waiter = continuation
                    return ((false, nil), current.onWaitEnter)
                }
                action.waitHook?()
                if action.immediate.0 { continuation.resume(returning: action.immediate.1) }
            }
        } onCancel: {
            let waiter: CheckedContinuation<Outcome?, Never>? = state.withLock { current in
                let active = current.waiter
                current.waiter = nil
                return active
            }
            waiter?.resume(returning: nil)
        }
    }

    func requestReconnect() {
        let resume: (CheckedContinuation<Outcome?, Never>, Outcome)? = state.withLock { current in
            guard !current.cancelled, current.latchedError == nil else { return nil }
            current.latchedRecovery = false
            if let waiter = current.waiter {
                current.waiter = nil
                current.pendingReconnect = false
                return (waiter, .success(.reconnect))
            }
            current.pendingReconnect = true
            return nil
        }
        resume?.0.resume(returning: resume?.1)
    }

    func cancel(notifyStore: Bool = true) {
        let cleanup: (
            waiter: CheckedContinuation<Outcome?, Never>?,
            onCancel: (@Sendable () -> Void)?
        ) = state.withLock { current in
            current.cancelled = true
            current.latchedRecovery = false
            current.pendingReconnect = false
            current.onProtocolError = nil
            let waiter = current.waiter
            current.waiter = nil
            let onCancel = current.onCancel
            current.onCancel = nil
            return (waiter, notifyStore ? onCancel : nil)
        }
        cleanup.waiter?.resume(returning: nil)
        cleanup.onCancel?()
    }
}

/// Observes daemon link transitions (`down -> up`), fatal protocol errors, and manual reconnect
/// requests across all attachment phases (`opening`, `attached`, `waiting`) via event-source latching
/// with strictly O(1) bounded coalescing storage (M1, B7, Clause 9).
final class AirTTYAttachmentLinkEdges: Sendable {
    enum Trigger: Sendable, Equatable {
        case linkReady
        case reconnect
    }

    typealias Outcome = Result<Trigger, AirTTYConnError>

    private let latch: AirTTYLinkEdgeLatch

    init(
        events: ConnectionEventStore,
        onProtocolError: (@Sendable (AirTTYConnError) -> Void)? = nil
    ) async {
        self.latch = await events.subscribeLinkEdges(onProtocolError: onProtocolError)
    }

    deinit {
        latch.cancel()
    }

    var latchedProtocolError: AirTTYConnError? { latch.latchedProtocolError }
    func setOnWaitEnter(_ handler: (@Sendable () -> Void)?) { latch.setOnWaitEnter(handler) }
    func next() async -> Outcome? { await latch.next() }
    func requestReconnect() { latch.requestReconnect() }
    func cancel() { latch.cancel() }
}

/// Tracks cross-handle monotonicity invariants for a single hosted PTY session (M6):
/// `replayFrom` and writable `shellGeneration` cannot regress when resuming the same `ptySessionID`;
/// historical `outputGeneration < writableGeneration` remains legal; new/replaced sessions reset baseline.
struct AirTTYAttachmentMonotonicTracker: Sendable {
    private var ptySessionID: String?
    private var minOffset: UInt64 = 0
    private var minWritableGeneration: UInt64 = 0

    func validateResume(
        handshake: any AirTTYPTYHandshake,
        attemptedResume: AirTTYPTYResume?
    ) throws {
        if let attemptedResume, handshake.replayFrom < attemptedResume.resumeOffset {
            throw AirTTYConnectionHTTP.protocolError("PTY replayFrom regressed below requested resume offset")
        }
        guard let ptySessionID, ptySessionID == handshake.ptySessionID else { return }
        guard handshake.replayFrom >= minOffset else {
            throw AirTTYConnectionHTTP.protocolError("PTY replayFrom regressed across handles")
        }
        guard handshake.shellGeneration >= minWritableGeneration else {
            throw AirTTYConnectionHTTP.protocolError("PTY writable shellGeneration regressed across handles")
        }
    }

    mutating func recordAttach(handshake: any AirTTYPTYHandshake, resumedSameSession: Bool) {
        guard let id = handshake.ptySessionID else {
            ptySessionID = nil
            minOffset = 0
            minWritableGeneration = 0
            return
        }
        if resumedSameSession, ptySessionID == id {
            minOffset = max(minOffset, handshake.replayFrom)
            minWritableGeneration = max(minWritableGeneration, handshake.shellGeneration)
        } else {
            ptySessionID = id
            minOffset = handshake.replayFrom
            minWritableGeneration = handshake.shellGeneration
        }
    }

    mutating func recordDelivered(_ event: AirTTYTerminalEvent) {
        guard ptySessionID != nil else { return }
        switch event {
        case .output(let output) where output.kind != .synthetic:
            minOffset = max(minOffset, output.offsets.upperBound)
        case .streamGap(let resumeAt):
            minOffset = max(minOffset, resumeAt)
        case .shellReplaced(let generation):
            minWritableGeneration = max(minWritableGeneration, generation)
        case .outputSize(_, _, let atOffset):
            minOffset = max(minOffset, atOffset)
        case .replayLegChanged:
            break
        default:
            break
        }
    }
}

/// Derives deduplicated `.reconnecting` / `.reconnected` events for a single attached handle
/// from `ConnectionEventStore.latestSession(sessionID)` (§2, 2b-1a).
struct AirTTYAttachmentSessionStateTracker: Sendable {
    private struct ReconnectKey: Equatable, Sendable {
        let attempt: Int
        let retryInSeconds: Double?
    }

    private var inReconnecting = false
    private var lastReconnecting: ReconnectKey?

    mutating func apply(_ snapshot: AirTTYSessionSnapshot?) -> AirTTYTerminalEvent? {
        guard let snapshot else { return nil }
        let state = snapshot.state
        switch state.phase {
        case .reconnecting:
            let attempt = state.attempt ?? 1
            let retry = state.retryInSeconds.map(Double.init)
            let key = ReconnectKey(attempt: attempt, retryInSeconds: retry)
            guard lastReconnecting != key else { return nil }
            lastReconnecting = key
            inReconnecting = true
            return .reconnecting(attempt: attempt, retryInSeconds: retry)
        case .connected:
            guard inReconnecting else { return nil }
            inReconnecting = false
            lastReconnecting = nil
            return .reconnected
        case .connecting, .failed, .closed:
            // Initial `.connecting` is not a disconnect, and `.reconnecting -> .connecting -> .connected`
            // keeps `inReconnecting` true until `.connected` arrives.
            return nil
        }
    }
}
