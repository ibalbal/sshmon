import Foundation
import SSHMonCore
import SwiftUI

/// Compact installed-CLI row / dual-window remaining-% card rendered inside `QuotaPopoverView`.
struct QuotaPopoverCLIRow: View {
    let cli: DetectedAgentCLI
    let snapshot: AgentQuotaSnapshot?
    let nowMs: Int64
    let copiedClaudeHook: Bool
    let onCopyClaudeHook: () -> Void
    let onOpenAutonomySettings: (() -> Void)?

    private var hasLiveQuota: Bool {
        guard let snapshot else { return false }
        return snapshot.hasRateLimitWindows || snapshot.source == .terminalRateLimit
    }

    private var isStale: Bool {
        snapshot?.isStale(nowUnixMs: nowMs) ?? false
    }

    private var statusDotTint: Color {
        guard cli.isInstalled else { return AirTTYPalette.Ink.tertiary.opacity(0.5) }
        guard let snapshot else { return MonitorColor.mint }
        if isStale { return MonitorColor.secondary }
        if snapshot.source == .terminalRateLimit { return MonitorColor.coral }
        if let lowest = snapshot.lowestWindowRemainingPercent {
            return QuotaRemainingTier.classify(remainingPercent: lowest).tint
        }
        return MonitorColor.mint
    }

    private var hoverHelpText: String {
        var lines: [String] = []
        let name = QuotaFooterFormatting.enginePopoverLabel(cli.canonicalAgentKind)
        if let version = cli.version, !version.isEmpty {
            lines.append("\(name) \(version)")
        } else {
            lines.append(name)
        }
        if let path = cli.binaryPath, !path.isEmpty {
            lines.append("路径：\(path)")
        } else {
            lines.append("二进制：\(cli.binaryName)（未检测到）")
        }
        if let cfg = cli.configPath, cli.hasConfigDir {
            lines.append("配置目录：\(cfg)")
        } else {
            lines.append("配置目录：未检测到")
        }
        return lines.joined(separator: "\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: hasLiveQuota ? 7 : 5) {
            topLine

            if let snapshot, hasLiveQuota {
                QuotaPopoverSnapshotDetails(snapshot: snapshot, nowMs: nowMs, isStale: isStale)
            } else if cli.isInstalled {
                unconfiguredHintLine
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, hasLiveQuota ? 9 : 7.5)
        .modifier(WorkbenchSolidCard(cornerRadius: 8))
        .help(hoverHelpText)
    }

    private var topLine: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(statusDotTint)
                .frame(width: 6, height: 6)
                .accessibilityHidden(true)

            Text(verbatim: QuotaFooterFormatting.enginePopoverLabel(cli.canonicalAgentKind))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(MonitorColor.text)
                .lineLimit(1)

            if let version = cli.version, !version.isEmpty {
                Text(verbatim: version)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(AirTTYPalette.Ink.tertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            if let snapshot, hasLiveQuota, !snapshot.modelName.isEmpty {
                Text(verbatim: snapshot.modelName)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(AirTTYPalette.Ink.tertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 4)

            if let snapshot, hasLiveQuota {
                if isStale {
                    statusPill("已过期", tint: MonitorColor.copper, fill: MonitorColor.copper.opacity(0.14))
                }
                if snapshot.source == .terminalRateLimit && !snapshot.hasRateLimitWindows {
                    statusPill("限额提示", tint: MonitorColor.coral, fill: MonitorColor.coral.opacity(0.14))
                }
                statusPill(
                    QuotaFooterFormatting.provenanceLabel(for: snapshot),
                    tint: MonitorColor.secondary,
                    fill: AirTTYPalette.Surface.subtleFill
                )
            } else {
                statusPill("已安装 · 未配置额度", tint: MonitorColor.secondary, fill: AirTTYPalette.Surface.subtleFill)
            }
        }
    }

    private var unconfiguredHintLine: some View {
        HStack(spacing: 6) {
            switch cli.quotaSupport {
            case .officialHook:
                Text("需配置 statusLine hook")
                    .font(.system(size: 10))
                    .foregroundStyle(AirTTYPalette.Ink.tertiary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                Button(action: onCopyClaudeHook) {
                    HStack(spacing: 3) {
                        Image(systemName: copiedClaudeHook ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10, weight: .medium))
                        Text(copiedClaudeHook ? "已复制" : "复制 hook")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .foregroundStyle(copiedClaudeHook ? MonitorColor.mint : MonitorColor.secondary)
                    .padding(.horizontal, 6)
                    .frame(height: 20)
                }
                .buttonStyle(WorkbenchPressableStyle(cornerRadius: 4, minHeight: 20))
                .help("复制官方 Claude Code statusLine 配置命令（完整说明见 设置 → AI 与续跑）")

                if let onOpenAutonomySettings {
                    Button(action: onOpenAutonomySettings) {
                        Text("AI 与续跑")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(MonitorColor.secondary)
                            .padding(.horizontal, 5)
                            .frame(height: 20)
                    }
                    .buttonStyle(WorkbenchPressableStyle(cornerRadius: 4, minHeight: 20))
                    .help("打开 设置 → AI 与续跑")
                }

            case .autoLocalLog:
                Text("自动尾读日志")
                    .font(.system(size: 10))
                    .foregroundStyle(AirTTYPalette.Ink.tertiary)
                Text(verbatim: "~/.codex/sessions")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(AirTTYPalette.Ink.tertiary.opacity(0.85))
                    .lineLimit(1)
                Spacer(minLength: 0)

            case .terminalBannerOnly:
                Text("终端限额自动识别")
                    .font(.system(size: 10))
                    .foregroundStyle(AirTTYPalette.Ink.tertiary)
                Spacer(minLength: 0)
            }
        }
    }

    private func statusPill(_ text: String, tint: Color, fill: Color) -> some View {
        Text(verbatim: text)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(tint)
            .lineLimit(1)
            .padding(.horizontal, 5.5)
            .padding(.vertical, 1.5)
            .background(fill, in: Capsule())
            .fixedSize()
    }
}

/// Shared dual-window (`5小时窗口` + `本周窗口`) **remaining %** progress bars & token/cost row.
struct QuotaPopoverSnapshotDetails: View {
    let snapshot: AgentQuotaSnapshot
    let nowMs: Int64
    let isStale: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let fiveHour = snapshot.fiveHour {
                windowBarRow(title: "5小时窗口", window: fiveHour)
            }
            if let weekly = snapshot.weekly {
                windowBarRow(title: "本周窗口", window: weekly)
            }

            if snapshot.contextUsedTokens != nil || snapshot.sessionCostUSD != nil {
                HStack(spacing: 10) {
                    if let tokens = snapshot.formattedTokenUsage() {
                        HStack(spacing: 3) {
                            Text("上下文")
                                .foregroundStyle(AirTTYPalette.Ink.tertiary)
                            Text(verbatim: tokens)
                                .monospacedDigit()
                                .foregroundStyle(MonitorColor.secondary)
                        }
                    }
                    if let cost = snapshot.sessionCostUSD {
                        HStack(spacing: 3) {
                            Text("本次费用")
                                .foregroundStyle(AirTTYPalette.Ink.tertiary)
                            Text(verbatim: String(format: "$%.2f", locale: Locale(identifier: "en_US_POSIX"), cost))
                                .monospacedDigit()
                                .foregroundStyle(MonitorColor.secondary)
                        }
                    }
                    Spacer()
                }
                .font(.system(size: 10))
                .padding(.top, 1)
            }
        }
    }

    private func windowBarRow(title: String, window: AgentQuotaWindow) -> some View {
        let tier = QuotaRemainingTier.classify(remainingPercent: window.remainingPercent)
        let countdown = QuotaFooterFormatting.compactCountdown(window, nowUnixMs: nowMs)
        let clock = QuotaFooterFormatting.localClockText(unixMs: window.resetAtUnixMs)
        let resetDetail: String? = {
            switch (countdown, clock) {
            case let (cd?, clk?): return "\(cd) · \(clk) 重置"
            case let (cd?, nil): return "\(cd) 后重置"
            case let (nil, clk?): return "\(clk) 重置"
            default: return nil
            }
        }()

        return VStack(alignment: .leading, spacing: 3.5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(MonitorColor.secondary)

                Text(verbatim: "剩 \(window.remainingPercent)%")
                    .font(.system(size: 11, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(isStale ? MonitorColor.secondary : tier.tint)

                Text(verbatim: "已用 \(window.usedPercent)%")
                    .font(.system(size: 10))
                    .monospacedDigit()
                    .foregroundStyle(AirTTYPalette.Ink.tertiary)

                Spacer(minLength: 4)

                if let resetDetail {
                    Text(verbatim: resetDetail)
                        .font(.system(size: 10))
                        .monospacedDigit()
                        .foregroundStyle(AirTTYPalette.Ink.tertiary)
                        .lineLimit(1)
                }
            }

            GeometryReader { geo in
                let fraction = min(1.0, max(0.0, window.remainingFraction))
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(AirTTYPalette.Surface.subtleFill)
                    Capsule()
                        .fill(isStale ? AirTTYPalette.Ink.tertiary.opacity(0.6) : tier.tint)
                        .frame(width: fraction <= 0 ? 0 : max(4, geo.size.width * fraction))
                }
            }
            .frame(height: 6)
        }
    }
}
