import AppKit
import Foundation
import SSHMonCore
import SSHMonSSHMac
import SSHMonShared
import SwiftUI

enum AutonomySyncState: Equatable, Sendable {
    case idle, syncing, demo, synced(String), offline(String)
    var presentation: (label: String, symbol: String, tint: Color) {
        switch self {
        case .idle: ("就绪", "circle", MonitorColor.secondary)
        case .syncing: ("正在同步…", "arrow.triangle.2.circlepath", MonitorColor.secondary)
        case .demo: ("演示模式 · 仅本地生效", "sparkles", MonitorColor.secondary)
        case .synced(let msg): (msg, "checkmark.circle.fill", MonitorColor.mint)
        case .offline(let msg): (msg, "wifi.slash", MonitorColor.copper)
        }
    }
}

@MainActor @Observable
final class AutonomyDefaultsStore {
    static let defaultsKey = "airtty.autonomy.defaults.v1"
    static let pendingSyncKey = "airtty.autonomy.defaults.pending-sync.v1"
    static let selectablePrimaryEngines = ["auto", "claude", "codex", "gemini", "agy", "opencode"]
    static let claudeStatusLineSnippet = """
    {
      "statusLine": { "type": "command", "command": "$HOME/.config/airtty/claude-quota-hook.sh" },
      "hooks": {
        "PreToolUse": [{ "matcher": "*", "hooks": [{ "type": "command", "command": "airtty-hook-bridge --adapter claude --event PreToolUse" }] }]
      }
    }
    """
    private static let engineLabels = [
        "auto": "自动检测",
        "claude": "Claude",
        "codex": "Codex",
        "gemini": "Gemini",
        "agy": "Antigravity (agy)",
        "opencode": "OpenCode"
    ]
    private static let compactEngineLabels = [
        "auto": "自动", "claude": "Claude", "codex": "Codex",
        "gemini": "Gemini", "agy": "agy", "opencode": "OpenCode"
    ]
    private static let sourceLabels: [AgentQuotaSource: String] = [
        .officialHook: "hook", .cliStatusLine: "statusLine", .localSessionLog: "session log",
        .remoteSessionLog: "remote log", .terminalUsage: "/usage", .terminalRateLimit: "限额提示"
    ]

    var defaults: GlobalAutonomyDefaults
    var syncState: AutonomySyncState
    var quotas: [AgentQuotaSnapshot] = []
    var detectedCLIs: [DetectedAgentCLI] = []
    var hasPendingLocalSync: Bool
    var isLoadingQuotas = false; var isProbingCLIs = false; var copiedSetupCommand = false
    private let storage: AirTTYPreferences; private let isDemo: Bool
    private let ipcClient: (any AutonomyIPCClientProtocol)?
    private let quotaLoader: (@Sendable (Bool) async -> [AgentQuotaSnapshot])?
    private let cliDiscoveryLoader: (@Sendable () async -> [DetectedAgentCLI])?
    @ObservationIgnored private var mutationGeneration = 0; @ObservationIgnored private var syncTask: Task<Void, Never>?

    init(storage: AirTTYPreferences, ipcClient: (any AutonomyIPCClientProtocol)? = nil,
         quotaLoader: (@Sendable (Bool) async -> [AgentQuotaSnapshot])? = nil,
         cliDiscoveryLoader: (@Sendable () async -> [DetectedAgentCLI])? = nil, isDemo: Bool = false) {
        self.storage = storage; self.isDemo = isDemo
        self.ipcClient = isDemo ? nil : ipcClient; self.quotaLoader = isDemo ? nil : quotaLoader
        self.cliDiscoveryLoader = isDemo ? nil : cliDiscoveryLoader
        self.defaults = Self.loadLocal(from: storage)
        self.hasPendingLocalSync = isDemo ? false : storage.bool(forKey: Self.pendingSyncKey)
        self.syncState = isDemo ? .demo : .idle
    }

    static func makeLive(storage: AirTTYPreferences, socketPath: String, stateDirectory: String, isDemo: Bool) -> AutonomyDefaultsStore {
        let client = MeshIPCClient(socketPath: socketPath, stateDirectory: stateDirectory)
        return AutonomyDefaultsStore(storage: storage, ipcClient: client, quotaLoader: { force in
            if let resp = try? await client.fetchAgentQuotas(refresh: force, timeout: 3) { return resp.quotas }
            return await Task.detached(priority: .utility) { LocalCodexQuotaReader.readLatest().map { [$0] } ?? [] }.value
        }, cliDiscoveryLoader: {
            await Task.detached(priority: .utility) {
                await LocalAgentDiscovery.detectAll(nodeID: "local", probeVersions: true)
            }.value
        }, isDemo: isDemo)
    }

    static func loadLocal(from storage: AirTTYPreferences) -> GlobalAutonomyDefaults {
        guard let d = storage.data(forKey: defaultsKey), let v = try? JSONDecoder().decode(GlobalAutonomyDefaults.self, from: d) else { return .lockedDefault }
        return normalizeWithFullOrder(v)
    }
    static func saveLocal(_ value: GlobalAutonomyDefaults, to storage: AirTTYPreferences) { if let d = try? JSONEncoder().encode(normalizeWithFullOrder(value)) { storage.set(d, forKey: defaultsKey) } }
    static func normalizeWithFullOrder(_ value: GlobalAutonomyDefaults) -> GlobalAutonomyDefaults { var n = value.normalized(); n.fallbackOrder = normalizedFallbackOrder(n.fallbackOrder); return n }
    static func normalizedFallbackOrder(_ order: [String]) -> [String] {
        var seen: Set<String> = []
        return (order + GlobalAutonomyDefaults.concreteEngines).compactMap {
            let eng = $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return (GlobalAutonomyDefaults.concreteEngines.contains(eng) && seen.insert(eng).inserted) ? eng : nil
        }
    }
    static func moveFallbackEngine(in order: [String], at index: Int, delta: Int) -> [String] {
        var list = normalizedFallbackOrder(order); let target = index + delta
        guard list.indices.contains(index), list.indices.contains(target), index != target else { return list }
        list.swapAt(index, target); return list
    }
    static func backoffMinutes(from seconds: Int) -> Int { min(max(Int((Double(seconds) / 60.0).rounded()), 1), 1440) }
    static func backoffSeconds(from minutes: Int) -> Int { min(max(minutes, 1), 1440) * 60 }
    static func engineDisplayName(_ raw: String) -> String { engineLabels[raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] ?? raw }
    static func compactEngineName(_ raw: String) -> String { compactEngineLabels[raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] ?? raw }
    static func sourceDisplayName(_ source: AgentQuotaSource) -> String { sourceLabels[source] ?? "未知来源" }
    static func quotaTint(remainingPercent: Int) -> Color { remainingPercent > 30 ? MonitorColor.mint : (remainingPercent > 0 ? MonitorColor.copper : MonitorColor.coral) }

    static func claudeSetupCommand(socketPath: String) -> String {
        let trimmed = socketPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let unsafe = trimmed.isEmpty || trimmed.contains("\0") || trimmed.contains("\n") || trimmed.contains("\r")
        let safeSock = (unsafe ? AirTTYDataRoot.process.paths.controlSocketPath : trimmed).replacingOccurrences(of: "'", with: "'\\''")
        let protocolVersion = AirTTYProtocolHandshake.local.protocolVersion.replacingOccurrences(of: "'", with: "'\\''")
        return """
        mkdir -p "$HOME/.config/airtty" "$HOME/.claude" && cat <<'AIRTTY_EOF' > "$HOME/.config/airtty/claude-quota-hook.sh"
        #!/bin/sh
        SOCK="$AIRTTY_CONTROL_SOCKET"
        [ -n "$SOCK" ] || SOCK='\(safeSock)'
        python3 -B -c 'import json,sys; p=json.load(sys.stdin); print(json.dumps({"format":"claude_hook","nodeId":"local","source":"cli_status_line","payload":p}))' 2>/dev/null | \\
          curl -fsS --max-time 2 --unix-socket "$SOCK" -H 'Content-Type: application/json' -H 'AirTTY-Protocol: \(protocolVersion)' --data-binary @- http://localhost/v1/agent/quotas/report >/dev/null 2>&1 || true
        AIRTTY_EOF
        chmod 700 "$HOME/.config/airtty/claude-quota-hook.sh" && python3 -B -c 'import json,pathlib; p=pathlib.Path.home()/".claude"/"settings.json"; d=json.loads(p.read_text("utf-8")) if p.exists() else {}; d=d if isinstance(d,dict) else {}; d["statusLine"]={"type":"command","command":"$HOME/.config/airtty/claude-quota-hook.sh"}; p.write_text(json.dumps(d,indent=2)+"\\n","utf-8")'
        """
    }

    var backoffMinutesValue: Int { Self.backoffMinutes(from: defaults.fallbackBackoffSec) }
    var isLockedDefault: Bool { Self.normalizeWithFullOrder(defaults) == Self.normalizeWithFullOrder(.lockedDefault) }

    func apply(_ mutate: (inout GlobalAutonomyDefaults) -> Void) {
        var candidate = defaults; mutate(&candidate)
        let normalized = Self.normalizeWithFullOrder(candidate)
        guard normalized != defaults else { return }
        defaults = normalized; Self.saveLocal(normalized, to: storage)
        mutationGeneration &+= 1; let gen = mutationGeneration
        guard !isDemo, ipcClient != nil else {
            syncState = isDemo ? .demo : .offline("已保存到本机 · airtty-netd 启动后可同步"); return
        }
        setPendingSync(true); syncTask?.cancel()
        syncTask = Task { await pushDefaults(normalized, generation: gen) }
    }

    func resetToLockedDefaults() { apply { $0 = .lockedDefault } }
    func cancelPendingSync() { syncTask?.cancel(); syncTask = nil }

    func syncWithDaemon(forceQuotaRefresh: Bool = false) async {
        await refreshQuotas(force: forceQuotaRefresh)
        await refreshDetectedCLIs(force: forceQuotaRefresh)
        guard !isDemo else { syncState = .demo; return }
        guard let ipcClient else { syncState = .offline("airtty-netd 未运行 · 已使用本机配置"); return }
        let startGen = mutationGeneration
        if hasPendingLocalSync { await pushDefaults(defaults, generation: startGen); return }
        syncState = .syncing
        do { commitSynced(try await ipcClient.fetchAutonomyDefaults(timeout: 3), generation: startGen, message: "已与 airtty-netd 同步") }
        catch is CancellationError { return }
        catch { if startGen == mutationGeneration { syncState = .offline("airtty-netd 未运行 · 已使用本机配置") } }
    }

    func pushDefaults(_ snapshot: GlobalAutonomyDefaults, generation: Int) async {
        guard let ipcClient else { return }
        syncState = .syncing
        do { commitSynced(try await ipcClient.updateAutonomyDefaults(snapshot, timeout: 3), generation: generation, message: "已同步到 airtty-netd") }
        catch is CancellationError { return }
        catch {
            guard generation == mutationGeneration else { return }
            setPendingSync(true); syncState = .offline("已保存到本机 · airtty-netd 启动后可同步")
        }
    }

    func refreshQuotas(force: Bool = true) async {
        guard let quotaLoader else { quotas = []; return }
        isLoadingQuotas = true; defer { isLoadingQuotas = false }; quotas = await quotaLoader(force)
    }
    func refreshDetectedCLIs(force: Bool = false) async {
        if isDemo { detectedCLIs = WorkbenchQuotaCoordinator.demoDetectedCLIs(); return }
        if !force && !detectedCLIs.isEmpty { return }
        guard let cliDiscoveryLoader else { return }
        isProbingCLIs = true; defer { isProbingCLIs = false }; detectedCLIs = await cliDiscoveryLoader()
    }
    func copyClaudeSetupCommand(socketPath: String, pasteboard: NSPasteboard = .general) {
        pasteboard.clearContents(); pasteboard.setString(Self.claudeSetupCommand(socketPath: socketPath), forType: .string); copiedSetupCommand = true
    }
    private func commitSynced(_ value: GlobalAutonomyDefaults, generation: Int, message: String) {
        guard generation == mutationGeneration else { return }
        let clean = Self.normalizeWithFullOrder(value); defaults = clean; Self.saveLocal(clean, to: storage); setPendingSync(false); syncState = .synced(message)
    }
    private func setPendingSync(_ pending: Bool) { hasPendingLocalSync = pending; storage.set(pending, forKey: Self.pendingSyncKey) }
}
