import SwiftUI
import SSHMonCore

/// Ranked candidate node row showing weighted CPU/RAM/Disk/GPU/RTT breakdown bar and hard-gate pills.
struct NodeDispatchScoreRowView: View {
    let result: NodeScoreResult
    let isSelected: Bool
    let onSelect: () -> Void

    var body: some View {
        let scoreTint: Color = !result.eligible
            ? MonitorColor.coral
            : (result.score >= 75 ? MonitorColor.mint : (result.score >= 45 ? MonitorColor.copper : MonitorColor.coral))
        let tierTint = WorkbenchTierPalette.tint(forRawTier: result.tier)

        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 8) {
                    Image(systemName: result.eligible ? (isSelected ? "checkmark.circle.fill" : "circle") : "slash.circle.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(result.eligible ? (isSelected ? MonitorColor.mint : SettingsPalette.tertiaryText) : MonitorColor.coral)

                    Text(verbatim: result.label.isEmpty ? result.nodeId : result.label)
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundStyle(result.eligible ? MonitorColor.text : MonitorColor.secondary)

                    Text(verbatim: WorkbenchTierPalette.badgeLabel(forRawTier: result.tier))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(tierTint)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(tierTint.opacity(0.14), in: Capsule())

                    if let warning = result.pressureWarning {
                        let critical = warning.level == NodePressureWarning.levelCritical
                        Label("压力 ≥30s", systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(critical ? MonitorColor.coral : MonitorColor.copper)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background((critical ? MonitorColor.coral : MonitorColor.copper).opacity(0.14), in: Capsule())
                    }

                    Spacer()

                    let safeScore = result.score.isFinite ? min(100, max(0, result.score)) : 0
                    Text(verbatim: result.eligible ? String(format: "%.1f", safeScore) : "不可选")
                        .font(.system(size: 12.5, weight: .bold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(scoreTint)
                }

                weightedBar(result.breakdown, eligible: result.eligible)

                HStack(spacing: 10) {
                    metricTag("CPU", result.breakdown.cpu, MonitorColor.mint)
                    metricTag("RAM", result.breakdown.memory, MonitorColor.blue)
                    metricTag("Disk", result.breakdown.disk, SettingsPalette.tier2Teal)
                    metricTag("GPU", result.breakdown.gpu, SettingsPalette.tierLocalIndigo)
                    metricTag("RTT", result.breakdown.latency, MonitorColor.copper)
                    Spacer()
                }

                if !result.rejectReasons.isEmpty {
                    HStack(spacing: 5) {
                        ForEach(result.rejectReasons, id: \.self) { code in
                            Text(verbatim: "硬门控：\(WorkbenchDAGStatusPalette.rejectReasonLabel(code))")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(MonitorColor.coral)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(MonitorColor.coral.opacity(0.13), in: Capsule())
                        }
                    }
                }
            }
            .padding(11)
            .modifier(WorkbenchSolidCard(
                cornerRadius: 12,
                borderColor: isSelected ? MonitorColor.mint.opacity(0.65) : SettingsPalette.cardBorder,
                fillColor: result.eligible ? SettingsPalette.card : SettingsPalette.subtleFill
            ))
            .opacity(result.eligible ? 1.0 : 0.72)
        }
        .buttonStyle(.plain)
        .disabled(!result.eligible)
    }

    private func clampPart(_ value: Double) -> Double {
        value.isFinite ? min(100, max(0, value)) : 0
    }

    private func weightedBar(_ b: NodeScoreBreakdown, eligible: Bool) -> some View {
        GeometryReader { geo in
            let w = max(1, geo.size.width)
            HStack(spacing: 1) {
                MonitorColor.mint.frame(width: w * CGFloat(clampPart(b.cpu)) / 100)
                MonitorColor.blue.frame(width: w * CGFloat(clampPart(b.memory)) / 100)
                SettingsPalette.tier2Teal.frame(width: w * CGFloat(clampPart(b.disk)) / 100)
                SettingsPalette.tierLocalIndigo.frame(width: w * CGFloat(clampPart(b.gpu)) / 100)
                MonitorColor.copper.frame(width: w * CGFloat(clampPart(b.latency)) / 100)
                Spacer(minLength: 0)
            }
            .background(SettingsPalette.field)
            .clipShape(Capsule())
            .saturation(eligible ? 1 : 0.15)
        }
        .frame(height: 6)
    }

    private func metricTag(_ label: String, _ value: Double, _ tint: Color) -> some View {
        HStack(spacing: 3) {
            Circle().fill(tint).frame(width: 5, height: 5)
            Text(verbatim: "\(label) \(Int(clampPart(value).rounded()))")
                .font(.system(size: 10, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(MonitorColor.secondary)
        }
    }
}
