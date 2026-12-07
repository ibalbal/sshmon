import SwiftUI
import SSHMonCore

/// Structured read-only AIOps triage diagnostic card (`outer 14 / pad 12 / inner 8`, solid layer).
/// Explicitly labeled `AI · 只读巡检` per Apple HIG Generative AI transparency guidance.
/// Every suggested fix command requires explicit Ed25519 approval and is NEVER auto-executed.
struct AIOpsDiagnosticCardView: View {
    let card: AIOpsDiagnosticCard
    let onRequestFixApproval: (AIOpsFixSuggestion) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var evidenceExpanded = false

    private var outerRadius: CGFloat { 14 }
    private var innerRadius: CGFloat { WorkbenchMotion.concentricRadius(outer: outerRadius, padding: 6, minimum: 6) }

    private var clampedConfidence: Double {
        guard card.confidence.isFinite else { return 0.0 }
        return min(1.0, max(0.0, card.confidence))
    }

    private var confidencePercent: Int {
        Int((clampedConfidence * 100.0).rounded())
    }

    private var confidenceTint: Color {
        if clampedConfidence >= 0.75 { return MonitorColor.mint }
        if clampedConfidence >= 0.45 { return MonitorColor.copper }
        return MonitorColor.coral
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            summaryBlock
            if !card.evidenceLogs.isEmpty {
                evidenceDisclosure
            }
            rootCauseBlock
            if !card.suggestedFixCommands.isEmpty {
                fixCommandsSection
            }
        }
        .padding(12)
        .modifier(WorkbenchSolidCard(cornerRadius: outerRadius))
    }

    private var header: some View {
        HStack(spacing: 6) {
            Label("AI · 只读巡检", systemImage: "stethoscope")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(MonitorColor.blue)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(MonitorColor.blue.opacity(0.14), in: Capsule())

            Text(verbatim: card.metricKind)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(MonitorColor.text)
                .lineLimit(1)

            Text(verbatim: "@\(card.nodeId)")
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .foregroundStyle(MonitorColor.mint)
                .lineLimit(1)

            Spacer(minLength: 4)

            Text(verbatim: "\(card.toolRoundsUsed)/\(AIOpsBotConfig.maxToolRoundsCap) 轮 · \(formattedDuration)")
                .font(.system(size: 10, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(SettingsPalette.tertiaryText)
        }
    }

    private var summaryBlock: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: "现象摘要（已脱敏）")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(MonitorColor.secondary)
            Text(verbatim: card.summaryRedacted)
                .font(.system(size: 11.5))
                .foregroundStyle(MonitorColor.text)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }

    private var evidenceDisclosure: some View {
        VStack(alignment: .leading, spacing: 5) {
            Button {
                withAnimation(WorkbenchMotion.animation(.snappy, reduceMotion: reduceMotion)) {
                    evidenceExpanded.toggle()
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .rotationEffect(.degrees(evidenceExpanded ? 90 : 0))
                    Text(verbatim: "关键日志证据（\(card.evidenceLogs.count) 条 · 已脱敏）")
                        .font(.system(size: 10.5, weight: .semibold))
                        .monospacedDigit()
                    Spacer()
                }
                .foregroundStyle(MonitorColor.secondary)
                .padding(.vertical, 2)
            }
            .buttonStyle(WorkbenchPressableStyle(cornerRadius: 5, minHeight: 22))

            if evidenceExpanded {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(card.evidenceLogs.enumerated()), id: \.offset) { _, line in
                        Text(verbatim: line)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(MonitorColor.text)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: innerRadius, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: innerRadius, style: .continuous)
                        .strokeBorder(SettingsPalette.cardBorder, lineWidth: 0.7)
                }
                .transition(.opacity)
            }
        }
    }

    private var rootCauseBlock: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Text(verbatim: "疑似根因")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(MonitorColor.secondary)
                Spacer()
                Text(verbatim: "置信度 \(confidencePercent)%")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(confidenceTint)
                ProgressView(value: clampedConfidence, total: 1.0)
                    .tint(confidenceTint)
                    .frame(width: 68)
                    .controlSize(.small)
            }
            Text(verbatim: card.suspectedRootCause)
                .font(.system(size: 11.5))
                .foregroundStyle(MonitorColor.text)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(9)
        .background(SettingsPalette.subtleFill, in: RoundedRectangle(cornerRadius: innerRadius, style: .continuous))
    }

    private var fixCommandsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(MonitorColor.copper)
                Text(verbatim: "建议修复命令（严禁自动执行）")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(MonitorColor.secondary)
            }

            ForEach(Array(card.suggestedFixCommands.enumerated()), id: \.offset) { _, fix in
                let riskTint = WorkbenchDAGStatusPalette.tint(for: fix.riskLevel)
                let sanitized = OrchestrationWorkbenchStore.sanitizeAIOpsFixCommand(fix.command)
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text(verbatim: sanitized.map { "$ \($0)" } ?? "已拦截：命令含非法换行、控制或双向字符")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(sanitized == nil ? MonitorColor.coral : MonitorColor.text)
                            .lineLimit(2)
                            .textSelection(.enabled)
                        Spacer(minLength: 4)
                        Text(verbatim: WorkbenchDAGStatusPalette.label(for: fix.riskLevel))
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(riskTint)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(riskTint.opacity(0.14), in: Capsule())
                    }
                    if !fix.rationale.isEmpty {
                        Text(verbatim: fix.rationale)
                            .font(.system(size: 10.5))
                            .foregroundStyle(MonitorColor.secondary)
                    }
                    HStack {
                        Spacer()
                        Button {
                            onRequestFixApproval(fix)
                        } label: {
                            Label("需 Ed25519 审批后在终端执行", systemImage: "lock.shield.fill")
                                .font(.system(size: 10.5, weight: .semibold))
                        }
                        .buttonStyle(.bordered)
                        .tint(MonitorColor.copper)
                        .controlSize(.small)
                        .disabled(sanitized == nil)
                    }
                }
                .padding(8)
                .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: innerRadius, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: innerRadius, style: .continuous)
                        .strokeBorder(riskTint.opacity(0.28), lineWidth: 0.75)
                }
            }
        }
    }

    private var formattedDuration: String {
        if card.durationMs < 1_000 { return "\(card.durationMs)ms" }
        return String(format: "%.1fs", Double(card.durationMs) / 1000.0)
    }
}
