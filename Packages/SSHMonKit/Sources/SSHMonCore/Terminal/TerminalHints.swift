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
    private var probe = HintProbe<TerminalApprovalHint>(preference: .first)

    public init() {}

    private static func matches(_ screen: any TerminalScreenReader) -> [Match<TerminalApprovalHint>] {
        let snapshot = ActivityDetector.snapshot(screen)
        guard case .aiWaitingApproval = TerminalScreenActivityProbe.analyze(snapshot)?.activity
        else { return [] }
        return TerminalScreenActivityProbe.detectApprovalMatches(in: snapshot.bottomLines).map { cue in
            let cueField = hintFields(cue.text).first {
                !TerminalScreenActivityProbe.detectApprovalMatches(in: [$0]).isEmpty
            } ?? cue.text
            return Match(text: cueField, value: TerminalApprovalHint(summary: cue.summary))
        }
    }

    mutating func captureBaseline(_ screen: any TerminalScreenReader) {
        probe.captureBaseline(Self.matches(screen))
    }

    public mutating func handle(
        _ signal: TerminalSignal, screen: any TerminalScreenReader, now: ContinuousClock.Instant
    ) -> TerminalApprovalHint?? {
        probe.update(signal) { Self.matches(screen) }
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
    private var probe = HintProbe<TerminalQuotaHint>(preference: .last)
    private static let hintTokens = [
        "limit", "quota", "usage", "429", "resets", "reset ", "left", "remaining", "used", "exhausted", "retry"
    ]

    public init() {}

    static func containsQuotaHint(_ text: String) -> Bool {
        let lower = text.lowercased()
        return hintTokens.contains(where: lower.contains)
    }

    private static func matches(_ screen: any TerminalScreenReader) -> [Match<TerminalQuotaHint>] {
        screen.visibleLines.flatMap { line -> [Match<TerminalQuotaHint>] in
            guard containsQuotaHint(line) else { return [] }
            let fields = hintFields(line).filter(containsQuotaHint)
            let sources = fields.isEmpty ? [line] : fields
            return sources.map { Match(text: $0, value: TerminalQuotaHint(text: line)) }
        }
    }

    mutating func captureBaseline(_ screen: any TerminalScreenReader) {
        probe.captureBaseline(Self.matches(screen))
    }

    public mutating func handle(
        _ signal: TerminalSignal, screen: any TerminalScreenReader, now: ContinuousClock.Instant
    ) -> TerminalQuotaHint?? {
        probe.update(signal) { Self.matches(screen) }
    }
}

// Rows may also contain an unrelated status column after a run of padding cells.
// Keep the original display text, but fingerprint only the field containing the cue.
private func hintFields(_ text: String) -> [String] {
    text.components(separatedBy: "   ")
        .map { $0.trimmingCharacters(in: TerminalScreenActivityProbe.boxAndSpaceChars) }
        .filter { !$0.isEmpty }
}

// The generic value type separates approval and quota identities. Keep only the
// current screen's fingerprints, so removing a cue re-arms it on the next probe.
private struct Match<Value: Sendable>: Sendable {
    let fingerprint: String
    let value: Value

    init(text: String, value: Value) {
        let field = hintFields(text).first ?? text
        self.fingerprint = field.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        self.value = value
    }
}

private struct HintProbe<Value: Sendable>: Sendable {
    enum Preference: Sendable { case first, last }
    private let preference: Preference
    private var visible: Set<String> = []
    private var presented: String?
    private var gate = TerminalProbeGate()

    init(preference: Preference) {
        self.preference = preference
    }

    mutating func captureBaseline(_ matches: [Match<Value>]) {
        visible = Set(matches.map(\.fingerprint))
        presented = nil
    }

    mutating func update(_ signal: TerminalSignal, read: () -> [Match<Value>]) -> Value?? {
        gate.observe(signal)
        switch signal {
        case .link(.attached(resumed: false)), .link(.shellReplaced), .link(.ended):
            visible.removeAll()
        case .link(.daemonRestarting), .link(.reconnecting):
            // Retain the visible set across an interrupted attachment.
            break
        case .probeTick where gate.canRead:
            let matches = read()
            let fresh = preference == .first
                ? matches.first { !visible.contains($0.fingerprint) }
                : matches.last { !visible.contains($0.fingerprint) }
            visible = Set(matches.map(\.fingerprint))
            if let fresh {
                presented = fresh.fingerprint
                return .some(fresh.value)
            }
            if let presented, visible.contains(presented) { return nil }
        default:
            return nil
        }
        guard presented != nil else { return nil }
        presented = nil
        return .some(nil)
    }
}
