import SSHMonCore
import SwiftUI

/// Compact inline dispatch score indicator rendered inside `FleetHostRow` secondary/title metadata.
struct FleetDispatchScorePill: View {
    let result: NodeScoreResult
    var onTap: (() -> Void)? = nil

    private var roundedScore: Int {
        Int(min(100, max(0, result.score)).rounded())
    }

    private var tint: Color {
        if !result.eligible { return MobilePalette.coral }
        if roundedScore >= 75 { return MobilePalette.pulse }
        if roundedScore >= 45 { return MobilePalette.amber }
        return MobilePalette.coral
    }

    private var badgeContent: some View {
        HStack(spacing: 3) {
            Image(systemName: result.eligible ? "gauge.with.dots.needle.67percent" : "nosign")
                .imageScale(.small)
            if result.eligible {
                Text("\(roundedScore)")
                    .monospacedDigit()
            } else {
                Text("⊘")
            }
            if let warning = result.pressureWarning {
                Image(systemName: "exclamationmark.triangle.fill")
                    .imageScale(.small)
                    .foregroundStyle(warning.level == NodePressureWarning.levelCritical ? MobilePalette.coral : MobilePalette.amber)
            }
        }
        .font(MobileType.monoMicro)
        .foregroundStyle(tint)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(tint.opacity(0.13), in: Capsule())
        .lineLimit(1)
        .fixedSize()
    }

    var body: some View {
        if let onTap {
            Button(action: onTap) {
                badgeContent
                    .frame(minHeight: MobileMetrics.minTapSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(accessibilityLabelText)
        } else {
            badgeContent
                .accessibilityLabel(accessibilityLabelText)
        }
    }

    private var accessibilityLabelText: String {
        if !result.eligible {
            return String(localized: "调度评分不可用")
        }
        if result.pressureWarning != nil {
            return String(localized: "调度评分 \(roundedScore) 分，持续受压告警")
        }
        return String(localized: "调度评分 \(roundedScore) 分")
    }
}

/// Optional `--gpu` dispatch scoring filter chip for the `节点` tab header.
struct FleetGPUScoringTogglePill: View {
    @Binding var requireGpu: Bool
    let onToggle: () -> Void

    var body: some View {
        Button {
            requireGpu.toggle()
            onToggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: requireGpu ? "cpu.fill" : "cpu")
                    .imageScale(.small)
                Text("--gpu")
            }
            .font(MobileType.monoMicro)
            .foregroundStyle(requireGpu ? MobilePalette.ctaForeground : MobilePalette.secondary)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(requireGpu ? MobilePalette.ctaFill : MobilePalette.elevated, in: Capsule())
            .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .sensoryFeedback(.selection, trigger: requireGpu)
        .accessibilityLabel(requireGpu ? "关闭 GPU 优先调度评分" : "开启 GPU 优先调度评分")
    }
}

/// `.medium` detail sheet displaying `NodeDispatchScore` weighted breakdown and 30s sustained pressure warning.
struct FleetDispatchScoreSheet: View {
    @Environment(\.dismiss) private var dismiss

    let selection: NodeScoreSheetSelection
    var recommendedHandoff: HandoffSuggestion? = nil
    var onOpenHandoffTarget: ((String) -> Void)? = nil

    @State private var handoffHaptic = 0

    private var result: NodeScoreResult { selection.result }
    private var roundedScore: Int { Int(min(100, max(0, result.score)).rounded()) }

    private var weights: (cpu: Double, mem: Double, disk: Double, gpu: Double, rtt: Double) {
        selection.requireGpu ? (17, 17, 11, 50, 5) : (30, 30, 20, 10, 10)
    }

    private var scoreTint: Color {
        if !result.eligible { return MobilePalette.coral }
        if roundedScore >= 75 { return MobilePalette.pulse }
        if roundedScore >= 45 { return MobilePalette.amber }
        return MobilePalette.coral
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    heroCard
                    if let warning = result.pressureWarning {
                        pressureCard(warning)
                    }
                    if !result.rejectReasons.isEmpty {
                        rejectCard
                    }
                    breakdownCard
                }
                .padding(MobileMetrics.horizontalPadding)
                .padding(.bottom, 16)
            }
            .background(MobilePalette.groupedBackground.ignoresSafeArea())
            .navigationTitle("节点调度评分")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭", role: .cancel) { dismiss() }
                }
            }
            .sensoryFeedback(.impact(weight: .medium), trigger: handoffHaptic)
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private var heroCard: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: selection.hostName)
                    .font(MobileType.title3)
                    .foregroundStyle(MobilePalette.text)
                Text(selection.requireGpu ? "权重模式：GPU 优先 (--gpu)" : "权重模式：均衡调度")
                    .font(MobileType.caption)
                    .foregroundStyle(MobilePalette.secondary)
                Text(result.eligible ? "可参与跨机自动调度" : "未通过硬门控 · 暂停自动派发")
                    .font(MobileType.captionStrong)
                    .foregroundStyle(scoreTint)
            }
            Spacer()
            Text(result.eligible ? "\(roundedScore)" : "⊘")
                .font(MobileType.spotlightMetric)
                .monospacedDigit()
                .foregroundStyle(scoreTint)
                .frame(minWidth: 58, minHeight: 58)
                .background(scoreTint.opacity(0.12), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .padding(14)
        .serverCard(cornerRadius: 18)
    }

    private func pressureCard(_ warning: NodePressureWarning) -> some View {
        let isCritical = warning.level == NodePressureWarning.levelCritical
        let tint = isCritical ? MobilePalette.coral : MobilePalette.amber
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(tint)
                Text(isCritical ? "持续 30s 严重资源受压" : "持续 30s 资源受压提醒")
                    .font(MobileType.subheadlineStrong)
                    .foregroundStyle(tint)
            }
            Text(localizedPressureAction(warning.recommendedAction))
                .font(MobileType.caption)
                .foregroundStyle(MobilePalette.text)
            if let handoff = recommendedHandoff,
               handoff.recommendedNodeId != result.nodeId,
               let onOpenHandoffTarget {
                Button {
                    handoffHaptic += 1
                    dismiss()
                    onOpenHandoffTarget(handoff.recommendedNodeId)
                } label: {
                    Label("热交接至 @\(handoff.recommendedNodeLabel)（\(Int(handoff.recommendedScore.rounded()))）", systemImage: "arrow.triangle.swap")
                        .font(MobileType.footnoteBold)
                        .monospacedDigit()
                        .frame(maxWidth: .infinity, minHeight: MobileMetrics.minTapSize)
                        .background(MobilePalette.ctaFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .foregroundStyle(MobilePalette.ctaForeground)
                }
                .buttonStyle(PressableButtonStyle())
            }
        }
        .padding(14)
        .serverCard(cornerRadius: 16, border: tint.opacity(0.38))
    }

    private var rejectCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("硬门控拦截项")
                .font(MobileType.captionStrong)
                .foregroundStyle(MobilePalette.coral)
            ForEach(result.rejectReasons, id: \.self) { code in
                Label(localizedRejectReason(code), systemImage: "xmark.circle.fill")
                    .font(MobileType.footnote)
                    .foregroundStyle(MobilePalette.text)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .serverCard(cornerRadius: 16, border: MobilePalette.coral.opacity(0.3))
    }

    private var breakdownCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("加权分项明细（满分 100）")
                .font(MobileType.captionStrong)
                .foregroundStyle(MobilePalette.secondary)
            metricBar("CPU 余量", value: result.breakdown.cpu, max: weights.cpu, tint: MobilePalette.pulse)
            metricBar("内存余量", value: result.breakdown.memory, max: weights.mem, tint: MobilePalette.memory)
            metricBar("磁盘余量", value: result.breakdown.disk, max: weights.disk, tint: MobilePalette.cyan)
            metricBar("GPU 余量", value: result.breakdown.gpu, max: weights.gpu, tint: MobilePalette.badgePurple)
            metricBar("网络延迟 RTT", value: result.breakdown.latency, max: weights.rtt, tint: MobilePalette.accentText)
        }
        .padding(14)
        .serverCard(cornerRadius: 16)
    }

    private func metricBar(_ title: LocalizedStringKey, value: Double, max: Double, tint: Color) -> some View {
        let clamped = min(max, Swift.max(0, value))
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(MobileType.captionMedium).foregroundStyle(MobilePalette.text)
                Spacer()
                Text(String(format: "%.1f / %.0f", clamped, max))
                    .font(MobileType.monoMicro)
                    .monospacedDigit()
                    .foregroundStyle(MobilePalette.secondary)
            }
            ProgressView(value: max > 0 ? clamped / max : 0)
                .tint(tint)
        }
    }

    private func localizedRejectReason(_ code: String) -> LocalizedStringKey {
        switch code {
        case "offline": return "节点离线"
        case "low_disk": return "可用磁盘低于 2 GiB"
        case "low_memory": return "可用内存低于 512 MiB"
        case "cpu_saturated": return "CPU 负载已饱和 (≥98%)"
        case "gpu_required": return "任务要求 GPU，该节点无可用 GPU"
        default: return LocalizedStringKey(code)
        }
    }

    private func localizedPressureAction(_ action: String) -> LocalizedStringKey {
        switch action {
        case NodePressureWarning.actionSleepIdleWorktree:
            return "建议：休眠空闲 Worktree 释放内存或热交接至空闲节点（非破坏性）。"
        case NodePressureWarning.actionPauseNextDAGWave:
            return "建议：暂停下一波 DAG 派发，待内存/磁盘水位恢复后再继续。"
        default:
            return LocalizedStringKey(action)
        }
    }
}
