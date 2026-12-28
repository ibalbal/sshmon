import Foundation
import os
import SwiftTerm

/// Control arbitration role exposed on `TerminalSessionState` (§3, Addendum 1).
public enum TerminalControlRole: Sendable, Equatable {
    case controller
    case observer
}

/// One-shot input feedback notice surfaced to platform UI (§3, Addendum 4/5).
public enum TerminalInputNotice: Sendable, Equatable {
    case discarded(bytes: Int)
    case denied(reason: String)
    case queueFull(bytes: Int)
}

public enum TerminalControlRequestResult: Sendable, Equatable {
    case alreadyController
    case submitted
    case unavailable
    case superseded
    case failed(AirTTYConnError)
}

public enum TerminalInput: Sendable, Equatable {
    case key(TerminalKeyEvent)
    case mouse(TerminalMouseEvent)
    case focus(Bool)
    case text(String)
    case bytes(Data)
}

/// Viewport selection requests handled by `TerminalSessionCore.select(_:)` (§3.1).
public enum TerminalSelectionRequest: Sendable, Equatable {
    case clear
    case range(TerminalSelectionRange)
    case word(row: Int, col: Int)
    case line(row: Int)
    case all
}

public typealias TerminalTextRange = TerminalSelectionRange

/// Live OSC 52 clipboard write request delivered to platform UI according to `TerminalOSC52Policy`.
public struct TerminalClipboardRequest: Sendable, Equatable {
    public let data: Data
    public let requiresConfirmation: Bool

    public init(data: Data, requiresConfirmation: Bool) {
        self.data = data
        self.requiresConfirmation = requiresConfirmation
    }
}

/// Point-in-time snapshot of parser-owned interaction modes (§13.6.1).
/// Actual input encoding and paste admission always re-read live modes on `parserQueue`.
public struct TerminalModeSnapshot: Sendable, Equatable {
    public let alternateScreen: Bool
    public let bracketedPasteMode: Bool
    public let mouseReportingEnabled: Bool
    public let mouseButtonMotionEnabled: Bool
    public let mouseAnyMotionEnabled: Bool
    public let cursorHidden: Bool
    public let synchronizedOutput: Bool

    public init(
        alternateScreen: Bool = false,
        bracketedPasteMode: Bool = false,
        mouseReportingEnabled: Bool = false,
        mouseButtonMotionEnabled: Bool = false,
        mouseAnyMotionEnabled: Bool = false,
        cursorHidden: Bool = false,
        synchronizedOutput: Bool = false
    ) {
        self.alternateScreen = alternateScreen
        self.bracketedPasteMode = bracketedPasteMode
        self.mouseReportingEnabled = mouseReportingEnabled
        self.mouseButtonMotionEnabled = mouseButtonMotionEnabled
        self.mouseAnyMotionEnabled = mouseAnyMotionEnabled
        self.cursorHidden = cursorHidden
        self.synchronizedOutput = synchronizedOutput
    }
}

/// Atomic point-in-time snapshot of OSC 133 semantic command blocks and buffer coordinates (§13.6.1).
public struct TerminalSemanticSnapshot: Sendable, Equatable {
    public let sessionID: UUID
    public let revision: UInt64
    public let bufferGeneration: UInt64
    public let reflowGeneration: UInt64
    public let historyTrimBaseline: Int
    public let blocks: [SemanticCommandBlock]

    public init(
        sessionID: UUID,
        revision: UInt64,
        bufferGeneration: UInt64,
        reflowGeneration: UInt64,
        historyTrimBaseline: Int,
        blocks: [SemanticCommandBlock]
    ) {
        self.sessionID = sessionID
        self.revision = revision
        self.bufferGeneration = bufferGeneration
        self.reflowGeneration = reflowGeneration
        self.historyTrimBaseline = historyTrimBaseline
        self.blocks = blocks
    }
}

/// Errors thrown by `TerminalSessionCore.commandOutput(blockID:revision:includeCommand:)` (§13.6.1).
public enum TerminalSemanticReadError: Error, Sendable, Equatable {
    case stale
    case unavailable
    case notFound
}

/// Process-wide strictly monotonic sequence stamp assigned at `TerminalCommandCompletion` creation time
/// so invalidation fences (`clearMemory`, disable/re-enable, teardown) order events deterministically
/// across `parserQueue` → `@MainActor` handoffs without clocks or sleep.
public enum TerminalCompletionSequence {
    private static let counter = OSAllocatedUnfairLock<UInt64>(initialState: 0)

    /// Allocates the next strictly positive event sequence (`1, 2, 3, ...`).
    public static func next() -> UInt64 {
        counter.withLock { state in
            state &+= 1
            return state
        }
    }

    /// Captures the current high-water fence: only events with `emissionSequence > fence` were emitted after this call.
    public static func captureFence() -> UInt64 {
        counter.withLock { $0 }
    }
}

/// Live first-completion event delivered in parse order when an OSC 133 command enters `.finished` (§13.6.1).
public struct TerminalCommandCompletion: Sendable, Equatable {
    public let sessionID: UUID
    /// Immutable `TerminalSessionCore.instanceID` of the Core that produced this completion on `parserQueue`.
    public let coreInstanceID: UUID
    public let blockID: UInt64
    public let revision: UInt64
    public let command: String?
    public let exitCode: Int?
    /// `ptyEditMutationGeneration` frozen on `parserQueue` at the moment `133;C` (`.commandExecuted`) ran (`nil` on implicit/unstarted blocks).
    public let frozenEditGeneration: UInt64?
    /// Monotonic sequence stamp captured at the exact moment this completion event was created.
    public let emissionSequence: UInt64

    public init(
        sessionID: UUID,
        coreInstanceID: UUID,
        blockID: UInt64,
        revision: UInt64,
        command: String?,
        exitCode: Int?,
        frozenEditGeneration: UInt64? = nil
    ) {
        self.sessionID = sessionID
        self.coreInstanceID = coreInstanceID
        self.blockID = blockID
        self.revision = revision
        self.command = command
        self.exitCode = exitCode
        self.frozenEditGeneration = frozenEditGeneration
        self.emissionSequence = TerminalCompletionSequence.next()
    }
}

/// Platform-side effect callbacks dispatched by `TerminalSessionCore` (§3, §13.6.1, §13.7, P2-03 handoff).
public struct TerminalSessionPlatformCallbacks: Sendable {
    public var clipboardCopy: (@Sendable (TerminalClipboardRequest) -> Void)?
    public var notification: (@Sendable (_ title: String, _ body: String) -> Void)?
    public var sizeChanged: (@Sendable (TerminalSize) -> Void)?
    public var inputFollowRequested: (@MainActor @Sendable () -> Void)?
    public var hasFractionalScrollOffset: (@MainActor @Sendable () -> Bool)?
    public var reconnectFailed: (@Sendable (AirTTYConnError) -> Void)?
    public var commandFinished: (@Sendable (TerminalCommandCompletion) -> Void)?

    public init(
        clipboardCopy: (@Sendable (TerminalClipboardRequest) -> Void)? = nil,
        notification: (@Sendable (_ title: String, _ body: String) -> Void)? = nil,
        sizeChanged: (@Sendable (TerminalSize) -> Void)? = nil,
        reconnectFailed: (@Sendable (AirTTYConnError) -> Void)? = nil,
        inputFollowRequested: (@MainActor @Sendable () -> Void)? = nil,
        hasFractionalScrollOffset: (@MainActor @Sendable () -> Bool)? = nil,
        commandFinished: (@Sendable (TerminalCommandCompletion) -> Void)? = nil
    ) {
        self.clipboardCopy = clipboardCopy
        self.notification = notification
        self.sizeChanged = sizeChanged
        self.inputFollowRequested = inputFollowRequested
        self.hasFractionalScrollOffset = hasFractionalScrollOffset
        self.reconnectFailed = reconnectFailed
        self.commandFinished = commandFinished
    }
}

/// Read-only progress snapshot reflecting bytes actually consumed by `TerminalStateGuard.feed(_:budget:)`.
/// `writableShellGeneration` (from `attached` / `shellReplaced`) and `parsedShellGeneration` (from the
/// last parsed real `.live`/`.replay` output segment; `nil` on a new PTY until real output arrives) are
/// tracked independently (revised Addendum 3).
public struct TerminalSessionMetrics: Sendable, Equatable {
    public let parsedOffset: UInt64
    public let totalParsedBytes: UInt64
    public let writableShellGeneration: UInt64?
    public let parsedShellGeneration: UInt64?

    public init(
        parsedOffset: UInt64 = 0,
        totalParsedBytes: UInt64 = 0,
        writableShellGeneration: UInt64? = nil,
        parsedShellGeneration: UInt64? = nil
    ) {
        self.parsedOffset = parsedOffset
        self.totalParsedBytes = totalParsedBytes
        self.writableShellGeneration = writableShellGeneration
        self.parsedShellGeneration = parsedShellGeneration
    }
}

/// Immutable identity of a specific live terminal attachment and shell generation.
/// Available to both controllers and observers so destructive confirmations bind to the
/// attachment displayed when confirmation opened rather than whatever is live at click time.
public struct TerminalAttachmentIdentity: Sendable, Equatable {
    public let sessionID: UUID
    public let attachmentID: String
    public let generation: UInt64

    // Keep an issued identity bound even across same-name, same-generation reattachments.
    let stamp: AttachmentIdentityStamp
}

/// Close-request outcome returned by `TerminalSessionCore.close(expecting:)` (revised Addendum 5, P2-0506-confirm-target).
public enum TerminalCloseOutcome: Sendable, Equatable {
    /// Host confirmed process termination via `.ended(exitCode: .some, error: nil)`.
    case confirmedHostExit(exitCode: Int32)
    /// Host denied close via `.controlDenied(reason:, kind: .close)`; attachment remains alive.
    case denied(reason: String)
    /// Attachment ended without a confirmed host process exit (timeout, EOF, error, or detach).
    case attachmentEndedWithoutConfirmedExit(error: AirTTYConnError?)
    /// Current attachment or shell generation no longer matches `expecting`; no close frame was sent
    /// and `lastCloseOutcome` is unchanged.
    case targetChanged
}

/// One unconsumed aggregate per feedback kind. Sequence identifies its latest occurrence.
/// Byte counts are totals. Denials and reconnect failures carry the most recent reason.
public struct TerminalSessionFeedbackEvent: Sendable, Equatable, Identifiable {
    public enum Kind: Sendable, Equatable {
        case inputNotice(TerminalInputNotice)
        case restoreGap
        case shellReplaced
        case reconnectFailed(AirTTYConnError)
        case closeOutcome(TerminalCloseOutcome)
    }

    public let sequence: UInt64
    public let kind: Kind
    public let count: UInt64
    public var id: UInt64 { sequence }

    public init(sequence: UInt64, kind: Kind) {
        self.init(sequence: sequence, kind: kind, count: 1)
    }

    init(sequence: UInt64, kind: Kind, count: UInt64) {
        self.count = count
        self.sequence = sequence
        self.kind = kind
    }
}

/// Internal restored checkpoint offset/generation seed supplied at initialization.
/// Part ii populates this when cold-restoring a checkpoint without exposing public checkpoint APIs in Part i.
struct TerminalSessionRestoredBaseline: Sendable, Equatable {
    let ptySessionID: String?
    let streamOffset: UInt64
    let shellGeneration: UInt64?
}

// MARK: - Internal One-Shot Scheduling Abstraction (Zero Polling / Zero Sleep Tests)

protocol TerminalSessionTimerToken: AnyObject, Sendable {
    func cancel()
}

protocol TerminalSessionScheduling: Sendable {
    var now: ContinuousClock.Instant { get }
    func scheduleOneShot(
        on queue: DispatchQueue,
        after delay: Duration,
        handler: @escaping @Sendable () -> Void
    ) -> any TerminalSessionTimerToken
}

final class SystemTerminalSessionScheduler: TerminalSessionScheduling {
    static let shared = SystemTerminalSessionScheduler()

    private final class DispatchTimerToken: TerminalSessionTimerToken {
        private let lock = OSAllocatedUnfairLock<DispatchSourceTimer?>(initialState: nil)

        init(timer: DispatchSourceTimer) {
            lock.withLock { $0 = timer }
        }

        func cancel() {
            let timer = lock.withLock { current -> DispatchSourceTimer? in
                let existing = current
                current = nil
                return existing
            }
            timer?.cancel()
        }

        deinit {
            cancel()
        }
    }

    var now: ContinuousClock.Instant { ContinuousClock.now }

    func scheduleOneShot(
        on queue: DispatchQueue,
        after delay: Duration,
        handler: @escaping @Sendable () -> Void
    ) -> any TerminalSessionTimerToken {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let token = DispatchTimerToken(timer: timer)
        let clamped = delay < .zero ? .zero : delay
        let components = clamped.components
        let secsNs = components.seconds.multipliedReportingOverflow(by: 1_000_000_000)
        let attosNs = components.attoseconds / 1_000_000_000
        let totalNs: Int64
        if secsNs.overflow {
            totalNs = Int64.max
        } else {
            let sum = secsNs.partialValue.addingReportingOverflow(attosNs)
            totalNs = sum.overflow ? Int64.max : max(0, sum.partialValue)
        }
        let deadline: DispatchTime = totalNs <= 0
            ? .now()
            : .now() + .nanoseconds(Int(min(totalNs, Int64(Int.max))))
        timer.schedule(deadline: deadline, leeway: .milliseconds(1))
        timer.setEventHandler { [weak token] in
            token?.cancel()
            handler()
        }
        timer.resume()
        return token
    }
}
