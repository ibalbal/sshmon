import SSHMonCore
import SwiftUI
import SSHMonShared

/// Hardware LED status indicator with subtle glow and one-shot transition pulse.
struct HardwareLEDBadge: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .caption2) private var boxSize: CGFloat = 36
    let code: String
    let health: HostHealth
    var cutoutColor: Color = MobilePalette.surface

    @State private var pulseTrigger: Int = 0

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            Text(code)
                .font(MobileType.monoMicro.bold())
                .minimumScaleFactor(0.75)
                .lineLimit(1)
                .foregroundStyle(MobilePalette.wellInk)
                .frame(width: min(boxSize, 46), height: min(boxSize, 46))
                .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            ZStack {
                if !reduceMotion {
                    Circle()
                        .fill(health.color.opacity(0.35))
                        .frame(width: 10, height: 10)
                        .phaseAnimator([1.0, 1.85, 1.0], trigger: pulseTrigger) { view, scale in
                            view.scaleEffect(scale).opacity(scale > 1.05 ? 0.35 : 0.0)
                        } animation: { _ in
                            .easeInOut(duration: 0.32)
                        }
                }
                Circle()
                    .fill(health.color)
                    .frame(width: 10, height: 10)
                    .overlay(Circle().stroke(cutoutColor, lineWidth: 2))
                    .motionAware(MobileMotion.value, value: health)
            }
            .offset(x: 2.5, y: 2.5)
        }
        .onChange(of: health) { oldVal, newVal in
            if oldVal != newVal && (newVal == .attention || newVal == .offline) {
                pulseTrigger += 1
            }
        }
        .accessibilityHidden(true)
    }
}

/// Apple Native Server Ops host row:
/// OS/Role monogram + hardware LED dot | hostname + monospace IP & M/D readout | tabular CPU + sleek load bar + 1-tap `>_` SSH button.
struct FleetHostRow: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let host: HostSnapshot
    let health: HostHealth
    var endpointLabel: String? = nil
    var capabilityBadge: LocalizedStringKey? = nil
    var routeSource: AirTTYRouteBadgeSource? = nil
    var isThisMac: Bool = false
    var dispatchScore: NodeScoreResult? = nil
    var now: Date = Date()
    var onOpenDetail: (() -> Void)? = nil
    var onQuickTerminal: (() -> Void)? = nil
    var onInspectScore: (() -> Void)? = nil

    @State private var sshTapTrigger = 0

    private var isOfflineOrEmpty: Bool {
        health == .offline || health == .noData
    }

    private var roleCode: String {
        Self.inferRoleCode(name: host.name)
    }

    private var cpuFraction: CGFloat {
        guard let cpu = host.cpuPercent, cpu.isFinite else { return 0 }
        return CGFloat(min(100, max(0, cpu)) / 100.0)
    }

    private var isCPUHot: Bool {
        HostHealth.isMetricAttention(host.cpuPercent)
    }

    private var subtitleLine: String {
        var parts: [String] = []
        if let ep = endpointLabel, !ep.isEmpty {
            parts.append(ep)
        }
        if isOfflineOrEmpty {
            parts.append(health == .noData ? "等待数据上报" : "信号中断")
        } else {
            var md: [String] = []
            if let m = host.memoryPercent, m.isFinite {
                md.append("M\(Int(m.rounded()))%")
            }
            if let d = host.diskPercent, d.isFinite {
                md.append("D\(Int(d.rounded()))%")
            }
            if !md.isEmpty {
                parts.append(md.joined(separator: " "))
            }
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            hostControls
            if let routeSource, routeSource.state != .hidden {
                RouteBadgeView(source: routeSource, destination: host.name)
                    .padding(.leading, dynamicTypeSize.isAccessibilitySize ? 0 : 46)
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 14)
        .frame(minHeight: 58)
    }

    private var hostControls: some View {
        HStack(spacing: 10) {
            if let onOpenDetail {
                Button(action: onOpenDetail) {
                    rowMainContent
                }
                .buttonStyle(.plain)
            } else {
                rowMainContent
            }

            if let dispatchScore {
                FleetDispatchScorePill(result: dispatchScore, onTap: onInspectScore)
            }
            if !isOfflineOrEmpty, let onQuickTerminal {
                Button { sshTapTrigger += 1; onQuickTerminal() } label: {
                    Text(">_")
                        .font(MobileType.monoCaptionStrong)
                        .foregroundStyle(MobilePalette.wellInk)
                        .frame(width: 32, height: 32)
                        .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressableButtonStyle())
                .sensoryFeedback(.impact(weight: .medium), trigger: sshTapTrigger)
                .accessibilityLabel("打开 \(host.name) SSH 终端")
            }
        }
    }

    private var rowMainContent: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        HardwareLEDBadge(code: roleCode, health: health)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(host.name)
                                    .font(MobileType.headline)
                                    .foregroundStyle(isOfflineOrEmpty ? MobilePalette.secondary : MobilePalette.text)
                                    .lineLimit(2)
                                if isThisMac { FleetThisMacPill() }
                                if let capabilityBadge {
                                    TerminalCapabilityChip(title: capabilityBadge)
                                }
                            }
                            if !subtitleLine.isEmpty {
                                Text(subtitleLine).font(MobileType.monoCaption).monospacedDigit().foregroundStyle(MobilePalette.secondary).lineLimit(2)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    if isOfflineOrEmpty {
                        offlinePill
                    } else {
                        HStack(spacing: 10) {
                            cpuReadoutText
                            cpuMiniBar
                                .frame(maxWidth: 120)
                        }
                        .padding(.leading, 46)
                    }
                }
            } else {
                HStack(spacing: 11) {
                    HardwareLEDBadge(code: roleCode, health: health)

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(host.name)
                                .font(MobileType.headline)
                                .foregroundStyle(isOfflineOrEmpty ? MobilePalette.secondary : MobilePalette.text)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if isThisMac { FleetThisMacPill() }
                            if let capabilityBadge {
                                TerminalCapabilityChip(title: capabilityBadge)
                            }
                        }

                        if !subtitleLine.isEmpty {
                            Text(subtitleLine).font(MobileType.monoCaption).monospacedDigit().foregroundStyle(MobilePalette.secondary).lineLimit(1).truncationMode(.tail)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    if isOfflineOrEmpty {
                        offlinePill
                    } else {
                        VStack(alignment: .trailing, spacing: 5) {
                            cpuReadoutText
                            cpuMiniBar
                                .frame(width: 46)
                        }
                        .fixedSize()
                    }
                }
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText)
    }

    private var cpuReadoutText: some View {
        Group {
            if let cpu = host.cpuPercent, cpu.isFinite {
                Text(Int(cpu.rounded()), format: .percent)
                    .contentTransition(.numericText(value: cpu))
                    .motionAware(MobileMotion.value, value: Int(cpu.rounded()))
            } else {
                Text("—")
            }
        }
        .font(.system(.subheadline, design: .monospaced, weight: .bold))
        .monospacedDigit()
        .foregroundStyle(isCPUHot ? MobilePalette.amber : MobilePalette.text)
        .lineLimit(1)
    }

    private var cpuMiniBar: some View {
        GeometryReader { proxy in
            let w = max(0, proxy.size.width)
            let fillW = cpuFraction > 0 ? max(3.5, w * cpuFraction) : 0
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(MobilePalette.progressTrack)
                Capsule()
                    .fill(isCPUHot ? MobilePalette.amber : MobilePalette.text.opacity(0.82))
                    .frame(width: fillW)
                    .motionAware(MobileMotion.value, value: cpuFraction)
                    .motionAware(MobileMotion.value, value: isCPUHot)
            }
        }
        .frame(height: MobileMetrics.progressTrackHeight)
        .accessibilityHidden(true)
    }

    private var offlinePill: some View {
        let isOffline = health == .offline
        let label = isOffline ? Self.compactOfflineLabel(sampledAt: host.sampledAt, now: now) : "等待数据"
        return Text(label)
            .font(MobileType.monoCaptionStrong).monospacedDigit()
            .foregroundStyle(isOffline ? MobilePalette.coral : MobilePalette.muted)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                (isOffline ? MobilePalette.coral : MobilePalette.muted).opacity(0.12),
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .fixedSize()
    }

    private var accessibilityText: String {
        switch health {
        case .offline:
            return "\(host.name)，\(Self.offlineDurationLabel(sampledAt: host.sampledAt, now: now))"
        case .noData:
            return "\(host.name)，等待数据"
        case .normal, .attention:
            let state = health == .attention ? "需要关注" : "在线"
            return "\(host.name)，\(state)，CPU \(MobileFormat.percent(host.cpuPercent))，内存 \(MobileFormat.percent(host.memoryPercent))，磁盘 \(MobileFormat.percent(host.diskPercent))"
        }
    }

    static func inferRoleCode(name: String) -> String {
        let lower = name.lowercased()
        if lower.contains("sql") || lower.contains("db") || lower.contains("pg") || lower.contains("redis") || lower.contains("mongo") {
            return "SQL"
        }
        if lower.contains("mac") || lower.contains("darwin") || lower.contains("mini") || lower.contains("studio") {
            return "MAC"
        }
        if lower.contains("gw") || lower.contains("edge") || lower.contains("proxy") || lower.contains("nginx") || lower.contains("cdn") {
            return "GW"
        }
        if lower.contains("stag") || lower.contains("dev") || lower.contains("test") {
            return "STG"
        }
        if lower.contains("k8s") || lower.contains("kube") || lower.contains("cluster") {
            return "K8S"
        }
        return "LNX"
    }

    static func compactOfflineLabel(sampledAt: Date?, now: Date = Date()) -> String {
        guard let sampledAt else { return "离线" }
        let seconds = max(0, Int(now.timeIntervalSince(sampledAt)))
        if seconds < 60 { return "离线 <1m" }
        let minutes = seconds / 60
        if minutes < 60 { return "离线 \(minutes)m" }
        let hours = minutes / 60
        if hours < 24 { return "离线 \(hours)h" }
        return "离线 \(hours / 24)d"
    }

    static func offlineDurationLabel(sampledAt: Date?, now: Date = Date()) -> String {
        guard let sampledAt else { return "离线" }
        let seconds = max(0, Int(now.timeIntervalSince(sampledAt)))
        if seconds < 60 { return "离线不足 1 分钟" }
        let minutes = seconds / 60
        if minutes < 60 { return "离线 \(minutes) 分钟" }
        let hours = minutes / 60
        if hours < 24 { return "离线 \(hours) 小时" }
        return "离线 \(hours / 24) 天"
    }
}

// MARK: - Previews (All Host Row States, Dark & Light + AX3)

#if DEBUG
private enum FleetHostRowPreviewData {
    static let now = Date()
    static let attention = HostSnapshot(hostID: UUID(), name: "prod-01", status: .connected, sampledAt: now, cpuPercent: 94, memoryPercent: 42, diskPercent: 63)
    static let normal = HostSnapshot(hostID: UUID(), name: "mysql-01", status: .connected, sampledAt: now, cpuPercent: 12, memoryPercent: 78, diskPercent: 40)
    static let mac = HostSnapshot(hostID: UUID(), name: "build-mac", status: .connected, sampledAt: now, cpuPercent: 55, memoryPercent: 64, diskPercent: 71)
    static let offline = HostSnapshot(hostID: UUID(), name: "staging", status: .disconnected, sampledAt: now.addingTimeInterval(-300))
    static let noData = HostSnapshot(hostID: UUID(), name: "fresh-node-01", status: .disconnected, sampledAt: nil)
}

private struct FleetHostRowPreviewGallery: View {
    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                FleetHostRow(host: FleetHostRowPreviewData.attention, health: .attention, endpointLabel: "10.0.0.10", onQuickTerminal: {})
                Divider().overlay(MobilePalette.line).padding(.leading, 60)
                FleetHostRow(host: FleetHostRowPreviewData.normal, health: .normal, endpointLabel: "10.0.0.11", onQuickTerminal: {})
                Divider().overlay(MobilePalette.line).padding(.leading, 60)
                FleetHostRow(host: FleetHostRowPreviewData.mac, health: .normal, endpointLabel: "Mesh 节点", onQuickTerminal: {})
                Divider().overlay(MobilePalette.line).padding(.leading, 60)
                FleetHostRow(host: FleetHostRowPreviewData.offline, health: .offline, endpointLabel: "10.0.0.14")
                Divider().overlay(MobilePalette.line).padding(.leading, 60)
                FleetHostRow(host: FleetHostRowPreviewData.noData, health: .noData)
            }
            .serverCard()
            .padding(16)
        }
        .background(MobilePalette.background.ignoresSafeArea())
    }
}

#Preview("主机行 · 深色") { FleetHostRowPreviewGallery().preferredColorScheme(.dark) }
#Preview("主机行 · 浅色") { FleetHostRowPreviewGallery().preferredColorScheme(.light) }
#Preview("主机行 · AX3") { FleetHostRowPreviewGallery().environment(\.dynamicTypeSize, .accessibility3).preferredColorScheme(.dark) }
#endif
