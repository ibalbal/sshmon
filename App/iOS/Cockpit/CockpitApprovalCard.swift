import SSHMonCore
import SwiftUI

/// High-signal approval card for `CockpitInboxView`.
/// - Tier B (`AI_APPROVAL`): inline `[拒绝]`, `[允许本次]`, and `[回复]`.
/// - Tier C (`AI_APPROVAL_HIGH_RISK`): ONLY `[拒绝]` and `[查看全文确认]` (no inline approve!).
struct CockpitApprovalCard: View {
    let item: CockpitApprovalItem
    let isSubmitting: Bool
    let onDeny: () -> Void
    let onApproveOnce: () -> Void
    let onQuickReply: () -> Void
    let onOpenDetail: () -> Void

    private var accentColor: Color {
        item.isHighRisk ? MobilePalette.coral : MobilePalette.amber
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: item.isHighRisk ? "exclamationmark.shield.fill" : "checkmark.shield.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(accentColor)

                Text(item.isHighRisk ? "高危审批" : "待确认审批")
                    .font(MobileType.subheadlineStrong)
                    .foregroundStyle(accentColor)

                if let branch = item.branch, !branch.isEmpty {
                    Text(branch)
                        .font(MobileType.monoMicro)
                        .foregroundStyle(MobilePalette.text)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(MobilePalette.elevated, in: Capsule())
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                ApprovalCountdownPill(expiresAt: item.expiresAt)
            }

            HStack(spacing: 6) {
                Text("@\(item.nodeName)")
                    .font(MobileType.captionStrong)
                    .foregroundStyle(MobilePalette.text)
                Text("· \(item.agentDisplayName) · \(item.tierLabel)")
                    .font(MobileType.caption)
                    .foregroundStyle(MobilePalette.secondary)
                    .lineLimit(1)
            }

            Button(action: onOpenDetail) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("$ \(item.commandPreviewRedacted)")
                        .font(MobileType.monoFootnote)
                        .foregroundStyle(MobilePalette.text)
                        .lineLimit(item.isHighRisk ? 2 : 3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let path = item.targetPath, !path.isEmpty {
                        Text(path)
                            .font(MobileType.monoMicro)
                            .foregroundStyle(MobilePalette.muted)
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("查看审批命令全文")

            actionRow
        }
        .padding(14)
        .serverCard(border: item.isHighRisk ? MobilePalette.coral.opacity(0.32) : MobilePalette.attentionBorder)
        .opacity(isSubmitting ? 0.65 : 1.0)
        .disabled(isSubmitting)
    }

    @ViewBuilder
    private var actionRow: some View {
        if item.isHighRisk {
            HStack(spacing: 8) {
                Button(role: .destructive, action: onDeny) {
                    Text("拒绝")
                        .font(MobileType.footnoteBold)
                        .frame(minWidth: 72, minHeight: 40)
                        .background(MobilePalette.coral.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .foregroundStyle(MobilePalette.coral)
                }
                .buttonStyle(PressableButtonStyle())

                Button(action: onOpenDetail) {
                    HStack(spacing: 6) {
                        Image(systemName: "doc.text.magnifyingglass")
                            .font(.system(size: 12.5, weight: .semibold))
                        Text("查看全文确认")
                            .font(MobileType.footnoteBold)
                    }
                    .frame(maxWidth: .infinity, minHeight: 40)
                    .background(MobilePalette.coral, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .foregroundStyle(Color.white)
                }
                .buttonStyle(PressableButtonStyle())
            }
        } else {
            HStack(spacing: 8) {
                Button(role: .destructive, action: onDeny) {
                    Text("拒绝")
                        .font(MobileType.footnoteBold)
                        .frame(minWidth: 62, minHeight: 40)
                        .background(MobilePalette.coral.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .foregroundStyle(MobilePalette.coral)
                }
                .buttonStyle(PressableButtonStyle())

                Button(action: onApproveOnce) {
                    HStack(spacing: 5) {
                        if isSubmitting {
                            ProgressView().controlSize(.mini).tint(.white)
                        }
                        Text("允许本次")
                            .font(MobileType.footnoteBold)
                    }
                    .frame(maxWidth: .infinity, minHeight: 40)
                    .background(MobilePalette.ctaFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .foregroundStyle(MobilePalette.ctaForeground)
                }
                .buttonStyle(PressableButtonStyle())

                Button(action: onQuickReply) {
                    Text("回复")
                        .font(MobileType.footnoteStrong)
                        .frame(minWidth: 56, minHeight: 40)
                        .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .foregroundStyle(MobilePalette.text)
                }
                .buttonStyle(PressableButtonStyle())
            }
        }
    }
}

/// Isolated 1-second countdown pill so parent inbox list never re-evaluates on every tick.
struct ApprovalCountdownPill: View {
    let expiresAt: Date

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.0)) { context in
            let remaining = max(0, Int(ceil(expiresAt.timeIntervalSince(context.date))))
            let urgent = remaining <= 60
            Text(formatRemaining(remaining))
                .font(MobileType.monoMicro)
                .monospacedDigit()
                .foregroundStyle(urgent ? MobilePalette.coral : MobilePalette.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    (urgent ? MobilePalette.coral : MobilePalette.muted).opacity(0.12),
                    in: Capsule()
                )
        }
    }

    private func formatRemaining(_ seconds: Int) -> String {
        if seconds <= 0 { return "已过期" }
        let mins = seconds / 60
        let secs = seconds % 60
        return String(format: "%d:%02d", mins, secs)
    }
}
