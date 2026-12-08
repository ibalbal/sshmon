import Foundation

/// Identifies the compliant data source that produced an `AgentQuotaSnapshot`.
public enum AgentQuotaSource: String, Codable, Equatable, Hashable, Sendable {
    case officialHook = "official_hook"
    case cliStatusLine = "cli_status_line"
    case localSessionLog = "local_session_log"
    case remoteSessionLog = "remote_session_log"
    case terminalUsage = "terminal_usage"
    case terminalRateLimit = "terminal_rate_limit"
    case unknown = "unknown"

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = AgentQuotaSource(rawValue: raw) ?? .unknown
    }
}

/// Rolling quota window (`5-hour` = 300 min, `7-day weekly` = 10080 min),
/// stored and displayed as **remaining** capacity (`0.0...1.0`).
public struct AgentQuotaWindow: Codable, Equatable, Hashable, Sendable {
    public static let fiveHourMinutes = 300
    public static let weeklyMinutes = 10_080

    public let windowMinutes: Int
    public let remainingFraction: Double
    public let resetAtUnixMs: Int64?

    /// Validates `windowMinutes > 0` and finite `remainingFraction` (rejects NaN/Inf).
    public init?(windowMinutes: Int, remainingFraction: Double, resetAtUnixMs: Int64? = nil) {
        guard windowMinutes > 0, remainingFraction.isFinite else { return nil }
        self.windowMinutes = windowMinutes
        self.remainingFraction = min(1.0, max(0.0, remainingFraction))
        self.resetAtUnixMs = resetAtUnixMs.flatMap { $0 > 0 ? $0 : nil }
    }

    /// Safely converts a **used** percentage (`0...100`) into remaining capacity (`clamp(1 - used/100)`).
    public static func fromUsedPercent(_ usedPercent: Double, windowMinutes: Int, resetAtUnixMs: Int64? = nil) -> AgentQuotaWindow? {
        guard usedPercent.isFinite else { return nil }
        return AgentQuotaWindow(windowMinutes: windowMinutes, remainingFraction: 1.0 - (usedPercent / 100.0), resetAtUnixMs: resetAtUnixMs)
    }

    /// Safely converts a **remaining** percentage (`0...100`) into a quota window.
    public static func fromRemainingPercent(_ remainingPercent: Double, windowMinutes: Int, resetAtUnixMs: Int64? = nil) -> AgentQuotaWindow? {
        guard remainingPercent.isFinite else { return nil }
        return AgentQuotaWindow(windowMinutes: windowMinutes, remainingFraction: remainingPercent / 100.0, resetAtUnixMs: resetAtUnixMs)
    }

    private enum CodingKeys: String, CodingKey { case windowMinutes, remainingFraction, resetAtUnixMs }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let minutes = try c.decode(Int.self, forKey: .windowMinutes)
        let fraction = try c.decode(Double.self, forKey: .remainingFraction)
        let resetAt = try c.decodeIfPresent(Int64.self, forKey: .resetAtUnixMs)
        guard let validated = AgentQuotaWindow(windowMinutes: minutes, remainingFraction: fraction, resetAtUnixMs: resetAt) else {
            throw DecodingError.dataCorruptedError(forKey: .remainingFraction, in: c, debugDescription: "Invalid quota window.")
        }
        self = validated
    }

    public var remainingPercent: Int { min(100, max(0, Int((remainingFraction * 100.0).rounded()))) }
    public var usedPercent: Int { 100 - remainingPercent }
    public var isExhausted: Bool { remainingPercent <= 0 }

    /// Compact reset countdown string (`2h14m`, `42m`, `3d4h`, or `now`).
    public func formattedResetCountdown(nowUnixMs: Int64) -> String? {
        guard let resetAt = resetAtUnixMs else { return nil }
        if resetAt <= nowUnixMs { return "now" }
        let (diffMs, overflow) = resetAt.subtractingReportingOverflow(nowUnixMs)
        guard !overflow else { return nil }
        let remainingSec = diffMs / 1000
        if remainingSec <= 0 { return "now" }
        let days = remainingSec / 86_400
        let hours = (remainingSec % 86_400) / 3_600
        let minutes = (remainingSec % 3_600) / 60
        if days > 0 { return hours > 0 ? "\(days)d\(hours)h" : "\(days)d" }
        if hours > 0 { return minutes > 0 ? "\(hours)h\(minutes)m" : "\(hours)h" }
        return "\(max(1, minutes))m"
    }
}

/// Lightweight context-window and dual-window (`5-hour` + `7-day weekly`) quota snapshot
/// populated strictly from official public CLI, hook, session log, or passive terminal fields.
public struct AgentQuotaSnapshot: Codable, Equatable, Hashable, Sendable {
    public static let defaultStaleTTLMs: Int64 = 30 * 60 * 1000

    public let agentKind: CanonicalAgentKind
    public let modelName: String
    public let contextUsedTokens: Int?
    public let contextLimitTokens: Int?
    public let remainingFraction: Double?
    public let rateLimitResetAtUnixMs: Int64?
    public let sessionCostUSD: Double?
    public let sourceLabel: String
    public let updatedAtUnixMs: Int64
    public let fiveHour: AgentQuotaWindow?
    public let weekly: AgentQuotaWindow?
    public let source: AgentQuotaSource
    public let nodeID: String?

    public init(
        agentKind: CanonicalAgentKind,
        modelName: String = "",
        contextUsedTokens: Int? = nil,
        contextLimitTokens: Int? = nil,
        remainingFraction: Double? = nil,
        rateLimitResetAtUnixMs: Int64? = nil,
        sessionCostUSD: Double? = nil,
        sourceLabel: String = "",
        updatedAtUnixMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        fiveHour: AgentQuotaWindow? = nil,
        weekly: AgentQuotaWindow? = nil,
        source: AgentQuotaSource = .unknown,
        nodeID: String? = nil
    ) {
        let cleanUsed = contextUsedTokens.map { max(0, $0) }
        let cleanLimit = contextLimitTokens.flatMap { $0 > 0 ? $0 : nil }
        self.agentKind = agentKind
        self.modelName = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        self.contextUsedTokens = cleanUsed
        self.contextLimitTokens = cleanLimit
        if let rawFraction = remainingFraction {
            self.remainingFraction = Self.clampUnit(rawFraction)
        } else if let used = cleanUsed, let limit = cleanLimit {
            self.remainingFraction = Self.clampUnit(1.0 - (Double(used) / Double(limit)))
        } else {
            self.remainingFraction = nil
        }
        self.rateLimitResetAtUnixMs = rateLimitResetAtUnixMs.flatMap { $0 > 0 ? $0 : nil }
        self.sessionCostUSD = sessionCostUSD.flatMap { $0.isFinite ? max(0, $0) : nil }
        self.sourceLabel = sourceLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        self.updatedAtUnixMs = updatedAtUnixMs
        self.fiveHour = fiveHour
        self.weekly = weekly
        self.source = source
        let trimmedNode = nodeID?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.nodeID = (trimmedNode?.isEmpty == false) ? trimmedNode : nil
    }

    private enum CodingKeys: String, CodingKey {
        case agentKind, modelName, contextUsedTokens, contextLimitTokens
        case remainingFraction, rateLimitResetAtUnixMs, sessionCostUSD
        case sourceLabel, updatedAtUnixMs, fiveHour, weekly, source
        case nodeID = "nodeId"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            agentKind: try c.decode(CanonicalAgentKind.self, forKey: .agentKind),
            modelName: try c.decodeIfPresent(String.self, forKey: .modelName) ?? "",
            contextUsedTokens: try c.decodeIfPresent(Int.self, forKey: .contextUsedTokens),
            contextLimitTokens: try c.decodeIfPresent(Int.self, forKey: .contextLimitTokens),
            remainingFraction: try c.decodeIfPresent(Double.self, forKey: .remainingFraction),
            rateLimitResetAtUnixMs: try c.decodeIfPresent(Int64.self, forKey: .rateLimitResetAtUnixMs),
            sessionCostUSD: try c.decodeIfPresent(Double.self, forKey: .sessionCostUSD),
            sourceLabel: try c.decodeIfPresent(String.self, forKey: .sourceLabel) ?? "",
            updatedAtUnixMs: try c.decode(Int64.self, forKey: .updatedAtUnixMs),
            fiveHour: try c.decodeIfPresent(AgentQuotaWindow.self, forKey: .fiveHour),
            weekly: try c.decodeIfPresent(AgentQuotaWindow.self, forKey: .weekly),
            source: try c.decodeIfPresent(AgentQuotaSource.self, forKey: .source) ?? .unknown,
            nodeID: try c.decodeIfPresent(String.self, forKey: .nodeID)
        )
    }

    public var usedFraction: Double? { remainingFraction.map { Self.clampUnit(1.0 - $0) ?? 0 } }
    public var remainingPercent: Int? { remainingFraction.map { Int(($0 * 100.0).rounded()) } }
    public var hasRateLimitWindows: Bool { fiveHour != nil || weekly != nil }
    public var isAnyWindowExhausted: Bool { (fiveHour?.isExhausted == true) || (weekly?.isExhausted == true) }

    public var exhaustedReason: String? {
        if fiveHour?.isExhausted == true { return "five_hour_limit" }
        if weekly?.isExhausted == true { return "weekly_limit" }
        if source == .terminalRateLimit { return "rate_limit" }
        return nil
    }

    public var earliestExhaustedResetAtUnixMs: Int64? {
        var resets: [Int64] = []
        if let h = fiveHour, h.isExhausted, let r = h.resetAtUnixMs { resets.append(r) }
        if let w = weekly, w.isExhausted, let r = w.resetAtUnixMs { resets.append(r) }
        if let earliest = resets.min() { return earliest }
        return source == .terminalRateLimit ? rateLimitResetAtUnixMs : nil
    }

    public var lowestWindowRemainingPercent: Int? {
        [fiveHour?.remainingPercent, weekly?.remainingPercent].compactMap { $0 }.min()
    }

    /// Dual-window remaining percentage summary (e.g. `"5h 62% · 周 78%"`).
    public var compactDualWindowBadgeText: String? { compactDualWindowBadgeText(weeklyLabel: "周") }

    /// Dual-window remaining percentage summary with customizable weekly label (e.g. `"周"` or `"7d"`).
    public func compactDualWindowBadgeText(weeklyLabel: String) -> String? {
        var parts: [String] = []
        if let h = fiveHour { parts.append("5h \(h.remainingPercent)%") }
        if let w = weekly {
            let label = weeklyLabel.trimmingCharacters(in: .whitespacesAndNewlines)
            parts.append("\(label.isEmpty ? "7d" : label) \(w.remainingPercent)%")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Returns `true` when this snapshot is older than `ttlMs` (default 30 minutes).
    public func isStale(nowUnixMs: Int64, ttlMs: Int64 = AgentQuotaSnapshot.defaultStaleTTLMs) -> Bool {
        guard ttlMs > 0, updatedAtUnixMs > 0 else { return true }
        guard nowUnixMs > updatedAtUnixMs else { return false }
        let (age, overflow) = nowUnixMs.subtractingReportingOverflow(updatedAtUnixMs)
        return overflow || age > ttlMs
    }

    /// Merges non-nil/non-empty fields of `self` onto `previous` without erasing untouched windows.
    public func merging(into previous: AgentQuotaSnapshot?) -> AgentQuotaSnapshot {
        guard let prev = previous, prev.agentKind == agentKind else { return self }
        return AgentQuotaSnapshot(
            agentKind: agentKind,
            modelName: modelName.isEmpty ? prev.modelName : modelName,
            contextUsedTokens: contextUsedTokens ?? prev.contextUsedTokens,
            contextLimitTokens: contextLimitTokens ?? prev.contextLimitTokens,
            remainingFraction: remainingFraction ?? prev.remainingFraction,
            rateLimitResetAtUnixMs: rateLimitResetAtUnixMs ?? prev.rateLimitResetAtUnixMs,
            sessionCostUSD: sessionCostUSD ?? prev.sessionCostUSD,
            sourceLabel: sourceLabel.isEmpty ? prev.sourceLabel : sourceLabel,
            updatedAtUnixMs: max(updatedAtUnixMs, prev.updatedAtUnixMs),
            fiveHour: fiveHour ?? prev.fiveHour,
            weekly: weekly ?? prev.weekly,
            source: source == .unknown ? prev.source : source,
            nodeID: nodeID ?? prev.nodeID
        )
    }

    /// Compact single-line badge label suitable for a terminal status pill.
    public var shortBadgeText: String {
        var parts: [String] = []
        if let pct = remainingPercent {
            parts.append("Ctx \(pct)%")
        } else if let used = contextUsedTokens {
            parts.append("Ctx \(Self.formatTokenCount(used))")
        }
        if let cost = sessionCostUSD {
            parts.append(String(format: "$%.2f", locale: Locale(identifier: "en_US_POSIX"), cost))
        }
        if parts.isEmpty {
            if !modelName.isEmpty { return modelName }
            if !sourceLabel.isEmpty { return sourceLabel }
            return agentKind.rawValue
        }
        return parts.joined(separator: " · ")
    }

    public func formattedTokenUsage() -> String? {
        guard let used = contextUsedTokens else { return nil }
        let usedText = Self.formatTokenCount(used)
        return contextLimitTokens.map { "\(usedText)/\(Self.formatTokenCount($0))" } ?? usedText
    }

    public func formattedResetCountdown(nowUnixMs: Int64) -> String? {
        guard let resetAt = rateLimitResetAtUnixMs else { return nil }
        let remainingSec = (resetAt - nowUnixMs) / 1000
        if remainingSec <= 0 { return "now" }
        let hours = remainingSec / 3600
        let minutes = (remainingSec % 3600) / 60
        if hours > 0 { return minutes > 0 ? "\(hours)h \(minutes)m" : "\(hours)h" }
        return "\(max(1, minutes))m"
    }

    private static func clampUnit(_ value: Double) -> Double? {
        value.isFinite ? min(1.0, max(0.0, value)) : nil
    }

    private static func formatTokenCount(_ count: Int) -> String {
        if count >= 1_000_000 {
            return String(format: "%.1fM", locale: Locale(identifier: "en_US_POSIX"), Double(count) / 1_000_000.0)
        }
        return count >= 1_000 ? "\(count / 1_000)k" : "\(count)"
    }
}
