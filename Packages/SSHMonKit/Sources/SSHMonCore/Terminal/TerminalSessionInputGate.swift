import Foundation
import os

/// Snapshot of the five attachment/generation/revocation epochs stamped onto every user write
/// and automatic terminal reply at admission time (B1, Structural #4).
struct WriteAdmissionStamp: Sendable, Equatable {
    let handleID: String?
    let attachEpoch: UInt64
    let sessionID: String?
    let writableGeneration: UInt64?
    let generationEpoch: UInt64
    let revocationEpoch: UInt64
}

/// Verified automatic-reply admission carrying the exact session identifier and stamp
/// that must still match `delivered` when `transport.writeImmediately` executes.
struct ReplyAdmission: Sendable, Equatable {
    let sessionID: String
    let stamp: WriteAdmissionStamp
}

/// Lock-free value snapshot used by `TerminalSessionTransportWriter` to purge stale queued
/// writes without nesting `inputGate` and `writer` locks.
struct WriteAdmissionSnapshot: Sendable, Equatable {
    let isOpen: Bool
    let delivered: WriteAdmissionStamp

    func allows(_ stamp: WriteAdmissionStamp) -> Bool {
        isOpen && delivered == stamp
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
        var delivered = WriteAdmissionStamp(
            handleID: nil,
            attachEpoch: 0,
            sessionID: nil,
            writableGeneration: nil,
            generationEpoch: 0,
            revocationEpoch: 0
        )
        var parsed = WriteAdmissionStamp(
            handleID: nil,
            attachEpoch: 0,
            sessionID: nil,
            writableGeneration: nil,
            generationEpoch: 0,
            revocationEpoch: 0
        )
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

    func currentAdmissionSnapshot() -> WriteAdmissionSnapshot {
        lock.withLock { state in
            WriteAdmissionSnapshot(isOpen: state.isWriteOpen, delivered: state.delivered)
        }
    }

    func token(for stamp: WriteAdmissionStamp) -> TerminalWriteToken {
        TerminalWriteToken(handleID: stamp.handleID, generation: stamp.writableGeneration) {
            self.isValid(stamp)
        }
    }

    func isValid(_ stamp: WriteAdmissionStamp) -> Bool {
        scope?.isLive != false && lock.withLock { state in
            state.isWriteOpen && state.delivered == stamp
        }
    }

    /// Updates `delivered` epochs synchronously in `runEventReader` before coalescer admission.
    /// Returns `true` when epochs or closure changed and pending writer commands should be purged.
    @discardableResult
    func observeDeliveredEvent(_ event: AirTTYTerminalEvent) -> Bool {
        lock.withLock { state in
            switch event {
            case .attached(let info):
                state.delivered = WriteAdmissionStamp(
                    handleID: info.writeHandleID,
                    attachEpoch: state.delivered.attachEpoch &+ 1,
                    sessionID: info.sessionID,
                    writableGeneration: info.shellGeneration,
                    generationEpoch: state.delivered.generationEpoch &+ 1,
                    revocationEpoch: state.delivered.revocationEpoch &+ 1
                )
                return true
            case .shellReplaced(let generation):
                state.delivered = WriteAdmissionStamp(
                    handleID: state.delivered.handleID,
                    attachEpoch: state.delivered.attachEpoch,
                    sessionID: state.delivered.sessionID,
                    writableGeneration: generation,
                    generationEpoch: state.delivered.generationEpoch &+ 1,
                    revocationEpoch: state.delivered.revocationEpoch
                )
                return true
            case .controlChanged(let control):
                guard !control.canWrite else { return false }
                state.delivered = WriteAdmissionStamp(
                    handleID: state.delivered.handleID,
                    attachEpoch: state.delivered.attachEpoch,
                    sessionID: state.delivered.sessionID,
                    writableGeneration: state.delivered.writableGeneration,
                    generationEpoch: state.delivered.generationEpoch,
                    revocationEpoch: state.delivered.revocationEpoch &+ 1
                )
                return true
            case .daemonRestarting:
                guard state.delivered.sessionID != nil else { return false }
                state.delivered = WriteAdmissionStamp(
                    handleID: state.delivered.handleID,
                    attachEpoch: state.delivered.attachEpoch,
                    sessionID: nil,
                    writableGeneration: state.delivered.writableGeneration,
                    generationEpoch: state.delivered.generationEpoch,
                    revocationEpoch: state.delivered.revocationEpoch
                )
                return true
            case .ended:
                state.inputClosed = true
                state.delivered = WriteAdmissionStamp(
                    handleID: state.delivered.handleID,
                    attachEpoch: state.delivered.attachEpoch &+ 1,
                    sessionID: nil,
                    writableGeneration: state.delivered.writableGeneration,
                    generationEpoch: state.delivered.generationEpoch,
                    revocationEpoch: state.delivered.revocationEpoch
                )
                return true
            case .output, .streamGap, .replayEnded, .routeChanged, .controlDenied,
                 .reconnecting, .reconnected, .input, .reconnectFailed:
                return false
            }
        }
    }

    /// Advances `parsed` epochs on `parserQueue` when the corresponding barrier applies.
    func observeParsedEvent(_ event: AirTTYTerminalEvent) {
        lock.withLock { state in
            switch event {
            case .attached(let info):
                state.parsed = WriteAdmissionStamp(
                    handleID: info.writeHandleID,
                    attachEpoch: state.parsed.attachEpoch &+ 1,
                    sessionID: info.sessionID,
                    writableGeneration: info.shellGeneration,
                    generationEpoch: state.parsed.generationEpoch &+ 1,
                    revocationEpoch: state.parsed.revocationEpoch &+ 1
                )
            case .shellReplaced(let generation):
                state.parsed = WriteAdmissionStamp(
                    handleID: state.parsed.handleID,
                    attachEpoch: state.parsed.attachEpoch,
                    sessionID: state.parsed.sessionID,
                    writableGeneration: generation,
                    generationEpoch: state.parsed.generationEpoch &+ 1,
                    revocationEpoch: state.parsed.revocationEpoch
                )
            case .controlChanged(let control):
                guard !control.canWrite else { return }
                state.parsed = WriteAdmissionStamp(
                    handleID: state.parsed.handleID,
                    attachEpoch: state.parsed.attachEpoch,
                    sessionID: state.parsed.sessionID,
                    writableGeneration: state.parsed.writableGeneration,
                    generationEpoch: state.parsed.generationEpoch,
                    revocationEpoch: state.parsed.revocationEpoch &+ 1
                )
            case .daemonRestarting:
                state.parsed = WriteAdmissionStamp(
                    handleID: state.parsed.handleID,
                    attachEpoch: state.parsed.attachEpoch,
                    sessionID: nil,
                    writableGeneration: state.parsed.writableGeneration,
                    generationEpoch: state.parsed.generationEpoch,
                    revocationEpoch: state.parsed.revocationEpoch
                )
            case .ended:
                state.isEnded = true
                state.inputClosed = true
                state.parsed = WriteAdmissionStamp(
                    handleID: state.parsed.handleID,
                    attachEpoch: state.parsed.attachEpoch &+ 1,
                    sessionID: nil,
                    writableGeneration: state.parsed.writableGeneration,
                    generationEpoch: state.parsed.generationEpoch,
                    revocationEpoch: state.parsed.revocationEpoch
                )
            case .output, .streamGap, .replayEnded, .routeChanged, .controlDenied,
                 .reconnecting, .reconnected, .input, .reconnectFailed:
                break
            }
        }
    }

    /// Captures a write admission stamp synchronously at user submission time on `@MainActor`.
    /// Rejects immediately if input is closed or a newer attachment/generation/revocation
    /// event has already been delivered ahead of what the user's parser has rendered.
    func captureUserSubmissionStamp() -> WriteAdmissionStamp? {
        lock.withLock { state in
            guard state.isWriteOpen, state.parsed == state.delivered else { return nil }
            return state.delivered
        }
    }

    /// Captures a write admission stamp on `parserQueue` for an automatic terminal reply (`.send`)
    /// produced while parsing a live segment with `segmentShellGeneration`.
    func captureAutomaticReplyStamp(segmentShellGeneration: UInt64) -> ReplyAdmission? {
        lock.withLock { state in
            guard state.isWriteOpen,
                  let sid = state.parsed.sessionID,
                  state.delivered.sessionID == sid,
                  state.delivered.attachEpoch == state.parsed.attachEpoch,
                  state.delivered.generationEpoch == state.parsed.generationEpoch,
                  state.delivered.revocationEpoch == state.parsed.revocationEpoch,
                  state.delivered.writableGeneration == segmentShellGeneration,
                  state.parsed.writableGeneration == segmentShellGeneration
            else {
                return nil
            }
            return ReplyAdmission(sessionID: sid, stamp: state.delivered)
        }
    }

    func beginRestorePreparation() {
        lock.withLock { state in
            state.isRestoring = true
        }
    }

    func finishRestorePreparation() {
        lock.withLock { state in
            state.isRestoring = false
        }
    }

    func enterHistoryOnlyMode() {
        lock.withLock { state in
            state.isRestoring = false
            state.isHistoryOnly = true
            state.inputClosed = true
        }
    }

    /// A delivered end fences writes immediately. Side effects follow the parser barrier
    /// unless the user has explicitly detached.
    func beginDetaching() -> Bool {
        lock.withLock { state in
            guard !state.isEnded, !state.isDetaching else { return false }
            state.inputClosed = true
            state.isDetaching = true
            return true
        }
    }

    func markEnded() {
        lock.withLock { state in
            state.inputClosed = true
            state.isEnded = true
        }
    }

    func closeWithoutStart() {
        lock.withLock { state in
            state.inputClosed = true
            state.isDetaching = true
            state.isEnded = true
        }
    }

    func shutdownOnDeinit() {
        lock.withLock { state in
            state.inputClosed = true
            state.isEnded = true
        }
    }
}
