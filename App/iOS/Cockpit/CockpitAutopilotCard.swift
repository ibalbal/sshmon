import SSHMonCore
import SwiftUI

/// Unified `AirTTY Autopilot` acceptance summary card displaying goal, subtask progress,
/// self-heal retries, test pass pill, diff stat, and `[看Diff]` / `[钻终端]` / `[确认交付]` actions.
struct CockpitAutopilotCard: View {
    let summary: CockpitAutopilotSummary
    let onInspectDiff: () -> Void
    let onOpenTerminal: () -> Void
    let onConfirmDelivery: () -> Void

    @State private var confirmHaptic = 0

    private let outerRadius: CGFloat = 20
    private let cardPadding: CGFloat = 12

    private var innerRadius: CGFloat {
        CGFloat(AirTTYDesignTokens.concentricInnerRadius(outer: outerRadius, padding: cardPadding, minimum: 8))
    }

    private var statusMeta: (icon: String, label: String, color: Color) {
        switch summary.status {
        case .readyForAcceptance:
            return ("checkmark.seal.fill", "Autopilot 验收", MobilePalette.pulse)
        case .needsAttention:
            return ("exclamationmark.triangle.fill", "自愈耗尽 · 待介入", MobilePalette.amber)
        case .running:
            return ("sparkles", "Autopilot 执行中", MobilePalette.cyan)
        case .delivered:
            return ("checkmark.circle.fill", "已确认交付", MobilePalette.secondary)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: statusMeta.icon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(statusMeta.color)
                Text(statusMeta.label)
                    .font(MobileType.captionStrong)
                    .foregroundStyle(statusMeta.color)
                Text("· \(summary.branch)")
                    .font(MobileType.monoMicro)
                    .foregroundStyle(MobilePalette.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text("@\(summary.nodeName)")
                    .font(MobileType.monoMicro)
                    .foregroundStyle(MobilePalette.muted)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(MobilePalette.elevated, in: Capsule())
            }

            Text(summary.goal)
                .font(MobileType.subheadlineStrong)
                .foregroundStyle(MobilePalette.text)
                .lineLimit(2)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    metricPill("\(summary.subtasksPassed)/\(summary.subtasksTotal) 子任务", tint: MobilePalette.text)
                    metricPill("自愈 \(summary.selfHealCount) 次", tint: summary.selfHealCount > 0 ? MobilePalette.cyan : MobilePalette.secondary)
                    if summary.testsTotal > 0 {
                        let mark = summary.allTestsPassed ? "✓" : "!"
                        metricPill(
                            "\(summary.testsPassed)/\(summary.testsTotal) \(mark)",
                            tint: summary.allTestsPassed ? MobilePalette.pulse : MobilePalette.amber
                        )
                    }
                    if summary.additions > 0 || summary.deletions > 0 {
                        metricPill(summary.diffStatText, tint: MobilePalette.accentText)
                    }
                }
            }

            if summary.autoApprovedCount > 0 {
                Text("分级策略已自动放行 \(summary.autoApprovedCount) 项常规操作 · 变更 \(summary.filesChanged.count) 个文件")
                    .font(MobileType.caption)
                    .monospacedDigit()
                    .foregroundStyle(MobilePalette.secondary)
                    .lineLimit(1)
            }

            HStack(spacing: 8) {
                Button(action: onInspectDiff) {
                    Text("看Diff")
                        .font(MobileType.footnoteStrong)
                        .frame(maxWidth: .infinity, minHeight: MobileMetrics.minTapSize)
                        .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: innerRadius, style: .continuous))
                        .foregroundStyle(MobilePalette.text)
                }
                .buttonStyle(PressableButtonStyle())

                Button(action: onOpenTerminal) {
                    Text("钻终端")
                        .font(MobileType.footnoteStrong)
                        .frame(maxWidth: .infinity, minHeight: MobileMetrics.minTapSize)
                        .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: innerRadius, style: .continuous))
                        .foregroundStyle(MobilePalette.text)
                }
                .buttonStyle(PressableButtonStyle())

                if summary.status != .delivered {
                    Button {
                        confirmHaptic += 1
                        onConfirmDelivery()
                    } label: {
                        Text("确认交付")
                            .font(MobileType.footnoteBold)
                            .frame(maxWidth: .infinity, minHeight: MobileMetrics.minTapSize)
                            .background(MobilePalette.pulse, in: RoundedRectangle(cornerRadius: innerRadius, style: .continuous))
                            .foregroundStyle(MobilePalette.onPulse)
                    }
                    .buttonStyle(PressableButtonStyle())
                    .disabled(summary.status == .running)
                    .opacity(summary.status == .running ? 0.5 : 1.0)
                }
            }
        }
        .padding(cardPadding)
        .serverCard(
            cornerRadius: outerRadius,
            border: summary.status == .needsAttention ? MobilePalette.attentionBorder : nil
        )
        .sensoryFeedback(.success, trigger: confirmHaptic)
    }

    private func metricPill(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(MobileType.monoMicro)
            .monospacedDigit()
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(tint.opacity(0.11), in: Capsule())
    }
}
