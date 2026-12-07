import Foundation

/// Portable hot-handoff bundle moving an active workspace from `sourceNode` to `targetNode`.
/// `envHints` strictly stores safe allowlisted variable *names* — never secret values.
public struct HandoffPackage: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String
    public var sourceNode: String
    public var targetNode: String
    public var tempBranch: String
    public var baseCommit: String
    public var statusPorcelain: String
    public var patch: String
    public var patchBytes: Int
    public var patchTruncated: Bool
    public var summaryRedacted: String
    public var envHints: [String]
    public var createdAtUnixMs: Int64
    public var localSuspended: Bool

    public init(
        id: String,
        sourceNode: String,
        targetNode: String,
        tempBranch: String,
        baseCommit: String,
        statusPorcelain: String = "",
        patch: String = "",
        patchBytes: Int? = nil,
        patchTruncated: Bool = false,
        summaryRedacted: String = "",
        envHints: [String] = [],
        createdAtUnixMs: Int64,
        localSuspended: Bool = false
    ) {
        self.id = id
        self.sourceNode = sourceNode
        self.targetNode = targetNode
        self.tempBranch = tempBranch
        self.baseCommit = baseCommit
        self.statusPorcelain = statusPorcelain
        self.patch = patch
        self.patchBytes = max(0, patchBytes ?? patch.utf8.count)
        self.patchTruncated = patchTruncated
        self.summaryRedacted = summaryRedacted
        self.envHints = envHints
        self.createdAtUnixMs = createdAtUnixMs
        self.localSuspended = localSuspended
    }

    private enum CodingKeys: String, CodingKey {
        case id, sourceNode, targetNode, tempBranch, baseCommit, statusPorcelain
        case patch, patchBytes, patchTruncated, summaryRedacted, envHints
        case createdAtUnixMs, localSuspended
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        sourceNode = try c.decodeIfPresent(String.self, forKey: .sourceNode) ?? ""
        targetNode = try c.decodeIfPresent(String.self, forKey: .targetNode) ?? ""
        tempBranch = try c.decodeIfPresent(String.self, forKey: .tempBranch) ?? ""
        baseCommit = try c.decodeIfPresent(String.self, forKey: .baseCommit) ?? ""
        statusPorcelain = try c.decodeIfPresent(String.self, forKey: .statusPorcelain) ?? ""
        patch = try c.decodeIfPresent(String.self, forKey: .patch) ?? ""
        patchBytes = max(0, try c.decodeIfPresent(Int.self, forKey: .patchBytes) ?? patch.utf8.count)
        patchTruncated = try c.decodeIfPresent(Bool.self, forKey: .patchTruncated) ?? false
        summaryRedacted = try c.decodeIfPresent(String.self, forKey: .summaryRedacted) ?? ""
        envHints = try c.decodeIfPresent([String].self, forKey: .envHints) ?? []
        createdAtUnixMs = try c.decodeIfPresent(Int64.self, forKey: .createdAtUnixMs) ?? 0
        localSuspended = try c.decodeIfPresent(Bool.self, forKey: .localSuspended) ?? false
    }
}

/// Trigger rationale explaining why AirTTY suggests handing off a local task to a remote node.
public enum HandoffSuggestionReason: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case lowBattery = "low_battery"
    case longRunningTask = "long_running_task"
    case lowBatteryAndLongTask = "low_battery_and_long_task"
}

/// Proactive recommendation banner payload for one-click cross-machine task handoff.
public struct HandoffSuggestion: Codable, Equatable, Hashable, Sendable {
    public var reason: HandoffSuggestionReason
    public var recommendedNodeId: String
    public var recommendedNodeLabel: String
    public var recommendedScore: Double

    public init(
        reason: HandoffSuggestionReason,
        recommendedNodeId: String,
        recommendedNodeLabel: String,
        recommendedScore: Double
    ) {
        self.reason = reason
        self.recommendedNodeId = recommendedNodeId
        self.recommendedNodeLabel = recommendedNodeLabel
        self.recommendedScore = recommendedScore
    }
}

/// Safe non-secret environment variable *key names* allowed inside `HandoffPackage.envHints`.
public enum HandoffEnvHintAllowlist {
    public static let allowedKeys: Set<String> = [
        "NODE_ENV",
        "GOFLAGS",
        "GOOS",
        "GOARCH",
        "CGO_ENABLED",
        "TOOLCHAIN",
        "RUSTFLAGS",
        "CARGO_TARGET_DIR",
        "PYTHONUNBUFFERED",
        "SWIFT_BUILD_FLAGS",
        "CI",
        "TZ",
        "LANG",
        "LC_ALL",
    ]

    /// Returns sorted deduplicated allowlisted key names, dropping values and secret-like keys.
    public static func filterSafeKeys(_ keys: [String]) -> [String] {
        var unique = Set<String>()
        for raw in keys {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.contains("="), allowedKeys.contains(trimmed) else { continue }
            unique.insert(trimmed)
        }
        return unique.sorted()
    }
}

/// Evaluates whether a local workspace should prompt one-click handoff to a Tier 3 remote node.
public enum HandoffSuggestionEvaluator {
    public static let lowBatteryThresholdPercent: Int = 20
    public static let longTaskThresholdMinutes: Int = 30
    public static let defaultMinimumRemoteScore: Double = 40.0

    private static let tier3Identifiers: Set<String> = [
        "mesh_netd", "tier3", "tier_3", "tier-3", "3",
    ]

    public static func isTier3Node(tier: String) -> Bool {
        tier3Identifiers.contains(tier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    /// Recommends handoff when `(batteryPercent < 20 && !onACPower) || activeMinutes >= 30`
    /// and at least one eligible online Tier 3 remote node meets `minimumScore`.
    /// Set `preserveOrderOnScoreTie` when passing pre-ranked results from `NodeDispatchScorer.rank`.
    public static func evaluate(
        batteryPercent: Int?,
        onACPower: Bool,
        activeMinutes: Int,
        candidates: [NodeScoreResult],
        excludingNodeId: String? = nil,
        minimumScore: Double = defaultMinimumRemoteScore,
        preserveOrderOnScoreTie: Bool = false
    ) -> HandoffSuggestion? {
        let lowBattery: Bool
        if let battery = batteryPercent, (0..<lowBatteryThresholdPercent).contains(battery), !onACPower {
            lowBattery = true
        } else {
            lowBattery = false
        }
        let longTask = activeMinutes >= longTaskThresholdMinutes
        guard lowBattery || longTask else { return nil }

        let safeMinScore = minimumScore.isFinite ? max(0.0, minimumScore) : defaultMinimumRemoteScore
        let best = candidates
            .enumerated()
            .filter { _, candidate in
                candidate.eligible
                    && isTier3Node(tier: candidate.tier)
                    && candidate.nodeId != excludingNodeId
                    && candidate.score.isFinite
                    && candidate.score >= safeMinScore
            }
            .sorted { lhs, rhs in
                let lKey = Int64((min(100.0, max(0.0, lhs.element.score)) * 1_000_000_000).rounded())
                let rKey = Int64((min(100.0, max(0.0, rhs.element.score)) * 1_000_000_000).rounded())
                if lKey != rKey { return lKey > rKey }
                return preserveOrderOnScoreTie
                    ? lhs.offset < rhs.offset
                    : lhs.element.nodeId < rhs.element.nodeId
            }
            .first?.element

        guard let best else { return nil }

        let reason: HandoffSuggestionReason
        switch (lowBattery, longTask) {
        case (true, true): reason = .lowBatteryAndLongTask
        case (true, false): reason = .lowBattery
        case (false, true): reason = .longRunningTask
        case (false, false): return nil
        }

        let trimmedLabel = best.label.trimmingCharacters(in: .whitespacesAndNewlines)
        return HandoffSuggestion(
            reason: reason,
            recommendedNodeId: best.nodeId,
            recommendedNodeLabel: trimmedLabel.isEmpty ? best.nodeId : trimmedLabel,
            recommendedScore: best.score
        )
    }

    /// Convenience overload that ranks raw `NodeScoreInput` snapshots before evaluating handoff.
    public static func evaluate(
        batteryPercent: Int?,
        onACPower: Bool,
        activeMinutes: Int,
        inputs: [NodeScoreInput],
        requireGpu: Bool = false,
        excludingNodeId: String? = nil,
        minimumScore: Double = defaultMinimumRemoteScore
    ) -> HandoffSuggestion? {
        let ranked = NodeDispatchScorer.rank(inputs, requireGpu: requireGpu)
        return evaluate(
            batteryPercent: batteryPercent,
            onACPower: onACPower,
            activeMinutes: activeMinutes,
            candidates: ranked,
            excludingNodeId: excludingNodeId,
            minimumScore: minimumScore,
            preserveOrderOnScoreTie: true
        )
    }
}
