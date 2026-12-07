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

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showAllFiles = false
    private var outerRadius: CGFloat { 16 }
    private var innerRadius: CGFloat { WorkbenchMotion.concentricRadius(outer: outerRadius, padding: 8, minimum: 6) }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    var body: some View {
        // Compute defensive redaction exactly once per render pass.
        let safe = report.redacted()
        let accent = accentColor(for: safe)
        VStack(alignment: .leading, spacing: 10) {
            header(safe, accent: accent)
            metricsRow(safe)
            conclusionBox(safe)
            if !safe.changedFiles.isEmpty {
                changedFilesSection(safe)
            }
            if !safe.keyDecisions.isEmpty {
                decisionsSection(safe)
            }
            SettingsPalette.divider.frame(height: 0.75)
            footer(safe)
        }
        .padding(10)
        .modifier(WorkbenchSolidCard(cornerRadius: outerRadius, borderColor: accent.opacity(0.32)))
    }

    private func accentColor(for safe: AutopilotAcceptanceReport) -> Color {
        if safe.testStatus == .failed || safe.passedCount < safe.totalCount {
            return MonitorColor.coral
        }
        return safe.selfHealRetries > 0 ? MonitorColor.copper : MonitorColor.mint
    }

    private func header(_ safe: AutopilotAcceptanceReport, accent: Color) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: safe.allPassed ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(accent)
                .frame(width: 28, height: 28)
                .background(accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 7, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("Autopilot 验收摘要")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(MonitorColor.text)
                    Text("\(safe.passedCount)/\(safe.totalCount) 通过")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(accent)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(accent.opacity(0.14), in: Capsule())
                }
                Text(safe.goal)
                    .font(.system(size: 11.5))
                    .foregroundStyle(MonitorColor.secondary)
                    .lineLimit(2)
            }

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                Text(Self.timeFormatter.string(from: safe.completedAt))
                    .font(.system(size: 10, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(SettingsPalette.tertiaryText)
                if let onDismiss {
                    Button(action: onDismiss) {
                        Image(systemName: "xmark")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(MonitorColor.secondary)
                    }
                    .buttonStyle(MonitorControlStyle(icon: true))
                    .help("收起验收摘要")
                    .accessibilityLabel("收起验收摘要")
                }
            }
        }
    }

    private func metricsRow(_ safe: AutopilotAcceptanceReport) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                metricPill(icon: safe.testStatus.symbolName, text: safe.testStatus.label, tint: testTint(for: safe.testStatus))
                metricPill(icon: "arrow.trianglehead.2.clockwise.rotate.90", text: "自愈 \(safe.selfHealRetries) 次",
                           tint: safe.selfHealRetries > 0 ? MonitorColor.copper : MonitorColor.secondary)
                metricPill(icon: "doc.text.magnifyingglass", text: "\(safe.diffSummary.formattedStat) · \(safe.diffSummary.filesChanged) 文件",
                           tint: MonitorColor.blue, monospaced: true)
                metricPill(icon: "checkmark.shield", text: "自动批 \(safe.autoApprovedCount)", tint: MonitorColor.mint)
                if safe.escalatedCount > 0 {
                    metricPill(icon: "hand.raised.fill", text: "人工批 \(safe.escalatedCount)", tint: MonitorColor.copper)
                }
            }
        }
    }

    private func conclusionBox(_ safe: AutopilotAcceptanceReport) -> some View {
        Text(safe.conclusion)
            .font(.system(size: 11.5))
            .foregroundStyle(MonitorColor.text)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: innerRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: innerRadius, style: .continuous)
                    .strokeBorder(SettingsPalette.cardBorder, lineWidth: 0.65)
            }
    }

    private func changedFilesSection(_ safe: AutopilotAcceptanceReport) -> some View {
        let visibleFiles = showAllFiles ? safe.changedFiles : Array(safe.changedFiles.prefix(4))
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("变更文件")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(MonitorColor.secondary)
                Spacer()
                if safe.changedFiles.count > 4 {
                    Button(showAllFiles ? "收起" : "展开全部 \(safe.changedFiles.count) 个") {
                        withAnimation(WorkbenchMotion.animation(.snappy, reduceMotion: reduceMotion)) {
                            showAllFiles.toggle()
                        }
                    }
                    .buttonStyle(WorkbenchLinkButtonStyle(tint: MonitorColor.blue))
                    .font(.system(size: 10, weight: .medium))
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

    private func decisionsSection(_ safe: AutopilotAcceptanceReport) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("关键决策（已脱敏）")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(MonitorColor.secondary)
            ForEach(Array(safe.keyDecisions.prefix(3).enumerated()), id: \.offset) { _, line in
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

    private func footer(_ safe: AutopilotAcceptanceReport) -> some View {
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
                        .foregroundStyle(safe.allPassed ? SettingsPalette.onAccent : SettingsPalette.onCopper)
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(safe.allPassed ? MonitorColor.mint : MonitorColor.copper)
            .controlSize(.small)
            .disabled(isMergingOrOpeningPR)
        }
    }

    private func metricPill(icon: String, text: String, tint: Color, monospaced: Bool = false) -> some View {
        HStack(spacing: 3.5) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .semibold))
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

    private func testTint(for status: AutopilotTestStatus) -> Color {
        switch status {
        case .passed: return MonitorColor.mint
        case .failed: return MonitorColor.coral
        case .skipped: return MonitorColor.secondary
        case .running: return MonitorColor.blue
        }
    }
}
