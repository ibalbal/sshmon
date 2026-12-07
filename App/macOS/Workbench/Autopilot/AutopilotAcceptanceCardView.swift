import SwiftUI

/// Single unified `Autopilot Lite` acceptance summary card showing the redacted conclusion,
/// test status badge, self-heal retry count, `+add/-del` diff stat, automatic approval audit count,
/// and `[看 Diff]` / `[钻终端]` / `[合并 / 开 PR]` actions. Strictly zero raw secrets.
struct AutopilotAcceptanceCardView: View {
    let report: AutopilotAcceptanceReport
    var isMergingOrOpeningPR = false
    let onOpenDiff: () -> Void
    let onDrillTerminal: () -> Void
    let onMergeOrPR: () -> Void
    var onDismiss: (() -> Void)?

    @State private var showAllFiles = false

    private var safeReport: AutopilotAcceptanceReport { report.redacted() }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private var accentColor: Color {
        if safeReport.testStatus == .failed || safeReport.passedCount < safeReport.totalCount {
            return MonitorColor.coral
        }
        return safeReport.selfHealRetries > 0 ? MonitorColor.copper : MonitorColor.mint
    }

    private var visibleFiles: [AutopilotChangedFile] {
        showAllFiles ? safeReport.changedFiles : Array(safeReport.changedFiles.prefix(4))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            metricsRow
            conclusionBox
            if !safeReport.changedFiles.isEmpty {
                changedFilesSection
            }
            if !safeReport.keyDecisions.isEmpty {
                decisionsSection
            }
            SettingsPalette.divider.frame(height: 0.75)
            footer
        }
        .padding(14)
        .modifier(WorkbenchGlassSurface(cornerRadius: 12, tint: accentColor.opacity(0.10)))
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: safeReport.allPassed ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(accentColor)
                .frame(width: 28, height: 28)
                .background(accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 7, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("Autopilot 验收摘要")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(MonitorColor.text)
                    Text("\(safeReport.passedCount)/\(safeReport.totalCount) 通过")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(accentColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(accentColor.opacity(0.14), in: Capsule())
                }
                Text(safeReport.goal)
                    .font(.system(size: 11.5))
                    .foregroundStyle(MonitorColor.secondary)
                    .lineLimit(2)
            }

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                Text(Self.timeFormatter.string(from: safeReport.completedAt))
                    .font(.system(size: 10, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(SettingsPalette.tertiaryText)
                if let onDismiss {
                    Button(action: onDismiss) {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(MonitorColor.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("收起验收摘要")
                }
            }
        }
    }

    private var metricsRow: some View {
        HStack(spacing: 6) {
            metricPill(
                icon: safeReport.testStatus.symbolName,
                text: safeReport.testStatus.label,
                tint: testTint
            )
            metricPill(
                icon: "arrow.trianglehead.2.clockwise.rotate.90",
                text: "自愈 \(safeReport.selfHealRetries) 次",
                tint: safeReport.selfHealRetries > 0 ? MonitorColor.copper : MonitorColor.secondary
            )
            metricPill(
                icon: "doc.text.magnifyingglass",
                text: "\(safeReport.diffSummary.formattedStat) · \(safeReport.diffSummary.filesChanged) 文件",
                tint: MonitorColor.blue,
                monospaced: true
            )
            metricPill(
                icon: "checkmark.shield",
                text: "自动批 \(safeReport.autoApprovedCount)",
                tint: MonitorColor.mint
            )
            if safeReport.escalatedCount > 0 {
                metricPill(
                    icon: "hand.raised.fill",
                    text: "人工批 \(safeReport.escalatedCount)",
                    tint: MonitorColor.copper
                )
            }
            Spacer(minLength: 0)
        }
    }

    private var conclusionBox: some View {
        Text(safeReport.conclusion)
            .font(.system(size: 11.5))
            .foregroundStyle(MonitorColor.text)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(SettingsPalette.cardBorder, lineWidth: 0.65)
            }
    }

    private var changedFilesSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("变更文件")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(MonitorColor.secondary)
                Spacer()
                if safeReport.changedFiles.count > 4 {
                    Button(showAllFiles ? "收起" : "展开全部 \(safeReport.changedFiles.count) 个") {
                        showAllFiles.toggle()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(MonitorColor.blue)
                }
            }
            ForEach(visibleFiles) { file in
                HStack(spacing: 6) {
                    Text(file.path)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(MonitorColor.text)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Text("+\(file.additions)")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(MonitorColor.mint)
                    Text("-\(file.deletions)")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(MonitorColor.coral)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(SettingsPalette.subtleFill, in: RoundedRectangle(cornerRadius: 5))
            }
        }
    }

    private var decisionsSection: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("关键决策（已脱敏）")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(MonitorColor.secondary)
            ForEach(Array(safeReport.keyDecisions.prefix(3).enumerated()), id: \.offset) { _, line in
                HStack(alignment: .top, spacing: 5) {
                    Text("•").foregroundStyle(MonitorColor.secondary)
                    Text(line)
                        .font(.system(size: 11))
                        .foregroundStyle(MonitorColor.secondary)
                        .lineLimit(2)
                }
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Button(action: onOpenDiff) {
                Label("看 Diff", systemImage: "doc.text.magnifyingglass")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button(action: onDrillTerminal) {
                Label("钻终端", systemImage: "terminal")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Spacer()

            Button(action: onMergeOrPR) {
                if isMergingOrOpeningPR {
                    ProgressView().controlSize(.small)
                } else {
                    Label("合并 / 开 PR", systemImage: "arrow.triangle.pull")
                        .font(.system(size: 11, weight: .semibold))
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(safeReport.allPassed ? MonitorColor.mint : MonitorColor.copper)
            .controlSize(.small)
            .disabled(isMergingOrOpeningPR)
        }
    }

    private func metricPill(icon: String, text: String, tint: Color, monospaced: Bool = false) -> some View {
        HStack(spacing: 3.5) {
            Image(systemName: icon)
                .font(.system(size: 9.5, weight: .semibold))
            Text(text)
                .font(.system(size: 10, weight: .semibold, design: monospaced ? .monospaced : .default))
                .monospacedDigit()
                .lineLimit(1)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(tint.opacity(0.12), in: Capsule())
    }

    private var testTint: Color {
        switch safeReport.testStatus {
        case .passed: return MonitorColor.mint
        case .failed: return MonitorColor.coral
        case .skipped: return MonitorColor.secondary
        case .running: return MonitorColor.blue
        }
    }
}
