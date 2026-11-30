import SwiftUI
import SSHMonCore

/// Precision 1 → 1 → N Cubic Bézier Fan-Out Topology Canvas with live encrypted trunk beam,
/// concentric Bastion focal hub, clickable downstream intranet endpoints, and integrated probe waterfall.
struct SSHJumpRouteVectorDiagram: View {
    let authCaption: String
    let probeState: JumpChannelProbeState
    let downstreamHosts: [SSHJumpDownstreamHostInfo]
    let bypassTUNEnabled: Bool
    let onSelectServer: (ServerDefinition) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    private var isDark: Bool { colorScheme == .dark }
    private var isReachable: Bool { if case .reachable = probeState { return true }; return false }
    private var isFailed: Bool { if case .failed = probeState { return true }; return false }

    private var probeReport: SSHConnectionProbeReport? {
        switch probeState {
        case .reachable(_, let report, _): return report
        case .failed(_, let report, _): return report
        case .untested, .probing: return nil
        }
    }

    private var bastionTint: Color {
        switch probeState {
        case .reachable: return MonitorColor.mint
        case .failed: return MonitorColor.coral
        case .probing: return MonitorColor.blue
        case .untested: return MonitorColor.secondary
        }
    }

    private var branches: [SSHJumpTopologyBranch] {
        let lang = AppLanguageStore.shared
        if downstreamHosts.isEmpty {
            return [
                SSHJumpTopologyBranch(
                    id: "placeholder",
                    server: nil,
                    label: lang.tr("待绑定内网主机"),
                    isOnline: false,
                    isOverflow: false,
                    isPlaceholder: true
                )
            ]
        }
        if downstreamHosts.count <= 3 {
            return downstreamHosts.map { host in
                SSHJumpTopologyBranch(
                    id: host.id.uuidString,
                    server: host.server,
                    label: cleanLabel(host.server.displayName),
                    isOnline: host.isOnline,
                    isOverflow: false,
                    isPlaceholder: false
                )
            }
        }
        let firstTwo = downstreamHosts.prefix(2).map { host in
            SSHJumpTopologyBranch(
                id: host.id.uuidString,
                server: host.server,
                label: cleanLabel(host.server.displayName),
                isOnline: host.isOnline,
                isOverflow: false,
                isPlaceholder: false
            )
        }
        let remaining = downstreamHosts.count - 2
        let overflowOnline = downstreamHosts.dropFirst(2).contains(where: \.isOnline)
        return firstTwo + [
            SSHJumpTopologyBranch(
                id: "overflow-\(remaining)",
                server: downstreamHosts[2].server,
                label: lang.trFormat("+%lld 台更多", remaining),
                isOnline: overflowOnline,
                isOverflow: true,
                isPlaceholder: false
            )
        ]
    }

    var body: some View {
        let currentBranches = branches

        VStack(alignment: .leading, spacing: 0) {
            GeometryReader { proxy in
                let geo = SSHJumpTopologyGeometry(size: proxy.size, branchCount: currentBranches.count)
                ZStack(alignment: .topLeading) {
                    SSHJumpTopologyCanvas(
                        probeState: probeState,
                        branches: currentBranches,
                        reduceMotion: reduceMotion
                    )

                    originMedallion
                        .position(x: geo.leftX, y: geo.centerY)

                    nodeLabel(
                        title: Text("本机 Mac"),
                        subtitle: Text(bypassTUNEnabled ? "绕过 TUN" : "默认路由")
                    )
                    .frame(width: 84)
                    .position(x: geo.leftX, y: geo.centerY + 44)

                    trunkPill
                        .position(x: geo.trunkPillX, y: geo.centerY - 29)

                    if isFailed {
                        failedTrunkSpark
                            .position(x: geo.trunkMidX, y: geo.centerY)
                    }

                    bastionMedallion
                        .position(x: geo.centerX, y: geo.centerY)

                    nodeLabel(
                        title: Text("跳板堡垒"),
                        subtitle: Text(verbatim: authCaption)
                    )
                    .frame(width: 96)
                    .position(x: geo.centerX, y: geo.centerY + 44)

                    ForEach(Array(currentBranches.enumerated()), id: \.element.id) { index, branch in
                        SSHJumpTopologyTargetNode(
                            branch: branch,
                            channelReachable: isReachable,
                            onSelect: {
                                if let server = branch.server { onSelectServer(server) }
                            }
                        )
                        .frame(width: geo.rightColWidth, height: 26, alignment: .leading)
                        .position(
                            x: geo.rightNodeLeftX + geo.rightColWidth * 0.5,
                            y: geo.branchY(at: index)
                        )
                    }
                }
            }
            .frame(height: 138)

            if case .failed(let summary, _, _) = probeState {
                faultStrip(summary: summary)
                    .padding(.horizontal, 16)
                    .padding(.bottom, probeReport == nil ? 14 : 2)
            }

            if let report = probeReport, !report.stages.isEmpty {
                SSHJumpProbeWaterfallView(report: report)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 13)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(SettingsPalette.divider, lineWidth: 0.5)
        }
    }

    private var originMedallion: some View {
        Circle()
            .fill(MonitorColor.blue.opacity(isDark ? 0.19 : 0.12))
            .frame(width: 34, height: 34)
            .overlay {
                Circle().strokeBorder(MonitorColor.blue.opacity(isDark ? 0.40 : 0.32), lineWidth: 0.85)
            }
            .overlay {
                Image(systemName: "laptopcomputer")
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(MonitorColor.blue)
            }
    }

    private var bastionMedallion: some View {
        Circle()
            .fill(bastionTint.opacity(isDark ? 0.21 : 0.13))
            .frame(width: 34, height: 34)
            .overlay {
                Circle().strokeBorder(bastionTint.opacity(isDark ? 0.48 : 0.36), lineWidth: 1)
            }
            .overlay {
                Image(systemName: "shield.lefthalf.filled")
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundStyle(bastionTint)
            }
    }

    private var failedTrunkSpark: some View {
        ZStack {
            Circle().fill(SettingsPalette.card).frame(width: 15, height: 15)
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(MonitorColor.coral)
        }
    }

    @ViewBuilder
    private var trunkPill: some View {
        let lang = AppLanguageStore.shared
        Group {
            switch probeState {
            case .reachable(let ms, _, _):
                let clamped = max(1, ms)
                HStack(spacing: 3.5) {
                    Text(verbatim: "\(clamped) ms").foregroundStyle(Self.latencyColor(clamped))
                    Text(verbatim: "·").foregroundStyle(SettingsPalette.tertiaryText.opacity(0.6))
                    Text(verbatim: "SSH").foregroundStyle(SettingsPalette.tertiaryText)
                }
                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                .monospacedDigit()
            case .probing:
                Text("探测中…")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(MonitorColor.blue)
            case .failed(let summary, let report, _):
                let timeout = summary.localizedCaseInsensitiveContains("timeout")
                    || summary.localizedCaseInsensitiveContains("timed out")
                    || summary.contains("超时")
                    || report?.failedStageKind == .tcp
                Text(verbatim: lang.tr(timeout ? "超时" : "阻断"))
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(MonitorColor.coral)
            case .untested:
                Text(verbatim: "SSH")
                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(SettingsPalette.tertiaryText)
            }
        }
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, 6.5)
        .padding(.vertical, 2.5)
        .background(SettingsPalette.elevatedControl.opacity(isDark ? 0.90 : 0.96), in: Capsule())
        .overlay {
            Capsule().strokeBorder(trunkPillBorderColor, lineWidth: 0.5)
        }
    }

    private var trunkPillBorderColor: Color {
        switch probeState {
        case .reachable: return MonitorColor.mint.opacity(isDark ? 0.28 : 0.24)
        case .failed: return MonitorColor.coral.opacity(isDark ? 0.34 : 0.28)
        case .probing: return MonitorColor.blue.opacity(isDark ? 0.34 : 0.28)
        case .untested: return SettingsPalette.divider
        }
    }

    private func nodeLabel(title: Text, subtitle: Text) -> some View {
        VStack(spacing: 2) {
            title
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(MonitorColor.text)
                .lineLimit(1)
            subtitle
                .font(.system(size: 10))
                .foregroundStyle(SettingsPalette.tertiaryText)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .multilineTextAlignment(.center)
    }

    private func faultStrip(summary: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(MonitorColor.coral)
            Text(verbatim: cleanLabel(summary))
                .font(.system(size: 11.5))
                .foregroundStyle(MonitorColor.coral)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(MonitorColor.coral.opacity(0.08), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    static func latencyColor(_ ms: Int) -> Color {
        if ms < 80 { return MonitorColor.mint }
        if ms <= 160 { return MonitorColor.copper }
        return MonitorColor.coral
    }
}
