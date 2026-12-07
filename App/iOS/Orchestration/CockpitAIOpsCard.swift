import SSHMonCore
import SwiftUI

/// Compact read-only AIOps triage diagnostic card for `CockpitInboxView` and host detail.
/// Strictly labeled read-only; all remediation commands enforce `requiresEd25519Approval == true`.
struct CockpitAIOpsCard: View {
    let card: AIOpsDiagnosticCard
    let onOpenDetail: () -> Void

    private let outerRadius: CGFloat = 20
    private let cardPadding: CGFloat = 12

    private var innerRadius: CGFloat {
        CGFloat(AirTTYDesignTokens.concentricInnerRadius(outer: outerRadius, padding: cardPadding, minimum: 8))
    }

    private var confidencePercent: Int {
        Int((min(1.0, max(0.0, card.confidence)) * 100.0).rounded())
    }

    private var confidenceTint: Color {
        if confidencePercent >= 80 { return MobilePalette.pulse }
        if confidencePercent >= 50 { return MobilePalette.amber }
        return MobilePalette.secondary
    }

    private var durationText: String {
        let secs = Double(max(0, card.durationMs)) / 1000.0
        return String(format: "%.1fs", secs)
    }

    var body: some View {
        Button(action: onOpenDetail) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Label("只读受限", systemImage: "lock.shield.fill")
                        .font(MobileType.monoMicro)
                        .foregroundStyle(MobilePalette.cyan)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(MobilePalette.cyan.opacity(0.13), in: Capsule())

                    Text(verbatim: "@\(card.nodeId)")
                        .font(MobileType.captionStrong)
                        .foregroundStyle(MobilePalette.text)
                        .lineLimit(1)

                    if !card.metricKind.isEmpty {
                        Text(verbatim: "· \(card.metricKind)")
                            .font(MobileType.monoMicro)
                            .foregroundStyle(MobilePalette.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)

                    Text("置信 \(confidencePercent)%")
                        .font(MobileType.monoMicro)
                        .monospacedDigit()
                        .foregroundStyle(confidenceTint)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(confidenceTint.opacity(0.12), in: Capsule())
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("现象摘要")
                        .font(MobileType.micro)
                        .foregroundStyle(MobilePalette.muted)
                    Text(verbatim: card.summaryRedacted)
                        .font(MobileType.subheadlineStrong)
                        .foregroundStyle(MobilePalette.text)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                }

                if !card.suspectedRootCause.isEmpty {
                    Text(verbatim: card.suspectedRootCause)
                        .font(MobileType.caption)
                        .foregroundStyle(MobilePalette.secondary)
                        .lineLimit(2)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            MobilePalette.elevated,
                            in: RoundedRectangle(cornerRadius: innerRadius, style: .continuous)
                        )
                }

                HStack(spacing: 8) {
                    Text("\(card.toolRoundsUsed)/\(AIOpsBotConfig.maxToolRoundsCap) 轮 · \(durationText)")
                        .font(MobileType.monoMicro)
                        .monospacedDigit()
                        .foregroundStyle(MobilePalette.muted)

                    Spacer(minLength: 4)

                    if !card.suggestedFixCommands.isEmpty {
                        Text("\(card.suggestedFixCommands.count) 条建议 · 需 Ed25519 审批")
                            .font(MobileType.monoMicro)
                            .monospacedDigit()
                            .foregroundStyle(MobilePalette.amber)
                    }

                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(MobilePalette.muted)
                }
            }
            .padding(cardPadding)
            .serverCard(cornerRadius: outerRadius)
            .contentShape(Rectangle())
        }
        .buttonStyle(BentoCardPressStyle())
    }
}
