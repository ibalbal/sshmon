import Foundation
import SSHMonCore
import SSHMonSSHMac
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

    static func enginePopoverLabel(_ kind: CanonicalAgentKind) -> String {
        switch kind {
        case .claude: return "Claude"
        case .codex: return "Codex"
        case .gemini: return "Gemini"
        case .agy: return "Antigravity (agy)"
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

    static func noQuotaIndicatorText(installedCount: Int) -> String? {
        guard installedCount > 0 else { return nil }
        return "AI \(installedCount) · 待采集"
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
    var detectedCLIs: [DetectedAgentCLI] = []
    let isRefreshing: Bool
    var isProbingCLIs: Bool = false
    var isLocalNode: Bool = true
    var isDemo: Bool = false
    let activeBot: WorkbenchBot?
    let globalDefaults: GlobalAutonomyDefaults
    let suggestedAlternateEngine: String?
    @Binding var isPopoverPresented: Bool
    let onRefresh: () -> Void
    let onChangeBotQuotaStrategy: ((QuotaExhaustedStrategy?) -> Void)?
    let onSwitchBotEngineNow: ((String) -> Void)?
    var onOpenAutonomySettings: (() -> Void)? = nil

    @State private var fallbackLocalCLIs: [DetectedAgentCLI] = []
    @State private var isProbingFallback = false

    private var effectiveDetectedCLIs: [DetectedAgentCLI] {
        if !detectedCLIs.isEmpty { return detectedCLIs }
        if isDemo && isLocalNode { return WorkbenchQuotaCoordinator.demoDetectedCLIs() }
        return isLocalNode ? fallbackLocalCLIs : []
    }

    private var installedCLIs: [DetectedAgentCLI] {
        effectiveDetectedCLIs.filter(\.isInstalled)
    }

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
                    detectedCLIs: effectiveDetectedCLIs,
                    isRefreshing: isRefreshing,
                    isProbingCLIs: isProbingCLIs || isProbingFallback,
                    isLocalNode: isLocalNode,
                    isDemo: isDemo,
                    activeBot: activeBot,
                    globalDefaults: globalDefaults,
                    suggestedAlternateEngine: suggestedAlternateEngine,
                    now: context.date,
                    onRefresh: {
                        onRefresh()
                        if detectedCLIs.isEmpty && isLocalNode && !isDemo {
                            Task { await probeFallbackCLIsIfNeeded(force: true) }
                        }
                    },
                    onChangeBotQuotaStrategy: onChangeBotQuotaStrategy,
                    onSwitchBotEngineNow: onSwitchBotEngineNow,
                    onOpenAutonomySettings: onOpenAutonomySettings
                )
            }
            .help(tooltipText)
            .accessibilityLabel(accessibilityText)
        }
        .task(id: "\(isLocalNode)-\(detectedCLIs.isEmpty)-\(isDemo)") {
            await probeFallbackCLIsIfNeeded(force: false)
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
        } else if let pendingText = QuotaFooterFormatting.noQuotaIndicatorText(installedCount: installedCLIs.count) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) {
                    Circle()
                        .fill(MonitorColor.mint.opacity(0.85))
                        .frame(width: 5, height: 5)
                        .accessibilityHidden(true)
                    Text(verbatim: pendingText)
                        .foregroundStyle(MonitorColor.secondary)
                }
                .font(.system(size: 10.5))
                .monospacedDigit()
                .fixedSize(horizontal: true, vertical: false)

                Text(verbatim: "AI \(installedCLIs.count)")
                    .font(.system(size: 10.5))
                    .monospacedDigit()
                    .foregroundStyle(MonitorColor.secondary)
                    .fixedSize(horizontal: true, vertical: false)

                Color.clear.frame(width: 1, height: 1)
            }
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
        let installedCount = installedCLIs.count
        let total = max(effectiveDetectedCLIs.count, AgentCLICatalog.all.count)
        guard let snap = primarySnapshot, snap.hasRateLimitWindows else {
            if installedCount > 0 {
                let names = installedCLIs
                    .map { QuotaFooterFormatting.engineName($0.canonicalAgentKind) }
                    .joined(separator: "、")
                return "已识别 \(installedCount)/\(total) 个 AI CLI（\(names)）· 尚无实时额度数据，点击查看详情"
            }
            return "暂未采集到 Agent 额度 · 点击查看配置说明"
        }
        let discoveredSuffix = installedCount > 0 ? " · 已识别 \(installedCount)/\(total) AI CLI" : ""
        return "\(QuotaFooterFormatting.enginePopoverLabel(snap.agentKind)) 剩余额度：\(QuotaFooterFormatting.narrowSummary(snap))\(discoveredSuffix)（点击查看全部引擎详情）"
    }

    private var accessibilityText: String {
        guard let snap = primarySnapshot, snap.hasRateLimitWindows else {
            if !installedCLIs.isEmpty {
                return "已识别 \(installedCLIs.count) 个 AI CLI，额度待采集"
            }
            return "Agent 额度暂无数据"
        }
        var parts = [QuotaFooterFormatting.enginePopoverLabel(snap.agentKind)]
        if let h = snap.fiveHour { parts.append("5小时剩余 \(h.remainingPercent)%") }
        if let w = snap.weekly { parts.append("本周剩余 \(w.remainingPercent)%") }
        return parts.joined(separator: "，")
    }

    private func probeFallbackCLIsIfNeeded(force: Bool) async {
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
