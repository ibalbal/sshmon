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

/// Search query executed off-lock between parse slices (§3.1).
public struct TerminalSearchQuery: Sendable, Equatable {
    public var text: String
    public var caseSensitive: Bool
    public var isRegex: Bool

    public init(text: String, caseSensitive: Bool = false, isRegex: Bool = false) {
        self.text = text
        self.caseSensitive = caseSensitive
        self.isRegex = isRegex
    }
}

/// Search navigation direction (§13.3).
public enum TerminalSearchDirection: Sendable, Equatable {
    case previous
    case next
}

/// Terminal search / navigation result status (§13.3).
public enum TerminalSearchStatus: Sendable, Equatable {
    case ready
    case noMatches
    case cleared
    case invalidRegex
    case superseded
    case stale
}

/// Search result summary with monotonic generation, current index, hard hit ceiling (10,000), and status (§13.3).
public struct TerminalSearchSummary: Sendable, Equatable {
    public let generation: UInt64
    public let matchCount: Int
    public let currentIndex: Int?
    public let truncated: Bool
    public let status: TerminalSearchStatus

    public init(
        generation: UInt64,
        matchCount: Int,
        currentIndex: Int?,
        truncated: Bool,
        status: TerminalSearchStatus
    ) {
        self.generation = generation
        self.matchCount = matchCount
        self.currentIndex = currentIndex
        self.truncated = truncated
        self.status = status
    }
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

/// Platform-side effect callbacks dispatched by `TerminalSessionCore` (§3, revised Addendum 7, P2-03 handoff).
public struct TerminalSessionPlatformCallbacks: Sendable {
    public var clipboardCopy: (@Sendable (TerminalClipboardRequest) -> Void)?
    public var notification: (@Sendable (_ title: String, _ body: String) -> Void)?
    public var sizeChanged: (@Sendable (TerminalSize) -> Void)?
    public var inputFollowRequested: (@MainActor @Sendable () -> Void)?
    public var reconnectFailed: (@Sendable (AirTTYConnError) -> Void)?

    public init(
        clipboardCopy: (@Sendable (TerminalClipboardRequest) -> Void)? = nil,
        notification: (@Sendable (_ title: String, _ body: String) -> Void)? = nil,
        sizeChanged: (@Sendable (TerminalSize) -> Void)? = nil,
        reconnectFailed: (@Sendable (AirTTYConnError) -> Void)? = nil,
        inputFollowRequested: (@MainActor @Sendable () -> Void)? = nil
    ) {
        self.clipboardCopy = clipboardCopy
        self.notification = notification
        self.sizeChanged = sizeChanged
        self.inputFollowRequested = inputFollowRequested
        self.reconnectFailed = reconnectFailed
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

/// Host close-request verdict settled by `TerminalSessionCore.close()` (revised Addendum 5).
public enum TerminalCloseOutcome: Sendable, Equatable {
    /// Host confirmed process termination via `.ended(exitCode: .some, error: nil)`.
    case confirmedHostExit(exitCode: Int32)
    /// Host denied close via `.controlDenied(reason:, kind: .close)`; attachment remains alive.
    case denied(reason: String)
    /// Attachment ended without a confirmed host process exit (timeout, EOF, error, or detach).
    case attachmentEndedWithoutConfirmedExit(error: AirTTYConnError?)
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
