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
        let lines = screen.visibleLines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        return TerminalScreenActivityProbe.detectApprovalMatches(in: lines).map { cue in
            Match(text: cue.text, value: TerminalApprovalHint(summary: cue.summary))
        }
    }

    mutating func captureBaseline(_ screen: any TerminalScreenReader) {
        probe.captureBaseline(Self.matches(screen), isAlternate: screen.isAlternateScreen)
    }

    mutating func captureBaselines(normal: any TerminalScreenReader, alternate: any TerminalScreenReader) {
        probe.captureBaselines(normal: Self.matches(normal), alternate: Self.matches(alternate))
    }

    public mutating func handle(
        _ signal: TerminalSignal, screen: any TerminalScreenReader, now: ContinuousClock.Instant
    ) -> TerminalApprovalHint?? {
        probe.update(signal, isAlternate: screen.isAlternateScreen, canPresent: {
            TerminalScreenActivityProbe.analyze(ActivityDetector.snapshot(screen))?.activity.isWaitingApproval == true
        }) { Self.matches(screen) }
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
        probe.captureBaseline(Self.matches(screen), isAlternate: screen.isAlternateScreen)
    }

    mutating func captureBaselines(normal: any TerminalScreenReader, alternate: any TerminalScreenReader) {
        probe.captureBaselines(normal: Self.matches(normal), alternate: Self.matches(alternate))
    }

    public mutating func handle(
        _ signal: TerminalSignal, screen: any TerminalScreenReader, now: ContinuousClock.Instant
    ) -> TerminalQuotaHint?? {
        probe.update(signal, isAlternate: screen.isAlternateScreen) { Self.matches(screen) }
    }
}

/// Built-in localhost port hint tracker reusing `HintProbe`'s per-buffer multi-candidate baseline
/// and disappearance reset semantics independently of AI activity classification (§13.6.1).
struct LocalhostPortHint: TerminalSessionPlugin {
    var stateKey: WritableKeyPath<TerminalSessionState, Int?> { \.detectedLocalhostPort }
    var screenProbeInterval: Duration? { .milliseconds(250) }
    private var probe = HintProbe<Int>(preference: .last)

    private static func matches(_ screen: any TerminalScreenReader) -> [Match<Int>] {
        TerminalScreenActivityProbe.detectLocalhostPortMatches(in: screen.visibleLines).map { port in
            Match(text: String(port), value: port)
        }
    }

    mutating func captureBaselines(normal: any TerminalScreenReader, alternate: any TerminalScreenReader) {
        probe.captureBaselines(normal: Self.matches(normal), alternate: Self.matches(alternate))
    }

    mutating func handle(
        _ signal: TerminalSignal, screen: any TerminalScreenReader, now: ContinuousClock.Instant
    ) -> Int?? {
        probe.update(signal, isAlternate: screen.isAlternateScreen) { Self.matches(screen) }
    }
}

// A padding run is one separator regardless of width. Keep empty fields so
// a status in the next column retains its index when the menu column is blank.
func hintFields(_ text: String) -> [String] {
    text.split(separator: /[ ]{3,}/, omittingEmptySubsequences: false)
        .map { $0.trimmingCharacters(in: TerminalScreenActivityProbe.boxAndSpaceChars) }
}

// The generic value type separates approval, quota, and port identities. Baselines are retained
// independently per buffer (normal vs alternate) so visiting one buffer never clears the other's.
private struct Match<Value: Sendable>: Sendable {
    let fingerprint: String
    let value: Value

    init(text: String, value: Value) {
        self.fingerprint = text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        self.value = value
    }
}

private struct HintProbe<Value: Sendable>: Sendable {
    enum Preference: Sendable { case first, last }
    enum BufferIdentity: Sendable { case normal, alternate }

    private struct BufferBaselines: Sendable {
        var baseline: Set<String> = []
        var published: Set<String> = []
    }

    private let preference: Preference
    private var normal = BufferBaselines()
    private var alternate = BufferBaselines()
    private var presented: (buffer: BufferIdentity, fingerprint: String)?
    private var gate = TerminalProbeGate()

    init(preference: Preference) {
        self.preference = preference
    }

    mutating func captureBaseline(_ matches: [Match<Value>], isAlternate: Bool) {
        captureBaselines(normal: isAlternate ? [] : matches, alternate: isAlternate ? matches : [])
    }

    mutating func captureBaselines(normal normalMatches: [Match<Value>], alternate altMatches: [Match<Value>]) {
        normal = BufferBaselines(baseline: Set(normalMatches.map(\.fingerprint)), published: [])
        alternate = BufferBaselines(baseline: Set(altMatches.map(\.fingerprint)), published: [])
        presented = nil
    }

    mutating func update(
        _ signal: TerminalSignal,
        isAlternate: Bool,
        canPresent: () -> Bool = { true },
        read: () -> [Match<Value>]
    ) -> Value?? {
        gate.observe(signal)
        switch signal {
        case .link(.attached(resumed: false)), .link(.shellReplaced), .link(.ended):
            normal = BufferBaselines()
            alternate = BufferBaselines()
        case .link(.daemonRestarting), .link(.reconnecting):
            // Retain each buffer's visible baseline across an interrupted attachment.
            break
        case .probeTick where gate.canRead:
            let identity: BufferIdentity = isAlternate ? .alternate : .normal
            let matches = read()
            let visible = Set(matches.map(\.fingerprint))
            var state = isAlternate ? alternate : normal
            state.baseline.formIntersection(visible)
            state.published.formIntersection(visible)
            let fresh = visible.subtracting(state.baseline).subtracting(state.published)
            if fresh.isEmpty {
                if isAlternate { alternate = state } else { normal = state }
                if let presented, presented.buffer == identity, visible.contains(presented.fingerprint) {
                    return nil
                }
                guard presented != nil else { return nil }
                presented = nil
                return .some(nil)
            }
            guard canPresent() else {
                if isAlternate { alternate = state } else { normal = state }
                break
            }
            let choice = preference == .first
                ? matches.first { fresh.contains($0.fingerprint) }
                : matches.last { fresh.contains($0.fingerprint) }
            if let choice {
                // One presentation covers the whole matching widget (e.g. header + menu).
                state.published.formUnion(fresh)
                if isAlternate { alternate = state } else { normal = state }
                presented = (identity, choice.fingerprint)
                return .some(choice.value)
            }
            if isAlternate { alternate = state } else { normal = state }
            if let presented, presented.buffer == identity, visible.contains(presented.fingerprint) {
                return nil
            }
        default:
            return nil
        }
        guard presented != nil else { return nil }
        presented = nil
        return .some(nil)
    }
}
