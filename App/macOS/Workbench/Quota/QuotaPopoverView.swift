import Foundation
import SSHMonCore
import SwiftUI

/// Native macOS `.popover` opened from the `26pt` bottom status-bar quota readout.
/// Lists every detected engine (`Claude`, `Codex`, `Gemini`) with `5小时窗口` & `本周窗口`
/// remaining/used % bars, exact reset countdown + local clock time, context tokens + cost,
/// source provenance, stale badge (`> 30m`), and per-Bot policy / quick failover when viewing a Bot.
struct QuotaPopoverView: View {
    let snapshots: [AgentQuotaSnapshot]
    let isRefreshing: Bool
    let activeBot: WorkbenchBot?
    let globalDefaults: GlobalAutonomyDefaults
    let suggestedAlternateEngine: String?
    var now: Date = Date()
    let onRefresh: () -> Void
    let onChangeBotQuotaStrategy: ((QuotaExhaustedStrategy?) -> Void)?
    let onSwitchBotEngineNow: ((String) -> Void)?

    private var nowMs: Int64 {
        Int64((now.timeIntervalSince1970 * 1000.0).rounded())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header

            if snapshots.isEmpty {
                emptyExplanationCard
            } else {
                VStack(spacing: 8) {
                    ForEach(snapshots, id: \.agentKind) { snapshot in
                        engineCard(snapshot)
                    }
                }
            }

            if let bot = activeBot {
                AirTTYPalette.Border.divider.frame(height: 0.75)
                botPolicySection(bot)
            }
        }
        .padding(14)
        .frame(width: 376)
        .background(AirTTYPalette.Surface.canvas)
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

            Button(action: onRefresh) {
                HStack(spacing: 4) {
                    if isRefreshing {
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
            .disabled(isRefreshing)
            .help("重新读取本地 Codex 日志并刷新守护进程缓存")
            .accessibilityLabel("刷新额度数据")
        }
    }

    private func engineCard(_ snap: AgentQuotaSnapshot) -> some View {
        let stale = snap.isStale(nowUnixMs: nowMs)
        let provenance = QuotaFooterFormatting.provenanceLabel(for: snap)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(verbatim: QuotaFooterFormatting.engineName(snap.agentKind))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(MonitorColor.text)

                if !snap.modelName.isEmpty {
                    Text(verbatim: snap.modelName)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(AirTTYPalette.Ink.tertiary)
                        .lineLimit(1)
                        .truncationMode(.tail)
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

                Text(verbatim: provenance)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(AirTTYPalette.Ink.tertiary)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 1)
                    .background(AirTTYPalette.Surface.subtleFill, in: Capsule())
            }

            if let fiveHour = snap.fiveHour {
                windowBarRow(title: "5小时窗口", window: fiveHour, isStale: stale)
            }
            if let weekly = snap.weekly {
                windowBarRow(title: "本周窗口", window: weekly, isStale: stale)
            }

            if snap.contextUsedTokens != nil || snap.sessionCostUSD != nil {
                HStack(spacing: 10) {
                    if let tokens = snap.formattedTokenUsage() {
                        HStack(spacing: 3) {
                            Text("上下文")
                                .foregroundStyle(AirTTYPalette.Ink.tertiary)
                            Text(verbatim: tokens)
                                .monospacedDigit()
                                .foregroundStyle(MonitorColor.secondary)
                        }
                    }
                    if let cost = snap.sessionCostUSD {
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
        .padding(10)
        .modifier(WorkbenchSolidCard(cornerRadius: 8))
    }

    private func windowBarRow(title: String, window: AgentQuotaWindow, isStale: Bool) -> some View {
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

        return VStack(alignment: .leading, spacing: 4) {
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
                Text("• 任意引擎：在终端内执行 /usage 或遇到限流提示时自动被动解析")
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
                case .manual: return "跟随默认 (暂不续跑)"
                }
            }
            switch effective.quotaStrategy {
            case .sameEngineResume: return "同引擎到点自动续跑"
            case .failoverChain: return "自动切备用引擎"
            case .manual: return "暂不续跑 (手动)"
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
                    strategyItem("自动切备用引擎", strategy: .failoverChain, current: bot.policy.quotaStrategy)
                    strategyItem("暂不续跑 (手动)", strategy: .manual, current: bot.policy.quotaStrategy)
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
        Button {
            onChangeBotQuotaStrategy?(strategy)
        } label: {
            HStack {
                Text(verbatim: title)
                if current == strategy { Image(systemName: "checkmark") }
            }
        }
    }
}
