import Foundation

public enum AlertMetric: String, Codable, CaseIterable, Sendable { case cpu, memory, disk }
public enum AlertEventKind: String, Codable, Sendable { case triggered, recovered }

public struct AlertRule: Codable, Equatable, Sendable {
    public var metric: AlertMetric
    public var threshold: Double
    public var recoveryThreshold: Double
    public var consecutiveSamples: Int
    public var cooldown: TimeInterval
    public var maximumSampleAge: TimeInterval

    public init(metric: AlertMetric, threshold: Double = 90, recoveryThreshold: Double? = nil,
                consecutiveSamples: Int = 3, cooldown: TimeInterval = 300, maximumSampleAge: TimeInterval = 10) {
        self.metric = metric; self.threshold = threshold
        self.recoveryThreshold = recoveryThreshold ?? max(0, threshold - 5)
        self.consecutiveSamples = consecutiveSamples; self.cooldown = cooldown; self.maximumSampleAge = maximumSampleAge
    }
    var isValid: Bool {
        threshold.isFinite && (0...100).contains(threshold) && recoveryThreshold.isFinite &&
        (0...threshold).contains(recoveryThreshold) && (1...10_000).contains(consecutiveSamples) &&
        cooldown.isFinite && cooldown >= 0 && maximumSampleAge.isFinite && maximumSampleAge > 0
    }
}

public struct AlertEvent: Equatable, Sendable {
    public var hostID: UUID
    public var metric: AlertMetric
    public var kind: AlertEventKind
    public var value: Double
    public var sampledAt: Date
}

/// Pure state machine. A caller delivers events only after notification consent.
public struct AlertEvaluator: Sendable {
    public var rules: [AlertRule]
    private var states: [Key: State] = [:]
    private struct Key: Hashable, Sendable { var hostID: UUID; var metric: AlertMetric }
    private struct State: Sendable {
        var sessionID: UUID?
        var lastSample: Date?
        var lastEvent: Date?
        var above = 0
        var below = 0
        var active = false
    }

    public init(rules: [AlertRule] = [AlertRule(metric: .cpu), AlertRule(metric: .memory)]) { self.rules = rules }

    public mutating func evaluate(_ sample: BasicHistorySample, now: Date = Date()) -> [AlertEvent] {
        guard sample.isValid, now.timeIntervalSince1970.isFinite else { return [] }
        var events: [AlertEvent] = []
        for rule in rules where rule.isValid {
            let key = Key(hostID: sample.hostID, metric: rule.metric)
            var state = states[key] ?? State(sessionID: sample.sessionID)
            if state.sessionID != sample.sessionID { state = State(sessionID: sample.sessionID, lastEvent: state.lastEvent) }
            let age = now.timeIntervalSince(sample.sampledAt)
            if age < -5 {
                // A rejected future input must not move lastSample forward and
                // suppress legitimate samples until that erroneous date.
                state.above = 0; state.below = 0; states[key] = state; continue
            }
            // Duplicate and late samples never extend a streak or repeat events.
            guard state.lastSample.map({ sample.sampledAt > $0 }) ?? true else { continue }
            let value: Double?
            switch rule.metric {
            case .cpu: value = sample.cpuPercent
            case .memory: value = sample.memoryPercent
            case .disk: value = sample.volumePercent
            }
            let continuous = state.lastSample.map { sample.sampledAt.timeIntervalSince($0) <= rule.maximumSampleAge } ?? true
            if !continuous { state.above = 0; state.below = 0 }
            state.lastSample = sample.sampledAt
            guard age >= -5, age <= rule.maximumSampleAge, let value else {
                state.above = 0; state.below = 0; states[key] = state; continue
            }
            if !state.active {
                state.above = value >= rule.threshold ? min(rule.consecutiveSamples, state.above + 1) : 0
                if state.above >= rule.consecutiveSamples {
                    let cooled = state.lastEvent.map { now.timeIntervalSince($0) >= rule.cooldown } ?? true
                    if cooled {
                        events.append(AlertEvent(hostID: sample.hostID, metric: rule.metric, kind: .triggered, value: value, sampledAt: sample.sampledAt))
                        state.lastEvent = now; state.active = true; state.above = 0
                    }
                }
            } else {
                state.below = value <= rule.recoveryThreshold ? min(rule.consecutiveSamples, state.below + 1) : 0
                if state.below >= rule.consecutiveSamples {
                    events.append(AlertEvent(hostID: sample.hostID, metric: rule.metric, kind: .recovered, value: value, sampledAt: sample.sampledAt))
                    state.active = false; state.below = 0; state.above = 0
                }
            }
            states[key] = state
        }
        return events
    }

    public mutating func disconnect(hostID: UUID) {
        for key in states.keys where key.hostID == hostID {
            states[key] = State(sessionID: nil, lastEvent: states[key]?.lastEvent)
        }
    }
}
