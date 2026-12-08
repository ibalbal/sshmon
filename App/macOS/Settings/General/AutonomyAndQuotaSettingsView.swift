import AppKit
import Foundation
import SSHMonCore
import SSHMonSSHMac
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
    static let selectablePrimaryEngines = ["auto", "claude", "codex", "gemini"]
    static let claudeStatusLineSnippet = """
    {
      "statusLine": { "type": "command", "command": "$HOME/.config/airtty/claude-quota-hook.sh" },
      "hooks": {
        "PreToolUse": [{ "matcher": "*", "hooks": [{ "type": "command", "command": "airtty-hook-bridge --adapter claude --event PreToolUse" }] }]
      }
    }
    """
    private static let engineLabels = ["auto": "自动检测", "claude": "Claude", "codex": "Codex", "gemini": "Gemini"]
    private static let sourceLabels: [AgentQuotaSource: String] = [
        .officialHook: "hook", .cliStatusLine: "statusLine", .localSessionLog: "session log",
        .remoteSessionLog: "remote log", .terminalUsage: "/usage", .terminalRateLimit: "限额提示"
    ]

    var defaults: GlobalAutonomyDefaults
    var syncState: AutonomySyncState
    var quotas: [AgentQuotaSnapshot] = []
    var hasPendingLocalSync: Bool
    var isLoadingQuotas = false; var copiedSetupCommand = false
    private let storage: UserDefaults; private let isDemo: Bool
    private let ipcClient: (any AutonomyIPCClientProtocol)?
    private let quotaLoader: (@Sendable (Bool) async -> [AgentQuotaSnapshot])?
    @ObservationIgnored private var mutationGeneration = 0; @ObservationIgnored private var syncTask: Task<Void, Never>?

    init(storage: UserDefaults = .standard, ipcClient: (any AutonomyIPCClientProtocol)? = nil,
         quotaLoader: (@Sendable (Bool) async -> [AgentQuotaSnapshot])? = nil, isDemo: Bool = false) {
        self.storage = storage; self.isDemo = isDemo
        self.ipcClient = isDemo ? nil : ipcClient; self.quotaLoader = isDemo ? nil : quotaLoader
        self.defaults = Self.loadLocal(from: storage)
        self.hasPendingLocalSync = isDemo ? false : storage.bool(forKey: Self.pendingSyncKey)
        self.syncState = isDemo ? .demo : .idle
    }

    static func makeLive(socketPath: String, isDemo: Bool) -> AutonomyDefaultsStore {
        let client = MeshIPCClient(socketPath: socketPath)
        return AutonomyDefaultsStore(storage: .standard, ipcClient: client, quotaLoader: { force in
            if let resp = try? await client.fetchAgentQuotas(refresh: force, timeout: 3) { return resp.quotas }
            return await Task.detached(priority: .utility) { LocalCodexQuotaReader.readLatest().map { [$0] } ?? [] }.value
        }, isDemo: isDemo)
    }

    static func loadLocal(from storage: UserDefaults = .standard) -> GlobalAutonomyDefaults {
        guard let d = storage.data(forKey: defaultsKey), let v = try? JSONDecoder().decode(GlobalAutonomyDefaults.self, from: d) else { return .lockedDefault }
        return normalizeWithFullOrder(v)
    }
    static func saveLocal(_ value: GlobalAutonomyDefaults, to storage: UserDefaults = .standard) { if let d = try? JSONEncoder().encode(normalizeWithFullOrder(value)) { storage.set(d, forKey: defaultsKey) } }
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
    static func sourceDisplayName(_ source: AgentQuotaSource) -> String { sourceLabels[source] ?? "未知来源" }
    static func quotaTint(remainingPercent: Int) -> Color { remainingPercent > 30 ? MonitorColor.mint : (remainingPercent > 0 ? MonitorColor.copper : MonitorColor.coral) }

    static func claudeSetupCommand(socketPath: String) -> String {
        let trimmed = socketPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let unsafe = trimmed.isEmpty || trimmed.contains("\0") || trimmed.contains("\n") || trimmed.contains("\r")
        let safeSock = (unsafe ? MeshIPCClient.defaultSocketPath() : trimmed).replacingOccurrences(of: "'", with: "'\\''")
        return """
        mkdir -p "$HOME/.config/airtty" "$HOME/.claude" && cat <<'AIRTTY_EOF' > "$HOME/.config/airtty/claude-quota-hook.sh"
        #!/bin/sh
        SOCK="$AIRTTY_CONTROL_SOCKET"
        [ -n "$SOCK" ] || SOCK='\(safeSock)'
        python3 -B -c 'import json,sys; p=json.load(sys.stdin); print(json.dumps({"format":"claude_hook","nodeId":"local","source":"cli_status_line","payload":p}))' 2>/dev/null | \\
          curl -fsS --max-time 2 --unix-socket "$SOCK" -H 'Content-Type: application/json' --data-binary @- http://localhost/v1/agent/quotas/report >/dev/null 2>&1 || true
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
    func copyClaudeSetupCommand(socketPath: String, pasteboard: NSPasteboard = .general) {
        pasteboard.clearContents(); pasteboard.setString(Self.claudeSetupCommand(socketPath: socketPath), forType: .string); copiedSetupCommand = true
    }
    private func commitSynced(_ value: GlobalAutonomyDefaults, generation: Int, message: String) {
        guard generation == mutationGeneration else { return }
        let clean = Self.normalizeWithFullOrder(value); defaults = clean; Self.saveLocal(clean, to: storage); setPendingSync(false); syncState = .synced(message)
    }
    private func setPendingSync(_ pending: Bool) { hasPendingLocalSync = pending; storage.set(pending, forKey: Self.pendingSyncKey) }
}

struct AutonomyAndQuotaSettingsView: View {
    var model: AppModel
    var meshController: MeshDaemonController
    @State private var store: AutonomyDefaultsStore
    @State private var backoffText: String
    @FocusState private var backoffFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(model: AppModel, meshController: MeshDaemonController, store: AutonomyDefaultsStore? = nil) {
        self.model = model; self.meshController = meshController
        let resolved = store ?? AutonomyDefaultsStore.makeLive(socketPath: meshController.controlSocketPath, isDemo: model.isDemo)
        _store = State(initialValue: resolved); _backoffText = State(initialValue: "\(resolved.backoffMinutesValue)")
    }

    var body: some View {
        let status = store.syncState.presentation
        VStack(alignment: .leading, spacing: 0) {
            SettingsCalmHeader(title: "AI 与续跑") {
                HStack(spacing: 8) {
                    Label(status.label, systemImage: status.symbol).font(.system(size: 11.5, weight: .medium)).foregroundStyle(status.tint)
                    Text("· 全局默认值，单个 Bot 可单独覆盖").font(.system(size: 12)).foregroundStyle(MonitorColor.secondary)
                }
            } actions: {
                HStack(spacing: 8) {
                    Button(store.hasPendingLocalSync ? "重新同步" : "刷新状态") { Task { await store.syncWithDaemon(forceQuotaRefresh: true) } }
                        .buttonStyle(SettingsNeutralButtonStyle())
                    Button("恢复默认") { store.resetToLockedDefaults() }.buttonStyle(SettingsNeutralButtonStyle()).disabled(store.isLockedDefault)
                }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    choiceSection("默认执行权限", "每个 Bot 可单独覆盖；高危 Tier C 灾难操作始终强制人工确认", "默认：需要审批", approvalOptions, selected: store.defaults.approvalMode,
                                  note: "rm -rf /、强推主分支、磁盘擦除、删库及密钥外泄等 Tier C 操作硬编码拦截，任何模式均不可绕过。") { m in store.apply { $0.approvalMode = m } }
                    choiceSection("默认额度用完策略", "每个 Bot 可单独覆盖；由后台 airtty-netd 持久化守护，关窗与休眠唤醒后仍自动续跑", "默认：同引擎续跑", strategyOptions,
                                  selected: store.defaults.quotaStrategy, note: nil) { s in store.apply { $0.quotaStrategy = s } }
                    enginePrioritySection
                    retrySection
                    quotaCollectionSection
                }
                .frame(maxWidth: SettingsMetrics.maxContentWidth, alignment: .leading)
                .padding(.horizontal, SettingsMetrics.pageHorizontalPadding).padding(.bottom, 24)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
        }
        .background(SettingsPalette.canvas)
        .task { await store.syncWithDaemon(forceQuotaRefresh: false) }
        .onDisappear { store.cancelPendingSync() }
        .onChange(of: store.backoffMinutesValue) { _, mins in backoffText = "\(mins)" }
        .onChange(of: backoffFocused) { _, focused in if !focused { commitBackoffText() } }
    }

    private func choiceSection<T: Hashable>(_ title: String, _ subtitle: String, _ badge: String, _ options: [(T, String, String)],
                                            selected: T, note: String?, onSelect: @escaping (T) -> Void) -> some View {
        SettingsSection(title: title, subtitle: subtitle, badge: badge) {
            ForEach(Array(options.enumerated()), id: \.offset) { idx, opt in
                if idx > 0 { SettingsCardDivider() }
                Button { withAnimation(reduceMotion ? nil : .easeOut(duration: 0.12)) { onSelect(opt.0) } } label: {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: selected == opt.0 ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 14, weight: selected == opt.0 ? .semibold : .regular))
                            .foregroundStyle(selected == opt.0 ? MonitorColor.mint : MonitorColor.secondary).padding(.top, 1).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(opt.1).font(.system(size: 12.5, weight: selected == opt.0 ? .semibold : .regular)).foregroundStyle(MonitorColor.text)
                            Text(opt.2).font(.system(size: 11)).foregroundStyle(MonitorColor.secondary).fixedSize(horizontal: false, vertical: true)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.padding(.vertical, 3).frame(minHeight: 34).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityAddTraits(selected == opt.0 ? .isSelected : [])
            }
            if let note { SettingsNote(text: note, icon: "lock.shield", tone: MonitorColor.mint) }
        }
    }

    private var enginePrioritySection: some View {
        let order = AutonomyDefaultsStore.normalizedFallbackOrder(store.defaults.fallbackOrder)
        return SettingsSection(title: "主力引擎与备用接力顺序", subtitle: "自动切换备用引擎时按以下优先级依次尝试", badge: order.map(AutonomyDefaultsStore.engineDisplayName).joined(separator: " → ")) {
            SettingsInspectorRow("主力引擎", subtitle: "新建 Bot 默认使用的 CLI 引擎") {
                Picker("主力引擎", selection: Binding(get: { store.defaults.defaultEngine }, set: { v in store.apply { $0.defaultEngine = v } })) {
                    ForEach(AutonomyDefaultsStore.selectablePrimaryEngines, id: \.self) { Text(AutonomyDefaultsStore.engineDisplayName($0)).tag($0) }
                }.labelsHidden().pickerStyle(.menu).frame(width: 156, height: 28)
            }
            SettingsCardDivider()
            ForEach(Array(order.enumerated()), id: \.element) { idx, engine in
                let name = AutonomyDefaultsStore.engineDisplayName(engine)
                HStack(spacing: 10) {
                    Text("\(idx + 1)").font(.system(size: 11.5, weight: .semibold, design: .monospaced)).foregroundStyle(MonitorColor.secondary)
                        .frame(width: 22, height: 22).background(SettingsPalette.subtleFill, in: Circle())
                    Text(name).font(.system(size: 12.5, weight: .medium)).foregroundStyle(MonitorColor.text)
                    Text(idx == 0 ? "首选" : (idx == 1 ? "次选" : "兜底")).font(.system(size: 11)).foregroundStyle(MonitorColor.secondary)
                    Spacer(minLength: 8)
                    reorderButton("chevron.up", "上移 \(name)", idx > 0) { store.apply { $0.fallbackOrder = AutonomyDefaultsStore.moveFallbackEngine(in: $0.fallbackOrder, at: idx, delta: -1) } }
                    reorderButton("chevron.down", "下移 \(name)", idx < order.count - 1) { store.apply { $0.fallbackOrder = AutonomyDefaultsStore.moveFallbackEngine(in: $0.fallbackOrder, at: idx, delta: 1) } }
                }.frame(minHeight: 32)
            }
        }
    }

    private var retrySection: some View {
        SettingsSection(title: "重试与退避", subtitle: "控制后台 airtty-netd 自动续跑的重试上限与无重置时间时的等待间隔") {
            SettingsInspectorRow("最大自动重试次数", subtitle: "范围 1–20 次，默认 5 次") {
                HStack(spacing: 8) {
                    Text("\(store.defaults.maxAutoRetries) 次").font(.system(size: 12.5, weight: .medium)).monospacedDigit().frame(minWidth: 44, alignment: .trailing)
                    Stepper("最大自动重试次数", value: Binding(get: { store.defaults.maxAutoRetries }, set: { v in store.apply { $0.maxAutoRetries = v } }), in: 1...20)
                        .labelsHidden().frame(minHeight: 28).accessibilityValue("\(store.defaults.maxAutoRetries) 次")
                }
            }
            SettingsCardDivider()
            SettingsInspectorRow("无精确重置时间时退避", subtitle: "范围 1–1440 分钟，默认 15 分钟") {
                HStack(spacing: 8) {
                    TextField("分钟", text: $backoffText).textFieldStyle(.plain).multilineTextAlignment(.trailing).focused($backoffFocused)
                        .font(.system(size: 12.5, weight: .medium)).monospacedDigit().frame(width: 56, height: 28).padding(.horizontal, 6)
                        .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay { RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(backoffFocused ? MonitorColor.mint : SettingsPalette.fieldBorder) }
                        .onSubmit { commitBackoffText() }.accessibilityLabel("退避分钟数")
                    Text("分钟").font(.system(size: 12)).foregroundStyle(MonitorColor.secondary)
                    Stepper("退避分钟数", value: Binding(get: { store.backoffMinutesValue }, set: { m in store.apply { $0.fallbackBackoffSec = AutonomyDefaultsStore.backoffSeconds(from: m) } }), in: 1...1440, step: 1)
                        .labelsHidden().frame(minHeight: 28).accessibilityValue("\(store.backoffMinutesValue) 分钟")
                }
            }
        }
    }

    private var quotaCollectionSection: some View {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        return SettingsSection(title: "额度采集说明与状态", subtitle: "仅使用官方公开 CLI 日志、statusLine 与 hook，零非官方抓包", badge: "剩余 %") {
            if store.quotas.isEmpty {
                Label(store.isLoadingQuotas ? "正在读取额度快照…" : "尚未采集到数据", systemImage: "gauge.with.dots.needle.0percent")
                    .font(.system(size: 12)).foregroundStyle(MonitorColor.secondary).frame(minHeight: 28)
            } else {
                ForEach(Array(store.quotas.enumerated()), id: \.offset) { idx, snap in
                    if idx > 0 { SettingsCardDivider() }
                    HStack(spacing: 10) {
                        Text(AutonomyDefaultsStore.engineDisplayName(snap.agentKind.rawValue)).font(.system(size: 12.5, weight: .semibold))
                        if let node = snap.nodeID, node != "local" { SettingsTagPill(verbatim: node) }
                        Spacer(minLength: 8)
                        if let h = snap.fiveHour { windowBadge("5h", h, nowMs: nowMs) }
                        if let w = snap.weekly { windowBadge("周", w, nowMs: nowMs) }
                        if !snap.hasRateLimitWindows { Text("无窗口数据").font(.system(size: 11)).foregroundStyle(MonitorColor.secondary) }
                        SettingsTagPill(verbatim: AutonomyDefaultsStore.sourceDisplayName(snap.source))
                        if snap.isStale(nowUnixMs: nowMs) { SettingsTagPill(text: "已过期", tint: MonitorColor.copper) }
                    }.frame(minHeight: 28)
                }
            }
            SettingsCardDivider()
            SettingsRow(title: "Codex CLI", subtitle: "自动低频尾读 ~/.codex/sessions/*.jsonl（开箱即用，零配置）", icon: "doc.text.magnifyingglass") { SettingsTagPill(text: "零配置", tint: MonitorColor.mint) }
            SettingsCardDivider()
            SettingsRow(title: "Claude Code 官方 statusLine / hook", subtitle: "将 ~/.claude/settings.json 接入 airtty-hook-bridge 与 POST /v1/agent/quotas/report", icon: "terminal") {
                Button { store.copyClaudeSetupCommand(socketPath: meshController.controlSocketPath) } label: {
                    Label(store.copiedSetupCommand ? "已复制" : "复制配置命令", systemImage: store.copiedSetupCommand ? "checkmark" : "doc.on.doc")
                }.buttonStyle(SettingsNeutralButtonStyle())
            }
            Text(verbatim: AutonomyDefaultsStore.claudeStatusLineSnippet).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(MonitorColor.secondary)
                .textSelection(.enabled).padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay { RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(SettingsPalette.fieldBorder) }
            SettingsNote(text: "零非官方抓包：绝不拦截 API 密钥、Cookie 或内部私有接口；无真实数据时诚实留空。", icon: "hand.raised")
        }
    }

    private var approvalOptions: [(ApprovalMode, String, String)] {
        [(.balanced, "需要审批 (推荐 · 默认)", "常规只读自动放行，修改文件或外部操作前征求确认"),
         (.autonomous, "放手跑 (自动执行常规修改/测试/发布)", "自动批准常规开发变更；高危 Tier C 操作与显式 Ask 规则仍强制拦截"),
         (.strict, "严格模式 (每次变更均确认)", "每次写入文件与执行命令前均等待人工确认")]
    }
    private var strategyOptions: [(QuotaExhaustedStrategy, String, String)] {
        [(.sameEngineResume, "同引擎到点自动续跑 (默认)", "持久化重置时间，待额度恢复后由后台守护自动续跑原引擎"),
         (.failoverChain, "自动切换备用引擎", "当前引擎触及 5h/周限额时，按下方备用顺序立即接力继续"),
         (.manual, "暂停等待手动处理", "保留现场并暂停任务，不自动重试或切换引擎")]
    }

    private func windowBadge(_ title: String, _ win: AgentQuotaWindow, nowMs: Int64) -> some View {
        Text("\(title) 剩 \(win.remainingPercent)%\(win.formattedResetCountdown(nowUnixMs: nowMs).map { " (\($0))" } ?? "")")
            .font(.system(size: 11, weight: .medium)).monospacedDigit().foregroundStyle(AutonomyDefaultsStore.quotaTint(remainingPercent: win.remainingPercent))
    }
    private func reorderButton(_ symbol: String, _ label: String, _ enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 11, weight: .semibold)).frame(width: 28, height: 28)
                .background(SettingsPalette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay { RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(SettingsPalette.cardBorder, lineWidth: 0.75) }
        }.buttonStyle(.plain).foregroundStyle(enabled ? MonitorColor.text : MonitorColor.secondary).opacity(enabled ? 1 : 0.4).disabled(!enabled).help(label).accessibilityLabel(label)
    }

    private func commitBackoffText() {
        guard let parsed = Int(backoffText.trimmingCharacters(in: .whitespacesAndNewlines)) else { backoffText = "\(store.backoffMinutesValue)"; return }
        let clamped = min(max(parsed, 1), 1440); backoffText = "\(clamped)"
        store.apply { $0.fallbackBackoffSec = AutonomyDefaultsStore.backoffSeconds(from: clamped) }
    }
}
