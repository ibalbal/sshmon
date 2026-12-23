import AppKit
import Foundation
import SSHMonCore
import SSHMonSSHMac
import SSHMonShared
import SwiftUI

/// Native macOS `.popover` opened from the `26pt` bottom status-bar quota readout.
/// Clearly separates installed AI CLIs (with live dual-window **remaining %** bars or honest
/// unconfigured guidance) from collapsed uninstalled CLIs, plus per-Bot policy quick-switch.
struct QuotaPopoverView: View {
    let snapshots: [AgentQuotaSnapshot]
    var detectedCLIs: [DetectedAgentCLI] = []
    let isRefreshing: Bool
    var isProbingCLIs: Bool = false
    var isLocalNode: Bool = true
    var isDemo: Bool = false
    let activeBot: WorkbenchBot?
    let globalDefaults: GlobalAutonomyDefaults
    let suggestedAlternateEngine: String?
    var now: Date = Date()
    let onRefresh: () -> Void
    let onChangeBotQuotaStrategy: ((QuotaExhaustedStrategy?) -> Void)?
    let onSwitchBotEngineNow: ((String) -> Void)?
    var onOpenAutonomySettings: (() -> Void)? = nil
    var onCopyClaudeSetupCommand: (() -> Void)? = nil

    @State private var fallbackLocalCLIs: [DetectedAgentCLI] = []
    @State private var isProbingFallback = false
    @State private var showUninstalled = false
    @State private var copiedClaudeHook = false

    private var nowMs: Int64 {
        Int64((now.timeIntervalSince1970 * 1000.0).rounded())
    }

    private var effectiveCLIs: [DetectedAgentCLI] {
        if !detectedCLIs.isEmpty { return detectedCLIs }
        if isDemo && isLocalNode { return WorkbenchQuotaCoordinator.demoDetectedCLIs(now: now) }
        return isLocalNode ? fallbackLocalCLIs : []
    }

    private var installedCLIs: [DetectedAgentCLI] {
        effectiveCLIs.filter(\.isInstalled)
    }

    private var uninstalledCLIs: [DetectedAgentCLI] {
        effectiveCLIs.filter { !$0.isInstalled }
    }

    private var snapshotByKind: [CanonicalAgentKind: AgentQuotaSnapshot] {
        Dictionary(snapshots.map { ($0.agentKind, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private var unmatchedSnapshots: [AgentQuotaSnapshot] {
        let installedKinds = Set(installedCLIs.map(\.canonicalAgentKind))
        return snapshots.filter { !installedKinds.contains($0.agentKind) }
    }

    private var busyRefreshing: Bool {
        isRefreshing || isProbingCLIs || isProbingFallback
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header

            if !effectiveCLIs.isEmpty {
                detectedCLISection
            } else if !snapshots.isEmpty {
                VStack(spacing: 7) {
                    ForEach(snapshots, id: \.agentKind) { snapshot in
                        standaloneSnapshotCard(snapshot)
                    }
                }
            } else if busyRefreshing {
                scanningCard
            } else {
                emptyExplanationCard
            }

            if let bot = activeBot {
                AirTTYPalette.Border.divider.frame(height: 0.75)
                botPolicySection(bot)
            }
        }
        .padding(14)
        .frame(width: 392)
        .background(AirTTYPalette.Surface.canvas)
        .task(id: "\(isLocalNode)-\(detectedCLIs.isEmpty)-\(isDemo)") {
            await probeFallbackIfNeeded(force: false)
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("Agent 额度概览")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(MonitorColor.text)

            Text("显示剩余 %")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(AirTTYPalette.Ink.tertiary)

            Spacer()

            Button {
                onRefresh()
                if detectedCLIs.isEmpty && isLocalNode && !isDemo {
                    Task { await probeFallbackIfNeeded(force: true) }
                }
            } label: {
                HStack(spacing: 4) {
                    if busyRefreshing {
                        ProgressView()
                            .controlSize(.mini)
                            .scaleEffect(0.75)
                            .frame(width: 12, height: 12)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    Text("刷新")
                        .font(.system(size: 10.5, weight: .medium))
                }
                .foregroundStyle(MonitorColor.secondary)
                .padding(.horizontal, 7)
                .frame(height: 22)
            }
            .buttonStyle(WorkbenchPressableStyle(cornerRadius: 5, minHeight: 22))
            .disabled(busyRefreshing)
            .help("重新扫描已安装 AI CLI，读取本地 Codex 日志并刷新守护进程缓存")
            .accessibilityLabel("刷新额度与 CLI 数据")
        }
    }

    private var detectedCLISection: some View {
        let total = max(effectiveCLIs.count, AgentCLICatalog.all.count)
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Text(verbatim: "已识别 AI CLI (\(installedCLIs.count)/\(total))")
                    .font(.system(size: 11, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(MonitorColor.secondary)
                Spacer()
                if isProbingCLIs || isProbingFallback {
                    Text("扫描中…")
                        .font(.system(size: 10))
                        .foregroundStyle(AirTTYPalette.Ink.tertiary)
                }
            }

            if installedCLIs.isEmpty {
                emptyExplanationCard
            } else {
                VStack(spacing: 6) {
                    ForEach(installedCLIs) { cli in
                        QuotaPopoverCLIRow(
                            cli: cli,
                            snapshot: snapshotByKind[cli.canonicalAgentKind],
                            nowMs: nowMs,
                            copiedClaudeHook: copiedClaudeHook,
                            onCopyClaudeHook: copyClaudeHook,
                            onOpenAutonomySettings: onOpenAutonomySettings
                        )
                    }
                    ForEach(unmatchedSnapshots, id: \.agentKind) { snapshot in
                        standaloneSnapshotCard(snapshot)
                    }
                }
            }

            if !uninstalledCLIs.isEmpty {
                uninstalledSection
            }
        }
    }

    private var uninstalledSection: some View {
        let names = uninstalledCLIs
            .map { QuotaFooterFormatting.engineName($0.canonicalAgentKind) }
            .joined(separator: " · ")

        return VStack(alignment: .leading, spacing: 5) {
            Button {
                showUninstalled.toggle()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: showUninstalled ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(AirTTYPalette.Ink.tertiary)
                    Text(verbatim: "未安装 (\(uninstalledCLIs.count))")
                        .font(.system(size: 10.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(MonitorColor.secondary)
                    if !showUninstalled {
                        Text(verbatim: names)
                            .font(.system(size: 10))
                            .foregroundStyle(AirTTYPalette.Ink.tertiary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 6)
                .frame(height: 22)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("未安装 AI CLI，共 \(uninstalledCLIs.count) 个")

            if showUninstalled {
                VStack(spacing: 4) {
                    ForEach(uninstalledCLIs) { cli in
                        HStack(spacing: 6) {
                            Circle()
                                .fill(AirTTYPalette.Ink.tertiary.opacity(0.45))
                                .frame(width: 5, height: 5)
                            Text(verbatim: QuotaFooterFormatting.enginePopoverLabel(cli.canonicalAgentKind))
                                .font(.system(size: 11))
                                .foregroundStyle(MonitorColor.secondary)
                            Text(verbatim: cli.binaryName)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(AirTTYPalette.Ink.tertiary)
                            Spacer(minLength: 4)
                            Text("未安装")
                                .font(.system(size: 10))
                                .foregroundStyle(AirTTYPalette.Ink.tertiary)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4.5)
                        .background(AirTTYPalette.Surface.subtleFill.opacity(0.65), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .help("未在常见 PATH 中找到可执行文件 \(cli.binaryName)")
                    }
                }
            }
        }
    }

    private func standaloneSnapshotCard(_ snap: AgentQuotaSnapshot) -> some View {
        let stale = snap.isStale(nowUnixMs: nowMs)
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Text(verbatim: QuotaFooterFormatting.enginePopoverLabel(snap.agentKind))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(MonitorColor.text)
                if !snap.modelName.isEmpty {
                    Text(verbatim: snap.modelName)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(AirTTYPalette.Ink.tertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if stale {
                    Text("已过期")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(MonitorColor.copper)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(MonitorColor.copper.opacity(0.14), in: Capsule())
                }
                Text(verbatim: QuotaFooterFormatting.provenanceLabel(for: snap))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(MonitorColor.secondary)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 1)
                    .background(AirTTYPalette.Surface.subtleFill, in: Capsule())
            }
            QuotaPopoverSnapshotDetails(snapshot: snap, nowMs: nowMs, isStale: stale)
        }
        .padding(10)
        .modifier(WorkbenchSolidCard(cornerRadius: 8))
    }

    private var scanningCard: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("正在扫描本机已安装的 AI CLI…")
                .font(.system(size: 11.5))
                .foregroundStyle(MonitorColor.secondary)
            Spacer()
        }
        .padding(11)
        .modifier(WorkbenchSolidCard(cornerRadius: 8))
    }

    private var emptyExplanationCard: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Image(systemName: "chart.bar.xaxis")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(MonitorColor.secondary)
                Text("尚未采集到真实额度数据")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(MonitorColor.text)
            }
            Text("AirTTY 仅使用官方公开数据，绝不伪造百分比或进行非官方抓包：")
                .font(.system(size: 10.5))
                .foregroundStyle(MonitorColor.secondary)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 4) {
                Text("• Codex CLI：自动低频尾读 ~/.codex/sessions/*.jsonl（零配置）")
                Text("• Claude Code：启用官方 statusLine hook（见 设置 → AI 与续跑）")
                Text("• Gemini / agy / OpenCode：终端 /usage 或限流提示被动识别")
            }
            .font(.system(size: 10.5))
            .foregroundStyle(AirTTYPalette.Ink.tertiary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(WorkbenchSolidCard(cornerRadius: 8))
    }

    private func botPolicySection(_ bot: WorkbenchBot) -> some View {
        let effective = bot.effectivePolicy(defaults: globalDefaults)
        let currentTitle: String = {
            if bot.policy.quotaStrategy == nil {
                switch globalDefaults.quotaStrategy {
                case .sameEngineResume: return "跟随默认 (同引擎续跑)"
                case .failoverChain: return "跟随默认 (切备用引擎)"
                case .manual: return "跟随默认 (仅提醒)"
                }
            }
            switch effective.quotaStrategy {
            case .sameEngineResume: return "同引擎到点自动续跑"
            case .failoverChain: return "按顺序切备用引擎"
            case .manual: return "仅提醒"
            }
        }()

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("当前 Bot 额度策略")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(MonitorColor.secondary)
                Spacer()
                Menu {
                    strategyItem("跟随默认", strategy: nil, current: bot.policy.quotaStrategy)
                    Divider()
                    strategyItem("同引擎到点自动续跑", strategy: .sameEngineResume, current: bot.policy.quotaStrategy)
                    strategyItem("按顺序切备用引擎", strategy: .failoverChain, current: bot.policy.quotaStrategy)
                    strategyItem("仅提醒", strategy: .manual, current: bot.policy.quotaStrategy)
                } label: {
                    HStack(spacing: 4) {
                        Text(verbatim: currentTitle)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(MonitorColor.text)
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(AirTTYPalette.Ink.tertiary)
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(AirTTYPalette.Surface.subtleFill, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(AirTTYPalette.Border.card, lineWidth: 0.75)
                    }
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
            }

            if let alternate = suggestedAlternateEngine, let onSwitchBotEngineNow {
                Button {
                    onSwitchBotEngineNow(alternate)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text(verbatim: "立即切换到 \(WorkbenchBot.engineDisplayName(alternate)) 继续")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 26)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    private func strategyItem(
        _ title: String,
        strategy: QuotaExhaustedStrategy?,
        current: QuotaExhaustedStrategy?
    ) -> some View {
        Button { onChangeBotQuotaStrategy?(strategy) } label: {
            HStack {
                Text(verbatim: title)
                if current == strategy { Image(systemName: "checkmark") }
            }
        }
    }

    private func copyClaudeHook() {
        if let onCopyClaudeSetupCommand {
            onCopyClaudeSetupCommand()
        } else {
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(
                AutonomyDefaultsStore.claudeSetupCommand(socketPath: AirTTYDataRoot.process.paths.controlSocketPath),
                forType: .string
            )
        }
        copiedClaudeHook = true
    }

    private func probeFallbackIfNeeded(force: Bool) async {
        guard detectedCLIs.isEmpty, isLocalNode, !isDemo else { return }
        if !force && !fallbackLocalCLIs.isEmpty { return }
        guard !isProbingFallback else { return }
        isProbingFallback = true
        defer { isProbingFallback = false }
        let probed = await Task.detached(priority: .utility) {
            await LocalAgentDiscovery.detectAll(nodeID: "local", probeVersions: true)
        }.value
        fallbackLocalCLIs = probed
    }
}
