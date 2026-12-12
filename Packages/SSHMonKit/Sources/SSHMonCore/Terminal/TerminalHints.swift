// Source: TerminalApprovalRegistry.sync(session:) consumes the result of the
// macOS TerminalScreenActivityProbe adapter. Registry entries and focus stay in the App.
import Foundation

public struct TerminalApprovalHint: Sendable, Equatable {
    public let summary: String
    public init(summary: String) { self.summary = summary }
}

public struct ApprovalHint: TerminalSessionPlugin {
    public var stateKey: WritableKeyPath<TerminalSessionState, TerminalApprovalHint?> { \.approvalHint }
    public var screenProbeInterval: Duration? { .milliseconds(250) }
    private var probe = HintProbe<TerminalApprovalHint>()

    public init() {}

    public mutating func handle(
        _ signal: TerminalSignal, screen: any TerminalScreenReader, now: ContinuousClock.Instant
    ) -> TerminalApprovalHint?? {
        probe.update(signal) {
            let snapshot = ActivityDetector.snapshot(screen)
            guard case .aiWaitingApproval(let summary) = TerminalScreenActivityProbe.analyze(snapshot)?.activity
            else { return nil }
            return TerminalApprovalHint(summary: summary)
        }
    }
}

// Sources: WorkbenchQuotaCoordinator.containsQuotaHint and LocalPTYSession.attachRunningProcess.
// A token match is only a hint. Exhaustion and reset times belong to the quota parser.
public struct TerminalQuotaHint: Sendable, Equatable {
    public let text: String
    public init(text: String) { self.text = text }
}

public struct QuotaHint: TerminalSessionPlugin {
    public var stateKey: WritableKeyPath<TerminalSessionState, TerminalQuotaHint?> { \.quotaHint }
    public var screenProbeInterval: Duration? { .milliseconds(250) }
    private var probe = HintProbe<TerminalQuotaHint>()
    private static let hintTokens = [
        "limit", "quota", "usage", "429", "resets", "reset ", "left", "remaining", "used", "exhausted", "retry"
    ]

    public init() {}

    static func containsQuotaHint(_ text: String) -> Bool {
        let lower = text.lowercased()
        return hintTokens.contains(where: lower.contains)
    }

    public mutating func handle(
        _ signal: TerminalSignal, screen: any TerminalScreenReader, now: ContinuousClock.Instant
    ) -> TerminalQuotaHint?? {
        probe.update(signal) {
            guard let line = screen.visibleLines.last(where: Self.containsQuotaHint) else { return nil }
            return TerminalQuotaHint(text: line)
        }
    }
}

private struct HintProbe<Value: Equatable & Sendable>: Sendable {
    private var previous: Value?
    private var gate = TerminalProbeGate()

    mutating func update(_ signal: TerminalSignal, read: () -> Value?) -> Value?? {
        gate.observe(signal)
        let next: Value?
        switch signal {
        case .link(.attached(resumed: false)), .link(.shellReplaced),
             .link(.daemonRestarting), .link(.reconnecting), .link(.ended):
            next = nil
        case .probeTick where gate.canRead:
            next = read()
        default:
            return nil
        }
        guard next != previous else { return nil }
        previous = next
        return .some(next)
    }
}
