import SwiftUI

/// Unified `AirTTY Autopilot` acceptance summary card displaying goal, subtask progress,
/// self-heal retries, test pass pill, diff stat, and `[看Diff]` / `[钻终端]` / `[确认交付]` actions.
struct CockpitAutopilotCard: View {
    let summary: CockpitAutopilotSummary
    let onInspectDiff: () -> Void
    let onOpenTerminal: () -> Void
    let onConfirmDelivery: () -> Void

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
                    .foregroundStyle(MobilePalette.secondary)
                    .lineLimit(1)
            }

            HStack(spacing: 8) {
                Button(action: onInspectDiff) {
                    Text("看Diff")
                        .font(MobileType.footnoteStrong)
                        .frame(maxWidth: .infinity, minHeight: 38)
                        .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .foregroundStyle(MobilePalette.text)
                }
                .buttonStyle(PressableButtonStyle())

                Button(action: onOpenTerminal) {
                    Text("钻终端")
                        .font(MobileType.footnoteStrong)
                        .frame(maxWidth: .infinity, minHeight: 38)
                        .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .foregroundStyle(MobilePalette.text)
                }
                .buttonStyle(PressableButtonStyle())

                if summary.status != .delivered {
                    Button(action: onConfirmDelivery) {
                        Text("确认交付")
                            .font(MobileType.footnoteBold)
                            .frame(maxWidth: .infinity, minHeight: 38)
                            .background(MobilePalette.pulse, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .foregroundStyle(Color.white)
                    }
                    .buttonStyle(PressableButtonStyle())
                    .disabled(summary.status == .running)
                    .opacity(summary.status == .running ? 0.5 : 1.0)
                }
            }
        }
        .padding(14)
        .serverCard(border: summary.status == .needsAttention ? MobilePalette.attentionBorder : nil)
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

/// Read-only redacted acceptance Diff summary modal launched from `[看Diff]` or `AUTOPILOT_SUMMARY` push.
struct CockpitAutopilotDiffSheet: View {
    @Environment(MobileAppModel.self) private var model
    @Environment(CockpitInboxStore.self) private var cockpitStore
    @Environment(\.dismiss) private var dismiss

    let summary: CockpitAutopilotSummary

    var body: some View {
        NavigationStack {
            List {
                Section("验收概览") {
                    Text(summary.goal)
                        .font(MobileType.headline)
                    LabeledContent("分支 / 节点", value: "\(summary.branch) · @\(summary.nodeName)")
                    LabeledContent("子任务完成", value: "\(summary.subtasksPassed) / \(summary.subtasksTotal)")
                    LabeledContent("自愈重试", value: "\(summary.selfHealCount) 次")
                    if summary.testsTotal > 0 {
                        LabeledContent("测试通过", value: "\(summary.testsPassed) / \(summary.testsTotal)")
                    }
                    LabeledContent("变更统计", value: summary.diffStatText)
                }

                if !summary.diffSummaryRedacted.isEmpty {
                    Section("脱敏变更摘要") {
                        Text(summary.diffSummaryRedacted)
                            .font(MobileType.footnote)
                            .foregroundStyle(MobilePalette.text)
                    }
                }

                if !summary.filesChanged.isEmpty {
                    Section("涉及文件 (\(summary.filesChanged.count))") {
                        ForEach(summary.filesChanged, id: \.self) { file in
                            Text(file)
                                .font(MobileType.monoCaption)
                        }
                    }
                }

                if !summary.keyDecisions.isEmpty {
                    Section("关键决策与审计") {
                        ForEach(summary.keyDecisions, id: \.self) { note in
                            Label(note, systemImage: "checkmark.circle")
                                .font(MobileType.footnote)
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("合并 Diff 摘要")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("钻终端") {
                        dismiss()
                        model.openTerminalFromIdentifier(sessionID: summary.sessionID, nodeID: summary.nodeID)
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if summary.status != .delivered && summary.status != .running {
                    Button {
                        cockpitStore.confirmAutopilotDelivery(runID: summary.id)
                        dismiss()
                    } label: {
                        Text("确认交付 \(summary.branch)")
                            .font(MobileType.headline)
                            .frame(maxWidth: .infinity, minHeight: 46)
                            .background(MobilePalette.pulse, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .foregroundStyle(Color.white)
                    }
                    .padding(.horizontal, MobileMetrics.horizontalPadding)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial)
                }
            }
        }
    }
}
