import SSHMonCore
import SwiftUI

/// Pure formatting for the compact Agent context / quota pill (unit-tested in verification Check 20).
enum AgentQuotaPillFormatter {
    struct Content: Equatable {
        let primary: String
        let resetLabel: String?
        let isLow: Bool
    }

    static let lowRemainingThreshold = 20

    /// Returns `nil` when there is no snapshot or it carries no context / cost signal (pill stays hidden).
    static func content(for snapshot: AgentQuotaSnapshot?, nowUnixMs: Int64) -> Content? {
        guard let snapshot else { return nil }
        let primary: String
        var isLow = false
        if let pct = snapshot.remainingPercent {
            primary = String(localized: "上下文剩余 \(pct)%")
            isLow = pct <= lowRemainingThreshold
        } else if let usage = snapshot.formattedTokenUsage() {
            primary = String(localized: "上下文 \(usage)")
        } else if snapshot.sessionCostUSD != nil {
            primary = snapshot.shortBadgeText
        } else {
            return nil
        }
        let reset = snapshot.formattedResetCountdown(nowUnixMs: nowUnixMs).map { countdown in
            countdown == "now" ? String(localized: "额度已重置") : String(localized: "\(countdown) 后重置")
        }
        return Content(primary: primary, resetLabel: reset, isLow: isLow)
    }
}

/// Lightweight capsule showing remaining context % and the rate-limit reset countdown; hidden when `nil`.
struct AgentQuotaPill: View {
    let snapshot: AgentQuotaSnapshot?

    var body: some View {
        if snapshot != nil {
            TimelineView(.periodic(from: .now, by: 60)) { context in
                pill(now: context.date)
            }
        }
    }

    @ViewBuilder
    private func pill(now: Date) -> some View {
        let nowMs = Int64((now.timeIntervalSince1970 * 1000).rounded())
        if let content = AgentQuotaPillFormatter.content(for: snapshot, nowUnixMs: nowMs) {
            let isExhausted = snapshot?.remainingPercent == 0
            let tint = isExhausted ? MobilePalette.coral : (content.isLow ? MobilePalette.amber : MobilePalette.cyan)
            HStack(spacing: 4) {
                Image(systemName: "gauge.with.dots.needle.33percent")
                    .imageScale(.small)
                Text(verbatim: content.primary)
                    .monospacedDigit()
                if let reset = content.resetLabel {
                    Text(verbatim: "· \(reset)")
                        .monospacedDigit()
                        .foregroundStyle(MobilePalette.secondary)
                }
            }
            .font(MobileType.monoMicro)
            .foregroundStyle(tint)
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(tint.opacity(0.12), in: Capsule())
            .accessibilityElement(children: .combine)
        }
    }
}
