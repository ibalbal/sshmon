import Foundation
import SwiftTerm

public protocol TerminalSessionPlugin: Sendable {
    associatedtype Output: Sendable & Equatable
    var stateKey: WritableKeyPath<TerminalSessionState, Output> { get }
    /// Outer nil means no update. For an optional field, .some(nil) clears the field.
    mutating func handle(
        _ signal: TerminalSignal, screen: any TerminalScreenReader, now: ContinuousClock.Instant
    ) -> Output?
    var screenProbeInterval: Duration? { get }
}

/// Observable cross-platform session state (§3, §13.8, §13.9, revised Addendum 1/3/4/5/7).
public struct TerminalSessionState: Sendable, Equatable {
    public enum Link: Sendable, Equatable {
        case restored(checkpointDate: Date)
        case connecting
        case attached(AirTTYTerminalAttachedInfo)
        case reconnecting(attempt: Int, retryIn: Double?)
        case daemonRestarting
        case ended(exitCode: Int32?, error: AirTTYConnError?)
    }

    public var link: Link = .connecting
    public var restoreGap: Bool = false
    public var shellReplacedNotice: Bool = false
    public var title: String = ""
    public var workingDirectory: String? = nil
    public var activity: TerminalActivity = .unstarted
    public var approvalHint: TerminalApprovalHint? = nil
    public var quotaHint: TerminalQuotaHint? = nil
    public var bellCount: UInt64 = 0
    public var scroll: TerminalScrollState = TerminalRenderFrame().scroll
    /// Authoritative remote/hosted terminal grid dimensions (single owner: host `.outputSize`).
    public var gridSize: TerminalSize = TerminalSize(cols: 80, rows: 24)
    public var pendingInputBytes: Int = 0
    /// Fail-closed default: unconfirmed role must never be treated as `.controller`.
    public var controlRole: TerminalControlRole = .observer
    public var controlState: AirTTYPTYControlState? = nil
    public var writeMode: String? { controlState?.writeMode }
    public var controllerDeviceName: String? { controlState?.controllerDeviceName }
    public var canWrite: Bool {
        guard !isHistoryOnly, controlState?.canWrite == true else { return false }
        switch link {
        case .attached, .reconnecting: return true
        default: return false
        }
    }
    /// True resize permission distinguishing confirmed controller, shared writer, and non-resizable states
    /// (`mesh/ptyhost/attach_input.go:124-132`). Live-attached only (reconnecting/history-only cannot resize).
    public var resizePermission: TerminalResizePermission {
        guard !isHistoryOnly, case .attached = link, let control = controlState else {
            return .none
        }
        if control.role == .controller {
            return .controller
        }
        if control.writeMode == "shared" {
            return .sharedWriter
        }
        return .none
    }
    public var canResize: Bool { resizePermission.canResize }
    /// Immutable Core-owned facts consumed synchronously by stateless `ViewportFit.resolve(...)`.
    public var viewportFitFacts: ViewportFitFacts {
        let attached: Bool
        if !isHistoryOnly, case .attached = link {
            attached = true
        } else {
            attached = false
        }
        return ViewportFitFacts(
            isLiveAttached: attached,
            authoritativeGrid: gridSize,
            controlRole: controlRole,
            resizePermission: resizePermission
        )
    }
    public var inputNotice: TerminalInputNotice? = nil
    public var checkpoint: TerminalCheckpointStatus = TerminalCheckpointStatus()
    public var isHistoryOnly: Bool = false
    public var modes: TerminalModeSnapshot = TerminalModeSnapshot()
    public var semanticRevision: UInt64 = 0
    public var detectedLocalhostPort: Int? = nil

    public init() {}
}

// From SSHTerminalSessionTypes.swift (TabActivityState and OSCTitleActivityHint).
public enum TerminalActivity: Sendable, Equatable {
    case unstarted, connecting, idlePrompt, runningCommand, waitingApproval, interactiveIdle, interactiveTUI, abnormal
}

enum OSCTitleActivityHint: Sendable, Equatable {
    case none, idle, busy
}

public enum TerminalSessionPlugins {
    public static var standard: [any TerminalSessionPlugin] {
        [ActivityDetector(), TitleResolver(), DirectoryTracker(), ApprovalHint(), QuotaHint()]
    }
}

/// DEC 2026 hides incomplete frames. After a shell change the last complete frame
/// still belongs to the old shell until the parser delivers fresh output.
struct TerminalProbeGate: Sendable {
    private var synchronized = false
    private var disconnected = false
    private var awaitingOutput = false
    var canRead: Bool { !synchronized && !disconnected && !awaitingOutput }

    mutating func observe(_ signal: TerminalSignal) {
        switch signal {
        case .synchronizedOutput(let active):
            synchronized = active
        case .link(.reconnecting), .link(.daemonRestarting), .link(.ended):
            disconnected = true
        case .link(.attached(resumed: true)), .link(.reconnected):
            disconnected = false
        case .link(.attached(resumed: false)):
            awaitingOutput = disconnected
            disconnected = false
            synchronized = false
        case .link(.shellReplaced):
            awaitingOutput = true
            disconnected = false
            synchronized = false
        case .outputBatch(let count) where count > 0:
            awaitingOutput = false
        default:
            break
        }
    }
}
