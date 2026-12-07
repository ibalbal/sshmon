import Foundation

/// Lightweight context-window / quota snapshot populated strictly from official
/// public CLI or hook payload fields (zero unofficial scrapers).
public struct AgentQuotaSnapshot: Codable, Equatable, Hashable, Sendable {
    public let agentKind: CanonicalAgentKind
    public let modelName: String
    public let contextUsedTokens: Int?
    public let contextLimitTokens: Int?
    public let remainingFraction: Double?
    public let rateLimitResetAtUnixMs: Int64?
    public let sessionCostUSD: Double?
    public let sourceLabel: String
    public let updatedAtUnixMs: Int64

    public init(
        agentKind: CanonicalAgentKind,
        modelName: String = "",
        contextUsedTokens: Int? = nil,
        contextLimitTokens: Int? = nil,
        remainingFraction: Double? = nil,
        rateLimitResetAtUnixMs: Int64? = nil,
        sessionCostUSD: Double? = nil,
        sourceLabel: String = "",
        updatedAtUnixMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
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
    }

    private enum CodingKeys: String, CodingKey {
        case agentKind, modelName, contextUsedTokens, contextLimitTokens
        case remainingFraction, rateLimitResetAtUnixMs, sessionCostUSD
        case sourceLabel, updatedAtUnixMs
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
            updatedAtUnixMs: try c.decode(Int64.self, forKey: .updatedAtUnixMs)
        )
    }

    public var usedFraction: Double? {
        remainingFraction.map { Self.clampUnit(1.0 - $0) ?? 0 }
    }

    public var remainingPercent: Int? {
        remainingFraction.map { Int(($0 * 100.0).rounded()) }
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
        if let limit = contextLimitTokens {
            return "\(usedText)/\(Self.formatTokenCount(limit))"
        }
        return usedText
    }

    public func formattedResetCountdown(nowUnixMs: Int64) -> String? {
        guard let resetAt = rateLimitResetAtUnixMs else { return nil }
        let remainingSec = (resetAt - nowUnixMs) / 1000
        if remainingSec <= 0 { return "now" }
        let hours = remainingSec / 3600
        let minutes = (remainingSec % 3600) / 60
        if hours > 0 {
            return minutes > 0 ? "\(hours)h \(minutes)m" : "\(hours)h"
        }
        return "\(max(1, minutes))m"
    }

    private static func clampUnit(_ value: Double) -> Double? {
        guard value.isFinite else { return nil }
        return min(1.0, max(0.0, value))
    }

    private static func formatTokenCount(_ count: Int) -> String {
        if count >= 1_000_000 {
            return String(format: "%.1fM", locale: Locale(identifier: "en_US_POSIX"), Double(count) / 1_000_000.0)
        }
        if count >= 1_000 {
            return "\(count / 1_000)k"
        }
        return "\(count)"
    }
}
