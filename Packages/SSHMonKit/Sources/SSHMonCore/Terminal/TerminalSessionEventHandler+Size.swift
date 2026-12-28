import Foundation
import SwiftTerm

struct TerminalSessionSnapshot: Sendable {
    let inputStamp: WriteAdmissionStamp
    let state: TerminalSessionState; let metrics: TerminalSessionMetrics
    let hostedPTYSessionID: String?
    let inputNoticeGen: UInt64; let restoreGapGen: UInt64; let shellReplacedNoticeGen: UInt64
    let restoreToken: CheckpointGrant?
    let restoreStartIntent: AirTTYTerminalOpenIntent?
}

enum TerminalSessionNoticeKind: Sendable { case inputNotice, restoreGap, shellReplacedNotice }
enum TerminalSessionSelectionComputeKind: Sendable { case word(row: Int, col: Int), line(row: Int) }
enum ParseEventOrigin: Sendable, Equatable { case remote(AirTTYTerminalOutput.Kind), remoteOutputSize, localResize, restore }

struct TerminalSessionDriverHooks: Sendable {
    let onSnapshot: @Sendable (TerminalSessionSnapshot, TerminalFeedbackBatch, (@MainActor @Sendable (Bool) -> Void)?) -> Void
    var onRevoked: (@MainActor @Sendable () -> Void)? = nil
    let onProtocolError: @Sendable (AirTTYConnError) -> Void
    let onSessionEnded: @MainActor @Sendable (Int32?, AirTTYConnError?) -> Void
}

/// Host-authoritative PTY size application, role-transition layout sync, and local resize intent routing.
/// Kept as a sibling extension so `TerminalSessionEventHandler.swift` stays strictly <= 500 lines.
extension TerminalSessionParserDriver {
    func handleOutputSizeEvent(cols: Int, rows: Int) {
        guard cols >= 2, cols <= TerminalEngineConfiguration.maxGridDimension,
              rows >= 1, rows <= TerminalEngineConfiguration.maxGridDimension else {
            triggerProtocolError("Invalid PTY outputSize dimensions \(cols)x\(rows)")
            return
        }
        let target = TerminalSize(cols: cols, rows: rows)
        guard target != currentParsedSize || state.gridSize != target else { return }

        stateGuard.resize(cols: target.cols, rows: target.rows)
        let applied = stateGuard.readContent {
            TerminalSize(cols: max(2, $0.cols), rows: max(1, $0.rows))
        }
        currentParsedSize = applied
        state.gridSize = applied
        state.scroll = stateGuard.scrollState

        let parseEvents = stateGuard.drainEvents()
        if !parseEvents.isEmpty {
            processParseEvents(parseEvents, origin: .remoteOutputSize, segmentShellGeneration: nil, consumedBytes: 0)
        }
        syncDec2026Timer()
        checkpointController.markDirty(isEnded: isEnded)
        if inputGate.canEmitLiveSideEffect {
            platformCallbacks.sizeChanged?(applied)
        }
        scheduleCoalescedPublish()
    }

    func handleControlChangedEvent(_ control: AirTTYPTYControlState) {
        let prevRole = previousConfirmedRole
        let nextRole: TerminalControlRole = (control.role == .controller) ? .controller : .observer
        let stateChanged = (
            state.controlState != control
            || state.controlState?.hasActiveController != control.hasActiveController
            || state.controlRole != nextRole
        )
        previousConfirmedRole = control.role
        state.controlState = control
        state.controlRole = nextRole
        if control.role == .controller {
            if prevRole == .observer {
                // Any promotion (claim_control or auto-promotion) converges via the single resize path:
                // host CommitSize is idempotent for identical sizes and updates Attachment's reconnect size.
                writer.requestControllerLayoutSync(force: true)
            } else if prevRole == nil, inputGate.hasUnsubmittedLocalLayout {
                // Initial attachment or reconnect confirmation after pre-attach / offline window resize.
                writer.requestControllerLayoutSync(force: false)
            }
        }
        if stateChanged {
            flushImmediately()
        }
    }

    /// Synchronously records a remote local-window layout intent on `inputGate` (immediately visible
    /// to subsequent `requestControl()`) and wakes `writer` without touching the remote grid.
    func recordRemoteLocalLayoutResize(_ target: TerminalSize) {
        if inputGate.recordLocalLayoutResizeIntent(target) {
            writer.notifyLocalLayoutChanged()
        }
    }
}
