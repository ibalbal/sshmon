import Foundation

/// Resource and health telemetry snapshot used to rank candidate execution nodes.
/// Field names match the `airtty-netd` `/v1/nodes/score` camelCase wire contract.
public struct NodeScoreInput: Codable, Equatable, Hashable, Sendable {
    public var nodeId: String
    public var label: String
    public var tier: String
    public var online: Bool
    public var cpuLoadRatio: Double
    public var freeMemBytes: Int64
    public var totalMemBytes: Int64
    public var freeDiskBytes: Int64
    public var totalDiskBytes: Int64
    public var gpuHeadroom: Double
    public var hasGpu: Bool
    public var rttMs: Double
    public var activeWorktrees: Int
    public var sustainedPressureSec: Int

    public init(
        nodeId: String, label: String = "", tier: String = "mesh_netd", online: Bool = true,
        cpuLoadRatio: Double = 0, freeMemBytes: Int64 = 0, totalMemBytes: Int64 = 0,
        freeDiskBytes: Int64 = 0, totalDiskBytes: Int64 = 0, gpuHeadroom: Double = 0,
        hasGpu: Bool = false, rttMs: Double = 0, activeWorktrees: Int = 0, sustainedPressureSec: Int = 0
    ) {
        self.nodeId = nodeId; self.label = label; self.tier = tier; self.online = online
        self.cpuLoadRatio = cpuLoadRatio; self.freeMemBytes = freeMemBytes; self.totalMemBytes = totalMemBytes
        self.freeDiskBytes = freeDiskBytes; self.totalDiskBytes = totalDiskBytes
        self.gpuHeadroom = gpuHeadroom; self.hasGpu = hasGpu; self.rttMs = rttMs
        self.activeWorktrees = activeWorktrees; self.sustainedPressureSec = sustainedPressureSec
    }

    private enum CodingKeys: String, CodingKey {
        case nodeId, label, tier, online, cpuLoadRatio
        case freeMemBytes, totalMemBytes, freeDiskBytes, totalDiskBytes
        case gpuHeadroom, hasGpu, rttMs, activeWorktrees, sustainedPressureSec
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        nodeId = try c.decode(String.self, forKey: .nodeId)
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? ""
        tier = try c.decodeIfPresent(String.self, forKey: .tier) ?? ""
        online = try c.decodeIfPresent(Bool.self, forKey: .online) ?? false
        cpuLoadRatio = try c.decodeIfPresent(Double.self, forKey: .cpuLoadRatio) ?? 0
        freeMemBytes = try c.decodeIfPresent(Int64.self, forKey: .freeMemBytes) ?? 0
        totalMemBytes = try c.decodeIfPresent(Int64.self, forKey: .totalMemBytes) ?? 0
        freeDiskBytes = try c.decodeIfPresent(Int64.self, forKey: .freeDiskBytes) ?? 0
        totalDiskBytes = try c.decodeIfPresent(Int64.self, forKey: .totalDiskBytes) ?? 0
        gpuHeadroom = try c.decodeIfPresent(Double.self, forKey: .gpuHeadroom) ?? 0
        hasGpu = try c.decodeIfPresent(Bool.self, forKey: .hasGpu) ?? false
        rttMs = try c.decodeIfPresent(Double.self, forKey: .rttMs) ?? 0
        activeWorktrees = try c.decodeIfPresent(Int.self, forKey: .activeWorktrees) ?? 0
        sustainedPressureSec = try c.decodeIfPresent(Int.self, forKey: .sustainedPressureSec) ?? 0
    }
}

/// Weighted component points (`0...100`) summing to `raw * 100` (`score` when eligible).
public struct NodeScoreBreakdown: Codable, Equatable, Hashable, Sendable {
    public var cpu: Double
    public var memory: Double
    public var disk: Double
    public var gpu: Double
    public var latency: Double

    public init(cpu: Double, memory: Double, disk: Double, gpu: Double, latency: Double) {
        self.cpu = cpu; self.memory = memory; self.disk = disk; self.gpu = gpu; self.latency = latency
    }

    public var total: Double { cpu + memory + disk + gpu + latency }
}

/// Non-destructive runtime overload advisory emitted when sustained pressure persists >= 30s.
public struct NodePressureWarning: Codable, Equatable, Hashable, Sendable {
    public static let levelWarning = "warning"
    public static let levelCritical = "critical"
    public static let actionSleepIdleWorktree = "sleep_idle_worktree"
    public static let actionPauseNextDAGWave = "pause_next_dag_wave"

    public var level: String
    public var reason: String
    public var recommendedAction: String

    public init(level: String, reason: String, recommendedAction: String) {
        self.level = level; self.reason = reason; self.recommendedAction = recommendedAction
    }
}

/// Ranked dispatch score and hard-gate eligibility outcome for a single candidate node.
public struct NodeScoreResult: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String { nodeId }
    public var nodeId: String
    public var label: String
    public var tier: String
    public var score: Double
    public var eligible: Bool
    public var rejectReasons: [String]
    public var breakdown: NodeScoreBreakdown
    public var pressureWarning: NodePressureWarning?

    public init(
        nodeId: String, label: String, tier: String, score: Double, eligible: Bool,
        rejectReasons: [String] = [], breakdown: NodeScoreBreakdown, pressureWarning: NodePressureWarning? = nil
    ) {
        self.nodeId = nodeId; self.label = label; self.tier = tier; self.score = score
        self.eligible = eligible; self.rejectReasons = rejectReasons
        self.breakdown = breakdown; self.pressureWarning = pressureWarning
    }

    private enum CodingKeys: String, CodingKey {
        case nodeId, label, tier, score, eligible, rejectReasons, breakdown, pressureWarning
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        nodeId = try c.decode(String.self, forKey: .nodeId)
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? ""
        tier = try c.decodeIfPresent(String.self, forKey: .tier) ?? ""
        score = try c.decodeIfPresent(Double.self, forKey: .score) ?? 0
        eligible = try c.decodeIfPresent(Bool.self, forKey: .eligible) ?? false
        rejectReasons = try c.decodeIfPresent([String].self, forKey: .rejectReasons) ?? []
        breakdown = try c.decodeIfPresent(NodeScoreBreakdown.self, forKey: .breakdown)
            ?? NodeScoreBreakdown(cpu: 0, memory: 0, disk: 0, gpu: 0, latency: 0)
        pressureWarning = try c.decodeIfPresent(NodePressureWarning.self, forKey: .pressureWarning)
    }
}

/// Deterministic weighted node dispatch scorer (`0...100`) with hard safety gates and a 30s watchdog.
public enum NodeDispatchScorer {
    public static let minFreeDiskBytes: Int64 = 2 * 1_024 * 1_024 * 1_024
    public static let minFreeMemBytes: Int64 = 512 * 1_024 * 1_024
    public static let maxCPULoadRatio: Double = 0.98
    public static let sustainedPressureThresholdSec: Int = 30
    public static let pressureWarningFreeMemBytes: Int64 = 1_536 * 1_024 * 1_024
    public static let pressureWarningFreeDiskBytes: Int64 = 5 * 1_024 * 1_024 * 1_024
    public static let pressureWarningFreeMemRatio: Double = 0.15
    public static let pressureWarningFreeDiskRatio: Double = 0.10
    public static let latencyCeilingMs: Double = 500.0

    public static func score(_ input: NodeScoreInput, requireGpu: Bool = false) -> NodeScoreResult {
        let cpuLoad = clampCPULoad(input.cpuLoadRatio)
        let cpuRatio = clampUnit(1.0 - cpuLoad)
        let safeFreeMem = max(Int64(0), input.freeMemBytes)
        let memRatio: Double = input.totalMemBytes > 0
            ? clampUnit(Double(safeFreeMem) / Double(input.totalMemBytes))
            : 0.0
        let safeFreeDisk = max(Int64(0), input.freeDiskBytes)
        let diskRatio: Double = input.totalDiskBytes > 0
            ? clampUnit(Double(safeFreeDisk) / Double(input.totalDiskBytes))
            : 0.0
        let gpuRatio: Double = input.hasGpu ? clampUnit(input.gpuHeadroom) : 0.0
        let latencyRatio = computeLatencyScore(rttMs: input.rttMs)

        let breakdown: NodeScoreBreakdown
        if requireGpu {
            breakdown = NodeScoreBreakdown(
                cpu: 17.0 * cpuRatio,
                memory: 17.0 * memRatio,
                disk: 11.0 * diskRatio,
                gpu: 50.0 * gpuRatio,
                latency: 5.0 * latencyRatio
            )
        } else {
            breakdown = NodeScoreBreakdown(
                cpu: 30.0 * cpuRatio,
                memory: 30.0 * memRatio,
                disk: 20.0 * diskRatio,
                gpu: 10.0 * gpuRatio,
                latency: 10.0 * latencyRatio
            )
        }

        var reasons: [String] = []
        if !input.online { reasons.append("offline") }
        if input.freeDiskBytes < minFreeDiskBytes { reasons.append("low_disk") }
        if input.freeMemBytes < minFreeMemBytes { reasons.append("low_memory") }
        if !input.cpuLoadRatio.isFinite && input.cpuLoadRatio != -.infinity || cpuLoad >= maxCPULoadRatio {
            reasons.append("cpu_saturated")
        }
        if requireGpu && !input.hasGpu { reasons.append("gpu_required") }

        let eligible = reasons.isEmpty
        let finalScore = eligible ? min(100.0, max(0.0, breakdown.total)) : 0.0
        let warning = evaluatePressureWarning(input: input, freeMemRatio: memRatio, freeDiskRatio: diskRatio)

        return NodeScoreResult(
            nodeId: input.nodeId,
            label: input.label,
            tier: input.tier,
            score: finalScore,
            eligible: eligible,
            rejectReasons: reasons,
            breakdown: breakdown,
            pressureWarning: warning
        )
    }

    /// Scores and sorts candidates deterministically:
    /// `eligible` desc, `score` desc (quantized at `1e-9` for strict-weak-ordered IEEE 754 tie safety),
    /// sanitized `rttMs` asc, `nodeId` asc.
    public static func rank(_ inputs: [NodeScoreInput], requireGpu: Bool = false) -> [NodeScoreResult] {
        inputs
            .map { input in
                let res = score(input, requireGpu: requireGpu)
                let scoreKey = Int64((res.score * 1_000_000_000).rounded())
                return (result: res, scoreKey: scoreKey, rtt: sanitizeRTTForSort(input.rttMs))
            }
            .sorted { lhs, rhs in
                if lhs.result.eligible != rhs.result.eligible { return lhs.result.eligible }
                if lhs.scoreKey != rhs.scoreKey { return lhs.scoreKey > rhs.scoreKey }
                if lhs.rtt != rhs.rtt { return lhs.rtt < rhs.rtt }
                return lhs.result.nodeId < rhs.result.nodeId
            }
            .map(\.result)
    }

    private static func evaluatePressureWarning(
        input: NodeScoreInput, freeMemRatio: Double, freeDiskRatio: Double
    ) -> NodePressureWarning? {
        guard input.sustainedPressureSec >= sustainedPressureThresholdSec else { return nil }
        let memLow = input.freeMemBytes < pressureWarningFreeMemBytes
            || (input.totalMemBytes > 0 && freeMemRatio < pressureWarningFreeMemRatio)
        let diskLow = input.freeDiskBytes < pressureWarningFreeDiskBytes
            || (input.totalDiskBytes > 0 && freeDiskRatio < pressureWarningFreeDiskRatio)
        guard memLow || diskLow else { return nil }

        let critical = input.freeMemBytes < minFreeMemBytes
            || input.freeDiskBytes < minFreeDiskBytes
            || (input.totalMemBytes > 0 && freeMemRatio < 0.08)
            || (input.totalDiskBytes > 0 && freeDiskRatio < 0.05)

        let reason: String
        switch (memLow, diskLow) {
        case (true, true): reason = "sustained_memory_and_disk_pressure"
        case (true, false): reason = "sustained_memory_pressure"
        case (false, true): reason = "sustained_disk_pressure"
        case (false, false): return nil
        }

        let action = input.activeWorktrees > 1
            ? NodePressureWarning.actionSleepIdleWorktree
            : NodePressureWarning.actionPauseNextDAGWave
        return NodePressureWarning(
            level: critical ? NodePressureWarning.levelCritical : NodePressureWarning.levelWarning,
            reason: reason,
            recommendedAction: action
        )
    }

    private static func clampCPULoad(_ value: Double) -> Double {
        if value == -.infinity { return 0.0 }
        guard value.isFinite else { return 1.0 }
        return min(1.0, max(0.0, value))
    }

    private static func clampUnit(_ value: Double) -> Double {
        guard value.isFinite else { return value == .infinity ? 1.0 : 0.0 }
        return min(1.0, max(0.0, value))
    }

    private static func computeLatencyScore(rttMs: Double) -> Double {
        if rttMs == -.infinity { return 1.0 }
        guard rttMs.isFinite else { return 0.0 }
        return clampUnit(1.0 - max(0.0, rttMs) / latencyCeilingMs)
    }

    private static func sanitizeRTTForSort(_ rttMs: Double) -> Double {
        if rttMs == -.infinity { return 0.0 }
        guard rttMs.isFinite else { return Double.greatestFiniteMagnitude }
        return max(0.0, rttMs)
    }
}
