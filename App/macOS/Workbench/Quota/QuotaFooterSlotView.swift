import Foundation
import SSHMonCore
import SwiftUI

/// Color severity tier derived strictly from **remaining** quota percentage (`0...100`).
enum QuotaRemainingTier: Equatable, Sendable {
    case healthy // > 30% -> MonitorColor.mint
    case warning // 1...30% -> MonitorColor.copper
    case exhausted // 0% -> MonitorColor.coral

    static func classify(remainingPercent: Int) -> QuotaRemainingTier {
        if remainingPercent <= 0 { return .exhausted }
        if remainingPercent <= 30 { return .warning }
        return .healthy
    }

    var tint: Color {
        switch self {
        case .healthy: return MonitorColor.mint
        case .warning: return MonitorColor.copper
        case .exhausted: return MonitorColor.coral
        }
    }
}

/// Deterministic formatting helpers for dual-window (`5h` + `周`) **remaining %** display.
enum QuotaFooterFormatting {
    static func engineName(_ kind: CanonicalAgentKind) -> String {
        switch kind {
        case .claude: return "Claude"
        case .codex: return "Codex"
        case .gemini: return "Gemini"
        case .agy: return "agy"
        case .opencode: return "OpenCode"
        case .other, .none: return "Agent"
        }
    }

    static func engineShortInitial(_ kind: CanonicalAgentKind) -> String {
        switch kind {
        case .claude: return "C"
        case .codex: return "X"
        case .gemini: return "G"
        case .agy: return "A"
        case .opencode: return "O"
        case .other, .none: return "A"
        }
    }

    static func provenanceLabel(for snapshot: AgentQuotaSnapshot) -> String {
        switch snapshot.source {
        case .cliStatusLine: return "statusLine"
        case .officialHook: return "official hook"
        case .localSessionLog, .remoteSessionLog: return "session log"
        case .terminalUsage: return "/usage"
        case .terminalRateLimit: return "rate limit"
        case .unknown:
            return snapshot.sourceLabel.isEmpty ? "unknown" : snapshot.sourceLabel
        }
    }

    static func localClockText(unixMs: Int64?, timeZone: TimeZone = .current) -> String? {
        guard let unixMs, unixMs > 0 else { return nil }
        let date = Date(timeIntervalSince1970: TimeInterval(unixMs) / 1000.0)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        let cal = Calendar.current
        if cal.isDateInToday(date) {
            formatter.dateFormat = "HH:mm"
        } else {
            formatter.dateFormat = "M/d HH:mm"
        }
        return formatter.string(from: date)
    }

    static func compactCountdown(_ window: AgentQuotaWindow, nowUnixMs: Int64) -> String? {
        guard let raw = window.formattedResetCountdown(nowUnixMs: nowUnixMs) else { return nil }
        return raw == "now" ? "即将" : raw
    }

    /// Medium single-line label: `"C 5h 62% · 周 78%"`.
    static func mediumSummary(_ snapshot: AgentQuotaSnapshot) -> String {
        let initial = engineShortInitial(snapshot.agentKind)
        if let badge = snapshot.compactDualWindowBadgeText(weeklyLabel: "周") {
            return "\(initial) \(badge)"
        }
        return "\(initial) \(snapshot.shortBadgeText)"
    }

    /// Narrow single-line label (`760pt` window): `"5h 62% · 周 78%"`.
    static func narrowSummary(_ snapshot: AgentQuotaSnapshot) -> String {
        snapshot.compactDualWindowBadgeText(weeklyLabel: "周") ?? snapshot.shortBadgeText
    }
}

/// Clickable `26pt` bottom status-bar dual-window (`5h` + `周`) **remaining %** quota readout
/// with 3-tier horizontal `ViewThatFits` folding and native macOS `.popover`.
struct QuotaFooterSlotView: View {
    let primarySnapshot: AgentQuotaSnapshot?
    let allSnapshots: [AgentQuotaSnapshot]
    let isRefreshing: Bool
    let activeBot: WorkbenchBot?
    let globalDefaults: GlobalAutonomyDefaults
    let suggestedAlternateEngine: String?
    @Binding var isPopoverPresented: Bool
    let onRefresh: () -> Void
    let onChangeBotQuotaStrategy: ((QuotaExhaustedStrategy?) -> Void)?
    let onSwitchBotEngineNow: ((String) -> Void)?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let nowMs = Int64((context.date.timeIntervalSince1970 * 1000.0).rounded())
            Button {
                isPopoverPresented.toggle()
            } label: {
                slotContent(nowMs: nowMs)
                    .padding(.horizontal, 5)
                    .frame(height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(WorkbenchPressableStyle(cornerRadius: 4, minHeight: 20))
            .popover(isPresented: $isPopoverPresented, arrowEdge: .top) {
                QuotaPopoverView(
                    snapshots: allSnapshots,
                    isRefreshing: isRefreshing,
                    activeBot: activeBot,
                    globalDefaults: globalDefaults,
                    suggestedAlternateEngine: suggestedAlternateEngine,
                    now: context.date,
                    onRefresh: onRefresh,
                    onChangeBotQuotaStrategy: onChangeBotQuotaStrategy,
                    onSwitchBotEngineNow: onSwitchBotEngineNow
                )
            }
            .help(tooltipText)
            .accessibilityLabel(accessibilityText)
        }
    }

    @ViewBuilder
    private func slotContent(nowMs: Int64) -> some View {
        if let snap = primarySnapshot, snap.hasRateLimitWindows {
            let lowest = snap.lowestWindowRemainingPercent ?? 100
            let isStale = snap.isStale(nowUnixMs: nowMs)
            ViewThatFits(in: .horizontal) {
                wideRow(snap, nowMs: nowMs, isStale: isStale)
                mediumRow(snap, lowest: lowest, isStale: isStale)
                narrowRow(snap, lowest: lowest, isStale: isStale)
            }
            .lineLimit(1)
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 3) {
                    Text("额度")
                        .foregroundStyle(AirTTYPalette.Ink.tertiary)
                    Text(verbatim: "—")
                        .foregroundStyle(AirTTYPalette.Ink.tertiary)
                }
                .font(.system(size: 10.5))
                .fixedSize(horizontal: true, vertical: false)

                Color.clear.frame(width: 1, height: 1)
            }
        }
    }

    private func wideRow(_ snap: AgentQuotaSnapshot, nowMs: Int64, isStale: Bool) -> some View {
        HStack(spacing: 5) {
            Text(verbatim: QuotaFooterFormatting.engineName(snap.agentKind))
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(MonitorColor.secondary)

            if let h = snap.fiveHour {
                windowPillSegment(label: "5h", window: h, nowMs: nowMs, showBar: true, isStale: isStale)
            }
            if snap.fiveHour != nil && snap.weekly != nil {
                Text(verbatim: "·")
                    .foregroundStyle(AirTTYPalette.Ink.tertiary.opacity(0.65))
            }
            if let w = snap.weekly {
                windowPillSegment(label: "周", window: w, nowMs: nowMs, showBar: true, isStale: isStale)
            }
        }
        .opacity(isStale ? 0.72 : 1.0)
        .fixedSize(horizontal: true, vertical: false)
    }

    private func mediumRow(_ snap: AgentQuotaSnapshot, lowest: Int, isStale: Bool) -> some View {
        HStack(spacing: 4) {
            Text(verbatim: QuotaFooterFormatting.engineShortInitial(snap.agentKind))
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(MonitorColor.secondary)
            compactWindowText(snap, lowest: lowest)
        }
        .opacity(isStale ? 0.72 : 1.0)
        .fixedSize(horizontal: true, vertical: false)
    }

    private func narrowRow(_ snap: AgentQuotaSnapshot, lowest: Int, isStale: Bool) -> some View {
        compactWindowText(snap, lowest: lowest)
            .opacity(isStale ? 0.72 : 1.0)
            .fixedSize(horizontal: true, vertical: false)
    }

    private func compactWindowText(_ snap: AgentQuotaSnapshot, lowest: Int) -> some View {
        HStack(spacing: 4) {
            if let h = snap.fiveHour {
                HStack(spacing: 2) {
                    Text(verbatim: "5h")
                        .foregroundStyle(AirTTYPalette.Ink.tertiary)
                    Text(verbatim: "\(h.remainingPercent)%")
                        .fontWeight(.medium)
                        .foregroundStyle(QuotaRemainingTier.classify(remainingPercent: h.remainingPercent).tint)
                }
            }
            if snap.fiveHour != nil && snap.weekly != nil {
                Text(verbatim: "·")
                    .foregroundStyle(AirTTYPalette.Ink.tertiary.opacity(0.65))
            }
            if let w = snap.weekly {
                HStack(spacing: 2) {
                    Text(verbatim: "周")
                        .foregroundStyle(AirTTYPalette.Ink.tertiary)
                    Text(verbatim: "\(w.remainingPercent)%")
                        .fontWeight(.medium)
                        .foregroundStyle(QuotaRemainingTier.classify(remainingPercent: w.remainingPercent).tint)
                }
            }
        }
        .font(.system(size: 10.5))
        .monospacedDigit()
    }

    private func windowPillSegment(
        label: String,
        window: AgentQuotaWindow,
        nowMs: Int64,
        showBar: Bool,
        isStale: Bool
    ) -> some View {
        let tier = QuotaRemainingTier.classify(remainingPercent: window.remainingPercent)
        let countdown = QuotaFooterFormatting.compactCountdown(window, nowUnixMs: nowMs)
        return HStack(spacing: 3.5) {
            Text(verbatim: label)
                .font(.system(size: 10.5))
                .foregroundStyle(AirTTYPalette.Ink.tertiary)
            if showBar {
                miniPillBar(fraction: window.remainingFraction, tint: tier.tint)
            }
            Text(verbatim: "\(window.remainingPercent)%")
                .font(.system(size: 10.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(isStale ? MonitorColor.secondary : tier.tint)
            if let countdown {
                Text(verbatim: "(\(countdown))")
                    .font(.system(size: 10))
                    .monospacedDigit()
                    .foregroundStyle(AirTTYPalette.Ink.tertiary)
            }
        }
    }

    private func miniPillBar(fraction: Double, tint: Color) -> some View {
        let clamped = min(1.0, max(0.0, fraction))
        return ZStack(alignment: .leading) {
            Capsule()
                .fill(AirTTYPalette.Surface.subtleFill)
                .frame(width: 24, height: 5)
            Capsule()
                .fill(tint)
                .frame(width: clamped <= 0 ? 0 : max(3, 24 * clamped), height: 5)
        }
        .accessibilityHidden(true)
    }

    private var tooltipText: String {
        guard let snap = primarySnapshot else {
            return "暂未采集到 Agent 额度 · 点击查看配置说明"
        }
        return "\(QuotaFooterFormatting.engineName(snap.agentKind)) 剩余额度：\(QuotaFooterFormatting.narrowSummary(snap))（点击查看全部引擎详情）"
    }

    private var accessibilityText: String {
        guard let snap = primarySnapshot else { return "Agent 额度暂无数据" }
        var parts = [QuotaFooterFormatting.engineName(snap.agentKind)]
        if let h = snap.fiveHour { parts.append("5小时剩余 \(h.remainingPercent)%") }
        if let w = snap.weekly { parts.append("本周剩余 \(w.remainingPercent)%") }
        return parts.joined(separator: "，")
    }
}
