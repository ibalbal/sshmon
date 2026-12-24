import Foundation
import Observation
import SSHMonCore
import SSHMonSSHMac

/// `@MainActor @Observable` coordinator collecting dual-window (`5h` + `7-day weekly`)
/// **remaining %** agent quota snapshots strictly from compliant local/daemon/passive sources.
///
/// Design invariants:
/// - Zero fabricated data in real mode (`nil` until real local Codex JSONL, daemon IPC, or passive
///   `/usage` / rate-limit text is observed). Sample snapshots are seeded ONLY when `isDemo == true`.
/// - `ingestTerminalText` runs a zero-allocation ASCII hint pre-filter before debouncing, ensuring
///   zero per-keystroke parsing overhead on normal terminal traffic.
@MainActor
@Observable
final class WorkbenchQuotaCoordinator {
    static let pollIntervalSeconds: TimeInterval = 60
    static let cliDiscoveryTTLSeconds: TimeInterval = 120
    static let debounceNanoseconds: UInt64 = 350_000_000
    static let canonicalEnginePriority: [CanonicalAgentKind] = [.claude, .codex, .gemini, .agy, .opencode]

    nonisolated private static let hintTokens: [String] = [
        "limit", "quota", "usage", "429", "resets", "reset ", "left", "remaining", "used", "exhausted", "retry"
    ]

    var snapshotsByAgent: [CanonicalAgentKind: AgentQuotaSnapshot] = [:]
    var detectedCLIsByNode: [String: [DetectedAgentCLI]] = [:]
    var lastRefreshedAt: Date?
    var isRefreshing = false
    var isProbingCLIs = false

    @ObservationIgnored let isDemo: Bool
    @ObservationIgnored private let daemonClient: MeshIPCClient?
    @ObservationIgnored private let localCodexHomeURL: URL?
    @ObservationIgnored private let localCLIDiscoveryLoader: (@Sendable () async -> [DetectedAgentCLI])?
    @ObservationIgnored private var lastLocalCLIProbeAt: Date?
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    /// Keyed by the pane whose output is buffered (`nil` for text from no pane).
    @ObservationIgnored private var pendingBuffers: [TerminalPaneID?: PendingChunk] = [:]
    @ObservationIgnored private var debounceTasks: [TerminalPaneID?: Task<Void, Never>] = [:]
    /// Fired when a passive terminal parse detects an exhausted window or rate-limit banner.
    /// Reports the pane whose output showed the exhaustion; its tab's owner resolves the Bot.
    @ObservationIgnored var onQuotaExhausted: ((TerminalPaneID, AgentQuotaSnapshot, [String]) -> Void)?

    private struct PendingChunk {
        var agentKind: CanonicalAgentKind
        var nodeID: String?
        var text: String
    }

    init(
        isDemo: Bool = false,
        daemonClient: MeshIPCClient? = nil,
        localCodexHomeURL: URL? = nil,
        localCLIDiscoveryLoader: (@Sendable () async -> [DetectedAgentCLI])? = nil
    ) {
        self.isDemo = isDemo
        self.daemonClient = isDemo ? nil : daemonClient
        self.localCodexHomeURL = localCodexHomeURL
        self.localCLIDiscoveryLoader = isDemo ? nil : localCLIDiscoveryLoader
    }

    // MARK: - Queries

    var localDetectedCLIs: [DetectedAgentCLI] {
        detectedCLIs(forNodeID: "local")
    }

    func detectedCLIs(forNodeID nodeID: String) -> [DetectedAgentCLI] {
        let key = Self.normalizedNodeKey(nodeID)
        return detectedCLIsByNode[key] ?? []
    }

    func installedEngines(forNodeID nodeID: String) -> [String] {
        let detected = detectedCLIs(forNodeID: nodeID)
        let installedSet = Set(detected.filter(\.isInstalled).map { $0.engine.lowercased() })
        return GlobalAutonomyDefaults.concreteEngines.filter { installedSet.contains($0) }
    }

    var orderedSnapshots: [AgentQuotaSnapshot] {
        let priority = Self.canonicalEnginePriority + [.other]
        return priority.compactMap { snapshotsByAgent[$0] }
    }

    func primarySnapshot(
        preferredEngine: String? = nil,
        activeAgent: WorkbenchAgentKind? = nil
    ) -> AgentQuotaSnapshot? {
        if let raw = preferredEngine?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           let kind = CanonicalAgentKind(rawValue: raw),
           kind != .none,
           let match = snapshotsByAgent[kind] {
            return match
        }
        if let activeAgent, let match = snapshotsByAgent[activeAgent.canonicalKind] {
            return match
        }
        for kind in Self.canonicalEnginePriority {
            if let snap = snapshotsByAgent[kind], snap.hasRateLimitWindows {
                return snap
            }
        }
        return orderedSnapshots.first
    }

    func healthyEngines(excluding excludedEngine: String? = nil, now: Date = Date()) -> [String] {
        let excluded = excludedEngine?.lowercased()
        let nowMs = Int64((now.timeIntervalSince1970 * 1000.0).rounded())
        return GlobalAutonomyDefaults.concreteEngines.filter { engine in
            guard engine != excluded else { return false }
            guard let kind = CanonicalAgentKind(rawValue: engine),
                  let snap = snapshotsByAgent[kind] else {
                return true
            }
            if snap.isStale(nowUnixMs: nowMs) { return true }
            return !snap.isAnyWindowExhausted && snap.source != .terminalRateLimit
        }
    }

    // MARK: - Lifecycle & Background Polling (60s throttle)

    func start() {
        guard !isDemo, pollTask == nil else { return }
        pollTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                await self.refresh(nodeID: nil, force: false)
                do {
                    try await Task.sleep(for: .seconds(Self.pollIntervalSeconds))
                } catch {
                    return
                }
            }
        }
    }

    func stop() {
        pollTask?.cancel()
        pollTask = nil
        for task in debounceTasks.values { task.cancel() }
        debounceTasks.removeAll()
        pendingBuffers.removeAll()
    }

    func refreshLocalDetectedCLIs(force: Bool = false) async {
        if isDemo {
            if force || (detectedCLIsByNode["local"]?.isEmpty ?? true) {
                detectedCLIsByNode["local"] = Self.demoDetectedCLIs()
            }
            lastLocalCLIProbeAt = Date()
            return
        }
        let now = Date()
        if !force,
           let last = lastLocalCLIProbeAt,
           now.timeIntervalSince(last) < Self.cliDiscoveryTTLSeconds,
           !(detectedCLIsByNode["local"]?.isEmpty ?? true) {
            return
        }
        if isProbingCLIs && !force {
            return
        }
        isProbingCLIs = true
        defer { isProbingCLIs = false }

        let loader = localCLIDiscoveryLoader
        let probed: [DetectedAgentCLI] = await Task.detached(priority: .utility) {
            if let loader {
                return await loader()
            }
            return await LocalAgentDiscovery.detectAll(nodeID: "local", probeVersions: true)
        }.value
        detectedCLIsByNode["local"] = probed
        lastLocalCLIProbeAt = Date()
    }

    func refresh(nodeID: String? = nil, force: Bool = true) async {
        let shouldProbeLocalCLIs = nodeID == nil || Self.normalizedNodeKey(nodeID!) == "local"
        guard !isDemo else {
            if shouldProbeLocalCLIs {
                await refreshLocalDetectedCLIs(force: force)
            }
            lastRefreshedAt = Date()
            return
        }
        if !force, let last = lastRefreshedAt, Date().timeIntervalSince(last) < Self.pollIntervalSeconds - 1 {
            if shouldProbeLocalCLIs {
                await refreshLocalDetectedCLIs(force: false)
            }
            return
        }
        isRefreshing = true
        defer {
            isRefreshing = false
            lastRefreshedAt = Date()
        }

        let codexHome = localCodexHomeURL
        async let localCodexTask: AgentQuotaSnapshot? = Task.detached(priority: .utility) {
            LocalCodexQuotaReader.readLatest(codexHomeURL: codexHome, nodeID: "local")
        }.value
        if shouldProbeLocalCLIs {
            await refreshLocalDetectedCLIs(force: force)
        }
        if let localCodex = await localCodexTask {
            merge(localCodex)
        }

        if let daemonClient {
            if let response = try? await daemonClient.fetchAgentQuotas(
                nodeID: nodeID,
                refresh: force,
                timeout: 4
            ) {
                for snap in response.quotas {
                    merge(snap)
                }
            }
        }
    }

    private static func normalizedNodeKey(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "local" : trimmed
    }

    func merge(_ snapshot: AgentQuotaSnapshot) {
        let merged = snapshot.merging(into: snapshotsByAgent[snapshot.agentKind])
        snapshotsByAgent[snapshot.agentKind] = merged
    }

    // MARK: - Fast Hint-Filtered Passive Terminal Ingestion

    /// Cheap O(n) pre-filter returning `true` only when text contains quota / rate-limit tokens.
    nonisolated static func containsQuotaHint(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        let lower = text.lowercased()
        for token in hintTokens where lower.contains(token) {
            return true
        }
        return false
    }

    /// Debounced passive ingestion invoked from PTY streams (no-op unless hint tokens match).
    func ingestTerminalText(
        _ text: String,
        agentKind: CanonicalAgentKind,
        nodeID: String? = nil,
        paneID: TerminalPaneID? = nil,
        immediate: Bool = false,
        now: Date = Date()
    ) {
        guard Self.containsQuotaHint(text) else { return }
        if immediate {
            parseAndApply(text: text, agentKind: agentKind, nodeID: nodeID, paneID: paneID, now: now)
            return
        }
        let key = paneID
        var combined = (pendingBuffers[key]?.text ?? "") + "\n" + text
        if combined.utf8.count > AgentQuotaTextParser.maxInputBytes {
            combined = String(combined.suffix(AgentQuotaTextParser.maxInputBytes))
        }
        pendingBuffers[key] = PendingChunk(agentKind: agentKind, nodeID: nodeID, text: combined)
        debounceTasks[key]?.cancel()
        debounceTasks[key] = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: Self.debounceNanoseconds)
            } catch {
                return
            }
            guard let self, let chunk = self.pendingBuffers.removeValue(forKey: key) else { return }
            self.debounceTasks.removeValue(forKey: key)
            self.parseAndApply(
                text: chunk.text,
                agentKind: chunk.agentKind,
                nodeID: chunk.nodeID,
                paneID: paneID,
                now: Date()
            )
        }
    }

    @discardableResult
    func parseAndApply(
        text: String,
        agentKind: CanonicalAgentKind,
        nodeID: String? = nil,
        paneID: TerminalPaneID? = nil,
        now: Date = Date()
    ) -> AgentQuotaSnapshot? {
        guard let parsed = AgentQuotaTextParser.parse(
            agentKind: agentKind,
            text: text,
            now: now,
            nodeID: nodeID
        ) else {
            return nil
        }
        merge(parsed)
        lastRefreshedAt = now
        if let daemonClient, !isDemo {
            let cleanNode = nodeID
            Task {
                _ = try? await daemonClient.reportAgentQuota(parsed, timeout: 3)
                _ = cleanNode
            }
        }
        if parsed.isAnyWindowExhausted || parsed.source == .terminalRateLimit, let paneID {
            let healthy = healthyEngines(excluding: agentKind.rawValue, now: now)
            onQuotaExhausted?(paneID, parsed, healthy)
        }
        return parsed
    }

    // MARK: - Explicit Demo Mode Fixtures ONLY

    /// Populates realistic dual-window remaining-% snapshots strictly for `--demo` / screenshot harness.
    func seedDemoSnapshots(now: Date = Date()) {
        guard isDemo else { return }
        let nowMs = Int64((now.timeIntervalSince1970 * 1000.0).rounded())
        let claude = AgentQuotaSnapshot(
            agentKind: .claude,
            modelName: "claude-sonnet-4-6",
            contextUsedTokens: 118_000,
            contextLimitTokens: 200_000,
            sessionCostUSD: 1.42,
            sourceLabel: "statusLine",
            updatedAtUnixMs: nowMs - 45_000,
            fiveHour: .fromRemainingPercent(
                62,
                windowMinutes: AgentQuotaWindow.fiveHourMinutes,
                resetAtUnixMs: nowMs + (2 * 3600 + 14 * 60 + 30) * 1000
            ),
            weekly: .fromRemainingPercent(
                78,
                windowMinutes: AgentQuotaWindow.weeklyMinutes,
                resetAtUnixMs: nowMs + (3 * 86_400 + 30) * 1000
            ),
            source: .cliStatusLine,
            nodeID: "local"
        )
        let codex = AgentQuotaSnapshot(
            agentKind: .codex,
            modelName: "gpt-5.3-codex",
            contextUsedTokens: 64_000,
            contextLimitTokens: 192_000,
            sessionCostUSD: 0.68,
            sourceLabel: "session log",
            updatedAtUnixMs: nowMs - 90_000,
            fiveHour: .fromRemainingPercent(
                84,
                windowMinutes: AgentQuotaWindow.fiveHourMinutes,
                resetAtUnixMs: nowMs + (3 * 3600 + 40 * 60) * 1000
            ),
            weekly: .fromRemainingPercent(
                91,
                windowMinutes: AgentQuotaWindow.weeklyMinutes,
                resetAtUnixMs: nowMs + (5 * 86_400) * 1000
            ),
            source: .localSessionLog,
            nodeID: "local"
        )
        let gemini = AgentQuotaSnapshot(
            agentKind: .gemini,
            modelName: "gemini-2.5-pro",
            sourceLabel: "/usage",
            updatedAtUnixMs: nowMs - 40 * 60 * 1000, // Stale (> 30m) demo indicator
            fiveHour: .fromRemainingPercent(
                24,
                windowMinutes: AgentQuotaWindow.fiveHourMinutes,
                resetAtUnixMs: nowMs + (48 * 60) * 1000
            ),
            weekly: .fromRemainingPercent(
                66,
                windowMinutes: AgentQuotaWindow.weeklyMinutes,
                resetAtUnixMs: nowMs + (4 * 86_400) * 1000
            ),
            source: .terminalUsage,
            nodeID: "local"
        )
        snapshotsByAgent = [.claude: claude, .codex: codex, .gemini: gemini]
        detectedCLIsByNode["local"] = Self.demoDetectedCLIs(now: now)
        lastLocalCLIProbeAt = now
        lastRefreshedAt = now
    }

    /// Realistic 5-engine installed CLI catalog used strictly when `isDemo == true`.
    static func demoDetectedCLIs(now: Date = Date()) -> [DetectedAgentCLI] {
        let nowMs = Int64((now.timeIntervalSince1970 * 1000.0).rounded())
        let fixtures: [String: (path: String, version: String)] = [
            "claude": ("/opt/homebrew/bin/claude", "2.1.112"),
            "codex": ("/opt/homebrew/bin/codex", "0.118.0"),
            "gemini": ("/opt/homebrew/bin/gemini", "0.36.0"),
            "agy": ("/Applications/Antigravity.app/Contents/Resources/app/bin/agy", "1.20.4"),
            "opencode": ("/opt/homebrew/bin/opencode", "0.15.8"),
        ]
        return AgentCLICatalog.all.map { descriptor in
            let fixture = fixtures[descriptor.engine]
            return DetectedAgentCLI.from(
                descriptor: descriptor,
                nodeID: "local",
                isInstalled: fixture != nil,
                binaryPath: fixture?.path,
                version: fixture?.version,
                hasConfigDir: fixture != nil,
                configPath: fixture != nil ? "~/\(descriptor.relativeConfigDir)" : nil,
                probedAtUnixMs: nowMs
            )
        }
    }
}
