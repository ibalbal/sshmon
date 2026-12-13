import Foundation

public protocol TerminalSessionPlugin: Sendable {
    associatedtype Output: Sendable & Equatable
    var stateKey: WritableKeyPath<TerminalSessionState, Output> { get }
    /// Outer nil means no update. For an optional field, .some(nil) clears the field.
    mutating func handle(
        _ signal: TerminalSignal, screen: any TerminalScreenReader, now: ContinuousClock.Instant
    ) -> Output?
    var screenProbeInterval: Duration? { get }
}

/// Plugin-owned fields from §3. The session adds transport, scroll and bell state in P2-02b.
public struct TerminalSessionState: Sendable, Equatable {
    public var title = ""
    public var workingDirectory: String?
    public var activity: TerminalActivity = .unstarted
    public var approvalHint: TerminalApprovalHint?
    public var quotaHint: TerminalQuotaHint?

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
