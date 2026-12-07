import SSHMonCore
import SwiftUI

/// Shared semantic status labels, SF Symbols, and colors aligned across macOS & iOS (`apple-design-polish-spec` §B).
enum DAGStatusStyle {
    static func nodeMeta(_ status: DAGNodeStatus) -> (icon: String, label: LocalizedStringKey, color: Color) {
        switch status {
        case .passed: return ("checkmark.circle.fill", "已通过", MobilePalette.pulse)
        case .running: return ("bolt.horizontal.fill", "运行中", MobilePalette.accentText)
        case .waitingGate: return ("questionmark.diamond.fill", "待决策门", MobilePalette.amber)
        case .failed: return ("xmark.octagon.fill", "失败", MobilePalette.coral)
        case .needsAttention: return ("exclamationmark.triangle.fill", "待介入", MobilePalette.amber)
        case .queued: return ("clock.fill", "排队中", MobilePalette.cyan)
        case .skipped: return ("forward.fill", "已跳过", MobilePalette.muted)
        case .pending: return ("circle.dotted", "等待上游", MobilePalette.muted)
        }
    }

    static func runMeta(_ status: DAGRunStatus) -> (icon: String, label: LocalizedStringKey, color: Color) {
        switch status {
        case .passed, .completed: return ("checkmark.seal.fill", "编排完成", MobilePalette.pulse)
        case .running, .planning: return ("point.3.connected.trianglepath.dotted", "DAG 运行中", MobilePalette.accentText)
        case .waitingGate: return ("questionmark.diamond.fill", "等待决策门", MobilePalette.amber)
        case .needsAttention: return ("exclamationmark.triangle.fill", "需要关注", MobilePalette.amber)
        case .failed: return ("xmark.octagon.fill", "执行失败", MobilePalette.coral)
        case .canceled: return ("slash.circle", "已取消", MobilePalette.muted)
        case .pending: return ("circle.dotted", "准备中", MobilePalette.muted)
        }
    }

    static func progress(for run: DAGRunRecord) -> (passed: Int, total: Int, fraction: Double) {
        let total = max(1, run.nodes.count)
        let passed = run.nodes.filter { $0.status == .passed }.count
        return (passed, run.nodes.count, min(1.0, max(0.0, Double(passed) / Double(total))))
    }
}

/// Compact cross-machine DAG orchestration summary card for `CockpitInboxView` and `CockpitTerminalsView`.
struct CockpitDAGProgressCard: View {
    let run: DAGRunRecord
    let onTap: () -> Void

    private var stats: (passed: Int, total: Int, fraction: Double) {
        DAGStatusStyle.progress(for: run)
    }

    private var meta: (icon: String, label: LocalizedStringKey, color: Color) {
        DAGStatusStyle.runMeta(run.status)
    }

    private var activeNode: DAGNodeRecord? {
        run.nodes.first(where: { $0.status == .waitingGate })
            ?? run.nodes.first(where: { $0.status == .running })
            ?? run.nodes.first(where: { $0.status == .failed || $0.status == .needsAttention })
    }

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: meta.icon)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(meta.color)
                    Text(meta.label)
                        .font(MobileType.captionStrong)
                        .foregroundStyle(meta.color)
                    Text(verbatim: "· \(run.strategy.rawValue.uppercased())")
                        .font(MobileType.monoMicro)
                        .foregroundStyle(MobilePalette.secondary)
                    if run.requireGpu {
                        Text("GPU")
                            .font(MobileType.monoMicro)
                            .foregroundStyle(MobilePalette.badgePurple)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(MobilePalette.badgePurple.opacity(0.14), in: Capsule())
                    }
                    Spacer(minLength: 4)
                    Text("\(stats.passed)/\(stats.total)")
                        .font(MobileType.monoCaptionStrong)
                        .monospacedDigit()
                        .foregroundStyle(MobilePalette.text)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(MobilePalette.muted)
                }

                Text(verbatim: run.goal)
                    .font(MobileType.subheadlineStrong)
                    .foregroundStyle(MobilePalette.text)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                ProgressView(value: stats.fraction)
                    .tint(meta.color)

                HStack(spacing: 8) {
                    if let activeNode {
                        let nodeMeta = DAGStatusStyle.nodeMeta(activeNode.status)
                        Label {
                            Text(verbatim: "\(activeNode.title.isEmpty ? activeNode.id : activeNode.title) · @\(activeNode.assignedNode ?? activeNode.targetNode)")
                                .lineLimit(1)
                        } icon: {
                            Image(systemName: nodeMeta.icon)
                                .foregroundStyle(nodeMeta.color)
                        }
                        .font(MobileType.caption)
                        .foregroundStyle(MobilePalette.secondary)
                    }
                    Spacer(minLength: 4)
                    if !run.lineage.isEmpty {
                        Text("\(run.lineage.count) 工作树")
                            .font(MobileType.monoMicro)
                            .monospacedDigit()
                            .foregroundStyle(MobilePalette.cyan)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(MobilePalette.cyan.opacity(0.12), in: Capsule())
                    }
                }
            }
            .padding(14)
            .serverCard(
                cornerRadius: 20,
                border: run.status == .waitingGate ? MobilePalette.attentionBorder : nil
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(BentoCardPressStyle())
    }
}

/// Non-modal floating Liquid Glass banner recommending cross-machine task handoff.
/// Never auto-dismisses on a timer per Apple HIG Cognitive Accessibility guidelines.
struct CockpitHandoffBanner: View {
    let suggestion: HandoffSuggestion
    let onDismiss: () -> Void
    let onTriggerHandoff: () -> Void

    @State private var handoffTapTrigger = 0

    private var reasonText: LocalizedStringKey {
        switch suggestion.reason {
        case .lowBattery: return "电量低于 20% 且未接电源"
        case .longRunningTask: return "任务已持续运行超过 30 分钟"
        case .lowBatteryAndLongTask: return "低电量且任务已持续超过 30 分钟"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.swap")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(MobilePalette.cyan)
                VStack(alignment: .leading, spacing: 2) {
                    Text("建议热交接至 @\(suggestion.recommendedNodeLabel)")
                        .font(MobileType.subheadlineStrong)
                        .foregroundStyle(MobilePalette.text)
                    Text(reasonText)
                        .font(MobileType.caption)
                        .foregroundStyle(MobilePalette.secondary)
                }
                Spacer(minLength: 4)
                Text("\(Int(suggestion.recommendedScore.rounded()))")
                    .font(MobileType.monoCaptionStrong)
                    .monospacedDigit()
                    .foregroundStyle(MobilePalette.pulse)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(MobilePalette.pulse.opacity(0.14), in: Capsule())
            }

            HStack(spacing: 10) {
                Button("暂不", action: onDismiss)
                    .font(MobileType.footnoteStrong)
                    .foregroundStyle(MobilePalette.text)
                    .frame(minWidth: 72, minHeight: MobileMetrics.minTapSize)
                    .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .buttonStyle(PressableButtonStyle())

                Button {
                    handoffTapTrigger += 1
                    onTriggerHandoff()
                } label: {
                    Label("打开 @\(suggestion.recommendedNodeLabel) 续跑", systemImage: "paperplane.fill")
                        .font(MobileType.footnoteBold)
                        .frame(maxWidth: .infinity, minHeight: MobileMetrics.minTapSize)
                        .background(MobilePalette.ctaFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .foregroundStyle(MobilePalette.ctaForeground)
                }
                .buttonStyle(PressableButtonStyle())
            }
        }
        .padding(12)
        .liquidGlassChrome(
            in: RoundedRectangle(cornerRadius: 18, style: .continuous),
            tint: MobilePalette.cyan.opacity(0.18),
            interactive: false
        )
        .sensoryFeedback(.impact(weight: .medium), trigger: handoffTapTrigger)
    }
}
