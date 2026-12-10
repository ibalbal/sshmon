import AppKit
import SwiftUI
import SSHMonCore

/// Compact inline probe stage waterfall rendered beneath a hairline inside `SSHJumpRouteVectorDiagram`.
/// Displays 1-line stage duration breakdown, proportional latency bar, expandable per-stage detail,
/// and click-to-copy host key fingerprint.
struct SSHJumpProbeWaterfallView: View {
    let report: AirTTYProbeReport

    @State private var expanded = false
    @State private var copiedFingerprint = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var activeStages: [AirTTYProbeStage] {
        report.stages.filter { $0.status != "skipped" }
    }

    private var totalDuration: Int64 {
        max(1, activeStages.reduce(0) { $0 + max(1, $1.durationMs) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Rectangle()
                .fill(SettingsPalette.divider)
                .frame(height: 0.5)
                .padding(.top, 12)

            HStack(spacing: 8) {
                Text(verbatim: inlineStageSummary)
                    .font(.system(size: 10.5, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(MonitorColor.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                Button {
                    if reduceMotion {
                        expanded.toggle()
                    } else {
                        withAnimation(.easeOut(duration: 0.14)) { expanded.toggle() }
                    }
                } label: {
                    HStack(spacing: 2.5) {
                        Text(expanded ? "收起" : "详情")
                            .font(.system(size: 10.5, weight: .medium))
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 8, weight: .semibold))
                    }
                    .foregroundStyle(SettingsPalette.tertiaryText)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .fixedSize()
            }

            if !activeStages.isEmpty {
                SSHJumpProportionalBarLayout(
                    weights: activeStages.map { CGFloat(max(1, $0.durationMs)) },
                    spacing: 2
                ) {
                    ForEach(Array(activeStages.enumerated()), id: \.offset) { _, stage in
                        Capsule()
                            .fill(stageBarColor(stage))
                    }
                }
                .frame(height: 3.5)
            }

            if expanded {
                expandedStageRows
            }
        }
        .onChange(of: report) { _, _ in
            expanded = false
            copiedFingerprint = false
        }
        .task(id: copiedFingerprint) {
            guard copiedFingerprint else { return }
            try? await Task.sleep(for: .seconds(1.5))
            copiedFingerprint = false
        }
    }

    private var expandedStageRows: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(report.stages.enumerated()), id: \.offset) { _, stage in
                stageDetailRow(stage: stage)
            }

            if !report.hostKeyFingerprint.isEmpty {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(report.hostKeyFingerprint, forType: .string)
                    copiedFingerprint = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: copiedFingerprint ? "checkmark" : "key.viewfinder")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(copiedFingerprint ? MonitorColor.mint : SettingsPalette.tertiaryText)
                        Text(verbatim: cleanLabel(report.hostKeyFingerprint))
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(copiedFingerprint ? MonitorColor.mint : MonitorColor.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                        Text(copiedFingerprint ? "已复制" : "复制指纹")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(copiedFingerprint ? MonitorColor.mint : SettingsPalette.tertiaryText)
                    }
                    .padding(.top, 2)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.top, 2)
    }

    private func stageDetailRow(stage: AirTTYProbeStage) -> some View {
        let ratio = min(1, CGFloat(max(1, stage.durationMs)) / CGFloat(totalDuration))
        return HStack(spacing: 8) {
            Text(verbatim: stageTitle(stage))
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(stage.status == "failed" ? MonitorColor.coral : MonitorColor.secondary)
                .frame(width: 56, alignment: .leading)
                .lineLimit(1)

            ZStack(alignment: .leading) {
                Capsule().fill(SettingsPalette.subtleFill)
                if stage.status != "skipped" {
                    Capsule()
                        .fill(stageBarColor(stage))
                        .frame(width: max(4, 54 * ratio))
                }
            }
            .frame(width: 54, height: 3.5)

            Text(verbatim: cleanLabel(stage.detail).isEmpty ? stage.status : cleanLabel(stage.detail))
                .font(.system(size: 10.5))
                .foregroundStyle(stage.status == "failed" ? MonitorColor.coral : SettingsPalette.tertiaryText)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)

            if stage.status != "skipped" {
                Text("\(max(0, stage.durationMs)) ms")
                    .font(.system(size: 10, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(SettingsPalette.tertiaryText)
                    .fixedSize()
            }
        }
    }

    private var inlineStageSummary: String {
        activeStages.map { "\(stageTitle($0)) \(max(0, $0.durationMs))ms" }.joined(separator: " · ")
    }

    private func stageBarColor(_ stage: AirTTYProbeStage) -> Color {
        if stage.status == "failed" { return MonitorColor.coral }
        if stage.status == "skipped" { return SettingsPalette.divider }
        switch stage.kind {
        case .tcp: return MonitorColor.blue.opacity(0.8)
        case .handshake: return MonitorColor.mint.opacity(0.75)
        default: return MonitorColor.mint
        }
    }

    private func stageTitle(_ stage: AirTTYProbeStage) -> String {
        let clean = cleanLabel(stage.label)
        if !clean.isEmpty && clean != stage.name { return clean }
        let lang = AppLanguageStore.shared
        switch stage.kind {
        case .tcp: return lang.tr("TCP 连接")
        case .handshake: return lang.tr("SSH 握手")
        case .jumpAuth: return lang.tr("跳板认证")
        case .jumpForward: return lang.tr("内网转发")
        case .jump: return lang.tr("跳板链路")
        case .hostKey: return lang.tr("指纹校验")
        case .auth: return lang.tr("跳板认证")
        case .probe: return lang.tr("远端环境")
        case .unknown: return stage.name
        }
    }
}

/// Horizontal vector connector aligned to the vertical center of the 30×30 medallions.
struct SSHJumpVectorConnector: View {
    let caption: String
    let captionColor: Color
    let lineColor: Color
    var monospacedCaption: Bool = true
    var dashed: Bool = false
    var failed: Bool = false

    var body: some View {
        VStack(spacing: 0) {
            Text(verbatim: caption)
                .font(
                    monospacedCaption
                        ? .system(size: 10, weight: .medium, design: .monospaced)
                        : .system(size: 9.5, weight: .medium)
                )
                .monospacedDigit()
                .foregroundStyle(captionColor)
                .lineLimit(1)
                .frame(height: 14, alignment: .bottom)

            HStack(spacing: 2) {
                SSHJumpHorizontalVectorLine()
                    .stroke(
                        lineColor,
                        style: StrokeStyle(
                            lineWidth: 1.5,
                            lineCap: .round,
                            dash: dashed ? [4, 3.5] : []
                        )
                    )
                    .frame(height: 1.5)

                Image(systemName: failed ? "xmark.circle.fill" : "arrowtriangle.right.fill")
                    .font(.system(size: failed ? 11 : 6, weight: .semibold))
                    .foregroundStyle(failed ? MonitorColor.coral : lineColor)
            }
            .frame(height: 14, alignment: .center)

            Color.clear.frame(height: 8)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 36)
    }
}

private struct SSHJumpProportionalBarLayout: Layout {
    let weights: [CGFloat]
    var spacing: CGFloat = 2

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: proposal.width ?? 120, height: proposal.height ?? 3.5)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty else { return }
        let totalGap = spacing * CGFloat(max(0, subviews.count - 1))
        let available = max(0, bounds.width - totalGap)
        let weightSum = max(1, weights.prefix(subviews.count).reduce(0, +))
        var x = bounds.minX
        for (idx, subview) in subviews.enumerated() {
            let weight = idx < weights.count ? weights[idx] : 1
            let width = idx == subviews.count - 1
                ? max(0, bounds.maxX - x)
                : max(6, available * (weight / weightSum))
            subview.place(
                at: CGPoint(x: x, y: bounds.minY),
                proposal: ProposedViewSize(width: width, height: bounds.height)
            )
            x += width + spacing
        }
    }
}

private struct SSHJumpHorizontalVectorLine: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.midY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
        return path
    }
}
