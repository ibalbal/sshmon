import SwiftUI
import SSHMonCore

/// Non-destructive floating Liquid Glass strip above the terminal stage showing:
/// 1) Low-battery (`< 20%` unplugged) or long-running (`>= 30 min`) proactive Hot Handoff suggestions
/// 2) 30s sustained node resource pressure advisories (`sleep_idle_worktree` / `pause_next_dag_wave`)
/// Strictly NEVER auto-dismisses on a timer (`accessibility.md › Cognitive`).
struct WorkbenchHandoffBanner: View {
    @Bindable var store: OrchestrationWorkbenchStore
    var activeNodeName: String? = nil
    var isLocalNode: Bool = false

    @Environment(\.controlActiveState) private var controlActiveState

    static func matchingPressure(
        in warnings: [(node: NodeScoreResult, warning: NodePressureWarning)],
        activeNodeName: String?,
        isLocal: Bool
    ) -> (node: NodeScoreResult, warning: NodePressureWarning)? {
        guard let activeNodeName else { return warnings.first }
        let normalized = activeNodeName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return warnings.first { entry in
            let id = entry.node.nodeId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let label = entry.node.label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if isLocal { return id == "local-mac" || label == normalized }
            return id == normalized || label == normalized
        }
    }

    private var displayedPressure: (node: NodeScoreResult, warning: NodePressureWarning)? {
        Self.matchingPressure(in: store.activePressureWarnings, activeNodeName: activeNodeName, isLocal: isLocalNode)
    }

    var hasVisibleBanner: Bool {
        store.handoffSuggestion != nil || displayedPressure != nil
    }

    var body: some View {
        if hasVisibleBanner {
            VStack(spacing: 6) {
                if let suggestion = store.handoffSuggestion {
                    handoffRow(suggestion)
                }
                if let firstPressure = displayedPressure {
                    pressureRow(node: firstPressure.node, warning: firstPressure.warning)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(AirTTYPalette.Surface.headerBar)
            .overlay(alignment: .bottom) {
                AirTTYPalette.Border.divider.frame(height: 1)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func handoffRow(_ suggestion: HandoffSuggestion) -> some View {
        HStack(spacing: 10) {
            Image(systemName: suggestionIcon(suggestion.reason))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(MonitorColor.copper)
                .frame(width: 24, height: 24)
                .background(MonitorColor.copper.opacity(0.14), in: RoundedRectangle(cornerRadius: 6, style: .continuous))

            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: suggestionTitle(suggestion))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(MonitorColor.text)
                    .lineLimit(1)
                Text(verbatim: "推荐 Tier 3 节点 @\(suggestion.recommendedNodeLabel) · 仅同步补丁与脱敏摘要，零密钥导出")
                    .font(.system(size: 10.5))
                    .foregroundStyle(MonitorColor.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            scorePill(score: suggestion.recommendedScore)

            Button("暂不") {
                store.dismissHandoffSuggestion()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button {
                store.openHandoffSheet()
            } label: {
                Text(verbatim: "交接到 \(suggestion.recommendedNodeLabel)")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(controlActiveState == .key ? AirTTYPalette.Ink.onAccent : MonitorColor.text)
            }
            .buttonStyle(.borderedProminent)
            .tint(MonitorColor.mint)
            .controlSize(.small)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .modifier(WorkbenchSolidCard(cornerRadius: 8, borderColor: MonitorColor.copper.opacity(0.32), fillColor: MonitorColor.copper.opacity(0.08)))
    }

    private func pressureRow(node: NodeScoreResult, warning: NodePressureWarning) -> some View {
        let isCritical = warning.level == NodePressureWarning.levelCritical
        let tint = isCritical ? MonitorColor.coral : MonitorColor.copper
        let sleepRecommended = WorkbenchDAGStatusPalette.isSleepIdleWorktreeAction(warning.recommendedAction)

        return HStack(spacing: 10) {
            Image(systemName: isCritical ? "exclamationmark.triangle.fill" : "gauge.high")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 24, height: 24)
                .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 6, style: .continuous))

            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: "@\(node.label.isEmpty ? node.nodeId : node.label) 持续资源压力 ≥ 30s")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(MonitorColor.text)
                    .lineLimit(1)
                Text(verbatim: pressureReasonText(warning.reason))
                    .font(.system(size: 10.5))
                    .foregroundStyle(MonitorColor.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            Button("暂不") {
                store.dismissPressureWarning(for: node.nodeId)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            if sleepRecommended {
                Button {
                    store.onSleepOldestIdleWorktree?()
                    store.dismissPressureWarning(for: node.nodeId)
                } label: {
                    Label("休眠最久闲置 Worktree", systemImage: "moon.zzz.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(controlActiveState == .key ? (isCritical ? SettingsPalette.onCoral : SettingsPalette.onCopper) : MonitorColor.text)
                }
                .buttonStyle(.borderedProminent)
                .tint(tint)
                .controlSize(.small)
            } else {
                Button {
                    if let runID = store.selectedRun?.id {
                        store.onPauseNextDAGWave?(runID)
                    }
                    store.dismissPressureWarning(for: node.nodeId)
                } label: {
                    Label("暂停下一 DAG 波次", systemImage: "pause.circle.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(controlActiveState == .key ? (isCritical ? SettingsPalette.onCoral : SettingsPalette.onCopper) : MonitorColor.text)
                }
                .buttonStyle(.borderedProminent)
                .tint(tint)
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .modifier(WorkbenchSolidCard(cornerRadius: 8, borderColor: tint.opacity(0.34), fillColor: tint.opacity(0.08)))
    }

    private func scorePill(score: Double) -> some View {
        let safeScore = score.isFinite ? min(100, max(0, score)) : 0
        let tint: Color = safeScore >= 75 ? MonitorColor.mint : (safeScore >= 45 ? MonitorColor.copper : MonitorColor.coral)
        return HStack(spacing: 3) {
            Image(systemName: "gauge.with.dots.needle.67percent").font(.system(size: 10))
            Text(verbatim: "\(Int(safeScore.rounded()))")
                .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                .monospacedDigit()
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(tint.opacity(0.14), in: Capsule())
    }

    private func suggestionIcon(_ reason: HandoffSuggestionReason) -> String {
        switch reason {
        case .lowBattery: return "battery.25percent"
        case .longRunningTask: return "clock.badge.exclamationmark"
        case .lowBatteryAndLongTask: return "bolt.trianglebadge.exclamationmark"
        }
    }

    private func suggestionTitle(_ suggestion: HandoffSuggestion) -> String {
        switch suggestion.reason {
        case .lowBattery:
            return "本机电量偏低（未接电源 < 20%），建议热交接活跃任务"
        case .longRunningTask:
            return "当前任务已持续运行 ≥ 30 分钟，建议交接至远端常驻节点"
        case .lowBatteryAndLongTask:
            return "低电量且长时运行（≥ 30 分钟），建议立即热交接"
        }
    }

    private func pressureReasonText(_ code: String) -> String {
        switch code {
        case "sustained_memory_and_disk_pressure":
            return "内存与磁盘均持续处于低水位；建议非破坏性休眠闲置 Worktree 或暂缓下一波次。"
        case "sustained_memory_pressure":
            return "可用内存持续偏低；建议休眠最久闲置 Worktree 释放常驻内存。"
        case "sustained_disk_pressure":
            return "可用磁盘持续偏低；建议清理缓存或暂停下一 DAG 波次。"
        default:
            return code
        }
    }
}
