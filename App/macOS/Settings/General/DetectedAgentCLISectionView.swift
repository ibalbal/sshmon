import Foundation
import SSHMonCore
import SwiftUI

/// Inset grouped section listing all 5 canonical AI CLI engines probed on the local Mac,
/// showing binary path, version, config directory status, and live quota telemetry or
/// honest unconfigured status (plus inline Claude `statusLine` copy button).
struct DetectedAgentCLISectionView: View {
    let detectedCLIs: [DetectedAgentCLI]
    let quotas: [AgentQuotaSnapshot]
    let isProbing: Bool
    let copiedSetupCommand: Bool
    let onRescan: () -> Void
    let onCopyClaudeSetup: () -> Void

    private var displayCLIs: [DetectedAgentCLI] {
        if !detectedCLIs.isEmpty { return detectedCLIs }
        return AgentCLICatalog.all.map {
            DetectedAgentCLI.from(descriptor: $0, nodeID: "local", probedAtUnixMs: 0)
        }
    }

    private var installedCount: Int {
        detectedCLIs.filter(\.isInstalled).count
    }

    private var totalCount: Int {
        max(detectedCLIs.count, AgentCLICatalog.all.count)
    }

    private func matchingLocalQuota(for cli: DetectedAgentCLI) -> AgentQuotaSnapshot? {
        let kind = cli.canonicalAgentKind
        return quotas.first { snap in
            snap.agentKind == kind && (snap.nodeID == nil || snap.nodeID == "local")
                && (snap.hasRateLimitWindows || snap.source == .terminalRateLimit)
        } ?? quotas.first { snap in
            snap.agentKind == kind && (snap.hasRateLimitWindows || snap.source == .terminalRateLimit)
        }
    }

    var body: some View {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        SettingsSection(
            verbatim: "本机已识别 AI CLI (\(installedCount)/\(totalCount))",
            subtitle: "并行探测 Homebrew、NVM/FNM、用户目录及应用内 CLI 二进制与版本（零非官方抓包）",
            badge: "\(installedCount)/\(totalCount)"
        ) {
            HStack(spacing: 10) {
                if isProbing {
                    ProgressView().controlSize(.small)
                    Text("正在扫描本机已安装的 AI CLI…")
                        .font(.system(size: 11.5))
                        .foregroundStyle(MonitorColor.secondary)
                } else if detectedCLIs.isEmpty {
                    Text("尚未执行扫描，点击右侧按钮检测本机 5 个 AI CLI")
                        .font(.system(size: 11.5))
                        .foregroundStyle(MonitorColor.secondary)
                } else {
                    Text(verbatim: "已安装 \(installedCount) 个，未安装 \(max(0, totalCount - installedCount)) 个")
                        .font(.system(size: 11.5))
                        .monospacedDigit()
                        .foregroundStyle(MonitorColor.secondary)
                }
                Spacer(minLength: 8)
                Button(action: onRescan) {
                    Label(isProbing ? "扫描中…" : "重新扫描", systemImage: "arrow.clockwise")
                }
                .buttonStyle(SettingsNeutralButtonStyle())
                .disabled(isProbing)
                .frame(minHeight: 28)
            }

            ForEach(displayCLIs) { cli in
                SettingsCardDivider()
                cliRow(cli, snapshot: matchingLocalQuota(for: cli), nowMs: nowMs)
            }
        }
    }

    private func cliRow(_ cli: DetectedAgentCLI, snapshot: AgentQuotaSnapshot?, nowMs: Int64) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Circle()
                .fill(cli.isInstalled ? MonitorColor.mint : MonitorColor.secondary.opacity(0.38))
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(verbatim: AutonomyDefaultsStore.engineDisplayName(cli.engine))
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(cli.isInstalled ? MonitorColor.text : MonitorColor.secondary)

                    if let version = cli.version, !version.isEmpty {
                        SettingsTagPill(verbatim: "v\(version)", tint: MonitorColor.secondary)
                    }

                    Text(cli.hasConfigDir ? "配置目录已就绪" : "无配置目录")
                        .font(.system(size: 10.5))
                        .foregroundStyle(cli.hasConfigDir ? MonitorColor.mint : MonitorColor.secondary)
                }

                if let path = cli.binaryPath, !path.isEmpty {
                    Text(verbatim: path)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(MonitorColor.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else {
                    Text(verbatim: "未在 PATH 及常见目录检测到 \(cli.binaryName)")
                        .font(.system(size: 10.5))
                        .foregroundStyle(MonitorColor.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            trailingTelemetry(for: cli, snapshot: snapshot, nowMs: nowMs)
        }
        .frame(minHeight: 34)
        .help(rowTooltip(cli))
    }

    @ViewBuilder
    private func trailingTelemetry(for cli: DetectedAgentCLI, snapshot: AgentQuotaSnapshot?, nowMs: Int64) -> some View {
        if let snap = snapshot {
            HStack(spacing: 6) {
                if let h = snap.fiveHour { windowBadge("5h", h, nowMs: nowMs) }
                if let w = snap.weekly { windowBadge("周", w, nowMs: nowMs) }
                SettingsTagPill(verbatim: AutonomyDefaultsStore.sourceDisplayName(snap.source))
                if snap.isStale(nowUnixMs: nowMs) {
                    SettingsTagPill(text: "已过期", tint: MonitorColor.copper)
                }
            }
        } else if cli.isInstalled {
            HStack(spacing: 6) {
                if cli.quotaSupport == .officialHook {
                    SettingsTagPill(text: "未配置额度", tint: MonitorColor.secondary)
                    Button(action: onCopyClaudeSetup) {
                        Label(copiedSetupCommand ? "已复制" : "复制配置命令", systemImage: copiedSetupCommand ? "checkmark" : "doc.on.doc")
                    }
                    .buttonStyle(SettingsNeutralButtonStyle())
                    .frame(minHeight: 28)
                } else {
                    Text(cli.quotaSupport == .autoLocalLog ? "自动尾读日志" : "终端限额自动识别")
                        .font(.system(size: 10.5))
                        .foregroundStyle(MonitorColor.secondary)
                    SettingsTagPill(text: "未配置额度", tint: MonitorColor.secondary)
                }
            }
        } else {
            SettingsTagPill(text: "未安装", tint: MonitorColor.secondary)
        }
    }

    private func windowBadge(_ title: String, _ win: AgentQuotaWindow, nowMs: Int64) -> some View {
        let suffix = win.formattedResetCountdown(nowUnixMs: nowMs).map { " (\($0))" } ?? ""
        return Text(verbatim: "\(title) 剩 \(win.remainingPercent)%\(suffix)")
            .font(.system(size: 11, weight: .medium))
            .monospacedDigit()
            .foregroundStyle(AutonomyDefaultsStore.quotaTint(remainingPercent: win.remainingPercent))
    }

    private func rowTooltip(_ cli: DetectedAgentCLI) -> String {
        var parts = [AutonomyDefaultsStore.engineDisplayName(cli.engine)]
        if let path = cli.binaryPath { parts.append("二进制：\(path)") }
        if let cfg = cli.configPath, cli.hasConfigDir { parts.append("配置目录：\(cfg)") }
        return parts.joined(separator: "\n")
    }
}

/// Companion guide section for compliant quota ingestion & official Claude `statusLine` setup.
struct QuotaCollectionGuideSectionView: View {
    let quotas: [AgentQuotaSnapshot]
    let isLoadingQuotas: Bool
    let copiedSetupCommand: Bool
    let onCopyClaudeSetup: () -> Void

    var body: some View {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        SettingsSection(
            title: "额度采集说明与状态",
            subtitle: "仅使用官方公开 CLI 日志、statusLine 与 hook，零非官方抓包",
            badge: "剩余 %"
        ) {
            if quotas.isEmpty {
                Label(
                    isLoadingQuotas ? "正在读取额度快照…" : "尚未采集到数据",
                    systemImage: "gauge.with.dots.needle.0percent"
                )
                .font(.system(size: 12))
                .foregroundStyle(MonitorColor.secondary)
                .frame(minHeight: 28)
            } else {
                ForEach(Array(quotas.enumerated()), id: \.offset) { idx, snap in
                    if idx > 0 { SettingsCardDivider() }
                    HStack(spacing: 10) {
                        Text(AutonomyDefaultsStore.engineDisplayName(snap.agentKind.rawValue))
                            .font(.system(size: 12.5, weight: .semibold))
                        if let node = snap.nodeID, node != "local" { SettingsTagPill(verbatim: node) }
                        Spacer(minLength: 8)
                        if let h = snap.fiveHour { windowBadge("5h", h, nowMs: nowMs) }
                        if let w = snap.weekly { windowBadge("周", w, nowMs: nowMs) }
                        if !snap.hasRateLimitWindows {
                            Text("无窗口数据").font(.system(size: 11)).foregroundStyle(MonitorColor.secondary)
                        }
                        SettingsTagPill(verbatim: AutonomyDefaultsStore.sourceDisplayName(snap.source))
                        if snap.isStale(nowUnixMs: nowMs) {
                            SettingsTagPill(text: "已过期", tint: MonitorColor.copper)
                        }
                    }
                    .frame(minHeight: 28)
                }
            }
            SettingsCardDivider()
            SettingsRow(
                title: "Codex CLI",
                subtitle: "自动低频尾读 ~/.codex/sessions/*.jsonl（开箱即用，零配置）",
                icon: "doc.text.magnifyingglass"
            ) { SettingsTagPill(text: "零配置", tint: MonitorColor.mint) }
            SettingsCardDivider()
            SettingsRow(
                title: "Gemini / Antigravity (agy) / OpenCode",
                subtitle: "在终端内执行 /usage 或遇到限流提示时自动被动识别",
                icon: "text.magnifyingglass"
            ) { SettingsTagPill(text: "自动识别", tint: MonitorColor.secondary) }
            SettingsCardDivider()
            SettingsRow(
                title: "Claude Code 官方 statusLine / hook",
                subtitle: "将 ~/.claude/settings.json 接入 airtty-hook-bridge 与 POST /v1/agent/quotas/report",
                icon: "terminal"
            ) {
                Button(action: onCopyClaudeSetup) {
                    Label(copiedSetupCommand ? "已复制" : "复制配置命令", systemImage: copiedSetupCommand ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(SettingsNeutralButtonStyle())
                .frame(minHeight: 28)
            }
            Text(verbatim: AutonomyDefaultsStore.claudeStatusLineSnippet)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(MonitorColor.secondary)
                .textSelection(.enabled)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(SettingsPalette.fieldBorder)
                }
            SettingsNote(text: "零非官方抓包：绝不拦截 API 密钥、Cookie 或内部私有接口；无真实数据时诚实留空。", icon: "hand.raised")
        }
    }

    private func windowBadge(_ title: String, _ win: AgentQuotaWindow, nowMs: Int64) -> some View {
        let suffix = win.formattedResetCountdown(nowUnixMs: nowMs).map { " (\($0))" } ?? ""
        return Text(verbatim: "\(title) 剩 \(win.remainingPercent)%\(suffix)")
            .font(.system(size: 11, weight: .medium))
            .monospacedDigit()
            .foregroundStyle(AutonomyDefaultsStore.quotaTint(remainingPercent: win.remainingPercent))
    }
}
