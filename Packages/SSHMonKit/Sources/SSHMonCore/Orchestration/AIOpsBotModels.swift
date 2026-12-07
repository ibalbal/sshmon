import Foundation

/// Source event that triggers a read-only AIOps triage bot.
public enum AIOpsTriggerKind: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case cron = "cron"
    case webhookGitHub = "webhook_github"
    case webhookSentry = "webhook_sentry"
    case alert = "alert"
}

/// Outbound webhook notification format for redacted AIOps diagnostic summaries.
public enum AIOpsOutboundChannel: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case slack = "slack"
    case feishu = "feishu"
    case dingtalk = "dingtalk"
    case generic = "generic"
}

/// Configuration for a scheduled, webhook, or alert-driven read-only AIOps bot.
/// Auto-trigger defaults strictly to `false`; tool rounds and duration are hard-capped.
public struct AIOpsBotConfig: Identifiable, Codable, Equatable, Hashable, Sendable {
    public static let defaultTriageCooldownSec: Int = 1_800
    public static let defaultDailyBudget: Int = 10
    public static let maxToolRoundsCap: Int = 8
    public static let maxDurationSecCap: Int = 90

    public var id: String
    public var name: String
    public var enabled: Bool
    public var autoTriggerEnabled: Bool
    public var triggerKind: AIOpsTriggerKind
    public var cronExpression: String?
    public var outboundChannel: AIOpsOutboundChannel
    public var triageCooldownSec: Int
    public var dailyBudget: Int
    public var maxToolRounds: Int
    public var maxDurationSec: Int
    public var soulSummary: String
    public var memoryEntriesCount: Int

    public init(
        id: String,
        name: String,
        enabled: Bool = true,
        autoTriggerEnabled: Bool = false,
        triggerKind: AIOpsTriggerKind = .alert,
        cronExpression: String? = nil,
        outboundChannel: AIOpsOutboundChannel = .generic,
        triageCooldownSec: Int = AIOpsBotConfig.defaultTriageCooldownSec,
        dailyBudget: Int = AIOpsBotConfig.defaultDailyBudget,
        maxToolRounds: Int = AIOpsBotConfig.maxToolRoundsCap,
        maxDurationSec: Int = AIOpsBotConfig.maxDurationSecCap,
        soulSummary: String = "",
        memoryEntriesCount: Int = 0
    ) {
        self.id = id
        self.name = name
        self.enabled = enabled
        self.autoTriggerEnabled = autoTriggerEnabled
        self.triggerKind = triggerKind
        let trimmedCron = cronExpression?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.cronExpression = (trimmedCron?.isEmpty == false) ? trimmedCron : nil
        self.outboundChannel = outboundChannel
        self.triageCooldownSec = triageCooldownSec > 0 ? triageCooldownSec : Self.defaultTriageCooldownSec
        self.dailyBudget = dailyBudget > 0 ? dailyBudget : Self.defaultDailyBudget
        self.maxToolRounds = Self.clampToolRounds(maxToolRounds)
        self.maxDurationSec = Self.clampDurationSec(maxDurationSec)
        self.soulSummary = soulSummary
        self.memoryEntriesCount = max(0, memoryEntriesCount)
    }

    private static func clampToolRounds(_ value: Int) -> Int {
        guard value > 0 else { return maxToolRoundsCap }
        return min(maxToolRoundsCap, value)
    }

    private static func clampDurationSec(_ value: Int) -> Int {
        guard value > 0 else { return maxDurationSecCap }
        return min(maxDurationSecCap, value)
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, enabled, autoTriggerEnabled, triggerKind, cronExpression
        case outboundChannel, triageCooldownSec, dailyBudget, maxToolRounds
        case maxDurationSec, soulSummary, memoryEntriesCount
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        autoTriggerEnabled = try c.decodeIfPresent(Bool.self, forKey: .autoTriggerEnabled) ?? false
        triggerKind = try c.decodeIfPresent(AIOpsTriggerKind.self, forKey: .triggerKind) ?? .alert
        let rawCron = try c.decodeIfPresent(String.self, forKey: .cronExpression)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        cronExpression = (rawCron?.isEmpty == false) ? rawCron : nil
        outboundChannel = try c.decodeIfPresent(AIOpsOutboundChannel.self, forKey: .outboundChannel) ?? .generic
        let rawCooldown = try c.decodeIfPresent(Int.self, forKey: .triageCooldownSec) ?? Self.defaultTriageCooldownSec
        triageCooldownSec = rawCooldown > 0 ? rawCooldown : Self.defaultTriageCooldownSec
        let rawBudget = try c.decodeIfPresent(Int.self, forKey: .dailyBudget) ?? Self.defaultDailyBudget
        dailyBudget = rawBudget > 0 ? rawBudget : Self.defaultDailyBudget
        maxToolRounds = Self.clampToolRounds(
            try c.decodeIfPresent(Int.self, forKey: .maxToolRounds) ?? Self.maxToolRoundsCap
        )
        maxDurationSec = Self.clampDurationSec(
            try c.decodeIfPresent(Int.self, forKey: .maxDurationSec) ?? Self.maxDurationSecCap
        )
        soulSummary = try c.decodeIfPresent(String.self, forKey: .soulSummary) ?? ""
        memoryEntriesCount = max(0, try c.decodeIfPresent(Int.self, forKey: .memoryEntriesCount) ?? 0)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id); try c.encode(name, forKey: .name)
        try c.encode(enabled, forKey: .enabled); try c.encode(autoTriggerEnabled, forKey: .autoTriggerEnabled)
        try c.encode(triggerKind, forKey: .triggerKind)
        let cleanCron = cronExpression?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cleanCron, !cleanCron.isEmpty { try c.encode(cleanCron, forKey: .cronExpression) }
        try c.encode(outboundChannel, forKey: .outboundChannel)
        try c.encode(triageCooldownSec > 0 ? triageCooldownSec : Self.defaultTriageCooldownSec, forKey: .triageCooldownSec)
        try c.encode(dailyBudget > 0 ? dailyBudget : Self.defaultDailyBudget, forKey: .dailyBudget)
        try c.encode(Self.clampToolRounds(maxToolRounds), forKey: .maxToolRounds)
        try c.encode(Self.clampDurationSec(maxDurationSec), forKey: .maxDurationSec)
        try c.encode(soulSummary, forKey: .soulSummary)
        try c.encode(max(0, memoryEntriesCount), forKey: .memoryEntriesCount)
    }
}

/// Proposed remediation command emitted by a read-only AIOps triage bot.
/// Execution is never automatic: `requiresEd25519Approval` is unconditionally forced to `true`.
public struct AIOpsFixSuggestion: Codable, Equatable, Hashable, Sendable {
    public var command: String
    public var riskLevel: CanonicalRiskLevel
    public let requiresEd25519Approval: Bool
    public var rationale: String
    public var executed: Bool

    public init(
        command: String,
        riskLevel: CanonicalRiskLevel = .high,
        rationale: String = "",
        executed: Bool = false
    ) {
        self.command = command
        self.riskLevel = riskLevel
        self.requiresEd25519Approval = true
        self.rationale = rationale
        self.executed = executed
    }

    private enum CodingKeys: String, CodingKey {
        case command, riskLevel, requiresEd25519Approval, rationale, executed
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        command = try c.decode(String.self, forKey: .command)
        let rawRisk = try c.decodeIfPresent(String.self, forKey: .riskLevel) ?? ""
        riskLevel = CanonicalRiskLevel(rawValue: rawRisk) ?? .high
        // Fail-closed: ignore any wire attempt to clear Ed25519 approval or mark executed.
        requiresEd25519Approval = true
        rationale = try c.decodeIfPresent(String.self, forKey: .rationale) ?? ""
        executed = false
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(command, forKey: .command)
        try c.encode(riskLevel, forKey: .riskLevel)
        try c.encode(true, forKey: .requiresEd25519Approval)
        try c.encode(rationale, forKey: .rationale)
        try c.encode(executed, forKey: .executed)
    }
}

/// Structured read-only triage report produced within `<= 90s` and `<= 8` tool rounds.
public struct AIOpsDiagnosticCard: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String
    public var incidentId: String
    public var nodeId: String
    public var metricKind: String
    public var summaryRedacted: String
    public var evidenceLogs: [String]
    public var suspectedRootCause: String
    public var confidence: Double
    public var suggestedFixCommands: [AIOpsFixSuggestion]
    public var createdAtUnixMs: Int64
    public var toolRoundsUsed: Int
    public var durationMs: Int64

    public init(
        id: String,
        incidentId: String,
        nodeId: String,
        metricKind: String,
        summaryRedacted: String,
        evidenceLogs: [String] = [],
        suspectedRootCause: String = "",
        confidence: Double,
        suggestedFixCommands: [AIOpsFixSuggestion] = [],
        createdAtUnixMs: Int64,
        toolRoundsUsed: Int = 0,
        durationMs: Int64 = 0
    ) {
        self.id = id
        self.incidentId = incidentId
        self.nodeId = nodeId
        self.metricKind = metricKind
        self.summaryRedacted = summaryRedacted
        self.evidenceLogs = evidenceLogs
        self.suspectedRootCause = suspectedRootCause
        self.confidence = Self.clampConfidence(confidence)
        self.suggestedFixCommands = suggestedFixCommands
        self.createdAtUnixMs = createdAtUnixMs
        self.toolRoundsUsed = min(AIOpsBotConfig.maxToolRoundsCap, max(0, toolRoundsUsed))
        self.durationMs = max(0, durationMs)
    }

    private static func clampConfidence(_ value: Double) -> Double {
        guard value.isFinite else { return value == .infinity ? 1.0 : 0.0 }
        return min(1.0, max(0.0, value))
    }

    private enum CodingKeys: String, CodingKey {
        case id, incidentId, nodeId, metricKind, summaryRedacted, evidenceLogs
        case suspectedRootCause, confidence, suggestedFixCommands, createdAtUnixMs
        case toolRoundsUsed, durationMs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        incidentId = try c.decodeIfPresent(String.self, forKey: .incidentId) ?? ""
        nodeId = try c.decodeIfPresent(String.self, forKey: .nodeId) ?? ""
        metricKind = try c.decodeIfPresent(String.self, forKey: .metricKind) ?? ""
        summaryRedacted = try c.decodeIfPresent(String.self, forKey: .summaryRedacted) ?? ""
        evidenceLogs = try c.decodeIfPresent([String].self, forKey: .evidenceLogs) ?? []
        suspectedRootCause = try c.decodeIfPresent(String.self, forKey: .suspectedRootCause) ?? ""
        confidence = Self.clampConfidence(try c.decodeIfPresent(Double.self, forKey: .confidence) ?? 0)
        suggestedFixCommands = try c.decodeIfPresent([AIOpsFixSuggestion].self, forKey: .suggestedFixCommands) ?? []
        createdAtUnixMs = try c.decodeIfPresent(Int64.self, forKey: .createdAtUnixMs) ?? 0
        toolRoundsUsed = min(
            AIOpsBotConfig.maxToolRoundsCap,
            max(0, try c.decodeIfPresent(Int.self, forKey: .toolRoundsUsed) ?? 0)
        )
        durationMs = max(0, try c.decodeIfPresent(Int64.self, forKey: .durationMs) ?? 0)
    }
}

/// Audit record for an AIOps triage trigger (including cooldown-deduplicated suppressions).
public struct AIOpsIncidentRecord: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String
    public var botId: String?
    public var nodeId: String
    public var metricKind: String
    public var incidentId: String?
    public var incidentKey: String
    public var triggerKind: AIOpsTriggerKind?
    public var manual: Bool
    public var deduplicated: Bool
    public var status: String
    public var summaryRedacted: String
    public var cardId: String?
    public var card: AIOpsDiagnosticCard?
    public var createdAtUnixMs: Int64

    public static func makeIncidentKey(nodeId: String, metricKind: String, incidentId: String?) -> String {
        "\(nodeId)|\(metricKind)|\(incidentId ?? "")"
    }

    public init(
        id: String, botId: String? = nil, nodeId: String, metricKind: String,
        incidentId: String? = nil, incidentKey: String? = nil, triggerKind: AIOpsTriggerKind? = nil,
        manual: Bool = false, deduplicated: Bool = false, status: String = "completed",
        summaryRedacted: String = "", cardId: String? = nil, card: AIOpsDiagnosticCard? = nil,
        createdAtUnixMs: Int64
    ) {
        self.id = id; self.botId = botId; self.nodeId = nodeId; self.metricKind = metricKind
        self.incidentId = incidentId
        self.incidentKey = incidentKey ?? Self.makeIncidentKey(
            nodeId: nodeId, metricKind: metricKind, incidentId: incidentId
        )
        self.triggerKind = triggerKind; self.manual = manual; self.deduplicated = deduplicated
        self.status = status; self.summaryRedacted = summaryRedacted
        self.cardId = cardId ?? card?.id; self.card = card; self.createdAtUnixMs = createdAtUnixMs
    }

    private enum CodingKeys: String, CodingKey {
        case id, botId, nodeId, metricKind, incidentId, incidentKey
        case triggerKind, manual, deduplicated, status, summaryRedacted, cardId, card, createdAtUnixMs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        botId = try c.decodeIfPresent(String.self, forKey: .botId)
        nodeId = try c.decodeIfPresent(String.self, forKey: .nodeId) ?? ""
        metricKind = try c.decodeIfPresent(String.self, forKey: .metricKind) ?? ""
        incidentId = try c.decodeIfPresent(String.self, forKey: .incidentId)
        let rawKey = try c.decodeIfPresent(String.self, forKey: .incidentKey)
        if let rawKey, !rawKey.isEmpty {
            incidentKey = rawKey
        } else {
            incidentKey = Self.makeIncidentKey(nodeId: nodeId, metricKind: metricKind, incidentId: incidentId)
        }
        triggerKind = try c.decodeIfPresent(AIOpsTriggerKind.self, forKey: .triggerKind)
        manual = try c.decodeIfPresent(Bool.self, forKey: .manual) ?? false
        deduplicated = try c.decodeIfPresent(Bool.self, forKey: .deduplicated) ?? false
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "completed"
        summaryRedacted = try c.decodeIfPresent(String.self, forKey: .summaryRedacted) ?? ""
        let decodedCard = try c.decodeIfPresent(AIOpsDiagnosticCard.self, forKey: .card)
        card = decodedCard
        cardId = try c.decodeIfPresent(String.self, forKey: .cardId) ?? decodedCard?.id
        createdAtUnixMs = try c.decodeIfPresent(Int64.self, forKey: .createdAtUnixMs) ?? 0
    }
}
