import SwiftUI
import SSHMonShared

/// 4-cell segmented micro-bar with numeric text transition and single-source-of-truth threshold coloring.
struct MetricBars: View {
    let label: String
    let value: Double?

    private var litCount: Int {
        guard let value, value.isFinite else { return 0 }
        let clamped = min(100, max(0, value))
        return min(MobileMetrics.barCellCount, max(1, Int((clamped / 25.0).rounded())))
    }

    private var isAttention: Bool {
        HostHealth.isMetricAttention(value)
    }

    private var activeColor: Color {
        isAttention ? MobilePalette.amber : MobilePalette.pulse
    }

    var body: some View {
        HStack(spacing: 5) {
            Text(label)
                .font(MobileType.caption)
                .foregroundStyle(MobilePalette.secondary)
                .lineLimit(1)

            HStack(spacing: MobileMetrics.barCellSpacing) {
                ForEach(0..<MobileMetrics.barCellCount, id: \.self) { index in
                    let lit = index < litCount
                    RoundedRectangle(cornerRadius: MobileMetrics.barCellCornerRadius, style: .continuous)
                        .fill(lit ? activeColor : MobilePalette.line)
                        .opacity(lit ? 1.0 : 0.9)
                        .frame(width: MobileMetrics.barCellWidth, height: MobileMetrics.barCellHeight)
                        .motionAware(MobileMotion.value, value: lit)
                        .motionAware(MobileMotion.value, value: isAttention)
                }
            }
            .accessibilityHidden(true)

            Group {
                if let value, value.isFinite {
                    Text(Int(value.rounded()), format: .percent)
                        .contentTransition(.numericText(value: value))
                        .motionAware(MobileMotion.value, value: Int(value.rounded()))
                } else {
                    Text("—")
                }
            }
            .font(MobileType.captionStrong)
            .monospacedDigit()
            .foregroundStyle(isAttention ? MobilePalette.amber : (value == nil ? MobilePalette.muted : MobilePalette.text))
            .lineLimit(1)
            .minimumScaleFactor(0.8)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(label) \(MobileFormat.percent(value))")
    }
}

/// Compact server list row matching IOS-WATCH-PROTOTYPE.html & IOS-WATCH-EXECUTION.md §1.3, §4.
struct FleetHostRow: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let host: HostSnapshot
    let health: HostHealth
    var now: Date = Date()

    private var isOfflineOrEmpty: Bool {
        health == .offline || health == .noData
    }

    private var statusTrailingText: String {
        switch health {
        case .offline:
            return Self.offlineDurationLabel(sampledAt: host.sampledAt, now: now)
        case .noData:
            return "等待数据"
        case .normal, .attention:
            return ""
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MobileMetrics.hostRowLineSpacing) {
            if isOfflineOrEmpty && dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        StatusDotView(health: health, size: MobileMetrics.statusDotSize)
                        Text(host.name)
                            .font(MobileType.headline)
                            .foregroundStyle(MobilePalette.muted)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Text(statusTrailingText)
                        .font(MobileType.footnote)
                        .monospacedDigit()
                        .foregroundStyle(MobilePalette.muted)
                        .padding(.leading, MobileMetrics.statusDotSize + 8)
                }
            } else {
                HStack(spacing: 8) {
                    StatusDotView(health: health, size: MobileMetrics.statusDotSize)

                    Text(host.name)
                        .font(MobileType.headline)
                        .foregroundStyle(isOfflineOrEmpty ? MobilePalette.muted : MobilePalette.text)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Spacer(minLength: 8)

                    if isOfflineOrEmpty {
                        Text(statusTrailingText)
                            .font(MobileType.footnote)
                            .monospacedDigit()
                            .foregroundStyle(MobilePalette.muted)
                            .lineLimit(1)
                    } else {
                        MiniSparkline(points: host.cpuHistory, tint: health.color)
                    }
                }
            }

            if !isOfflineOrEmpty {
                metricsContainer
                    .padding(.leading, MobileMetrics.statusDotSize + 8)
            }
        }
        .padding(.vertical, MobileMetrics.hostRowVerticalPadding)
        .padding(.trailing, 14)
        .frame(minHeight: MobileMetrics.minTapSize, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText)
    }

    @ViewBuilder
    private var metricsContainer: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 6) {
                MetricBars(label: "CPU", value: host.cpuPercent)
                MetricBars(label: "内存", value: host.memoryPercent)
                MetricBars(label: "磁盘", value: host.diskPercent)
            }
        } else {
            HStack(spacing: MobileMetrics.hostRowMetricSpacing) {
                MetricBars(label: "CPU", value: host.cpuPercent)
                MetricBars(label: "内存", value: host.memoryPercent)
                MetricBars(label: "磁盘", value: host.diskPercent)
                Spacer(minLength: 0)
            }
        }
    }

    private var accessibilityText: String {
        switch health {
        case .offline:
            return "\(host.name)，\(statusTrailingText)"
        case .noData:
            return "\(host.name)，等待数据"
        case .normal, .attention:
            let state = health == .attention ? "需要关注" : "正常"
            return "\(host.name)，\(state)，CPU \(MobileFormat.percent(host.cpuPercent))，内存 \(MobileFormat.percent(host.memoryPercent))，磁盘 \(MobileFormat.percent(host.diskPercent))"
        }
    }

    static func offlineDurationLabel(sampledAt: Date?, now: Date = Date()) -> String {
        guard let sampledAt else { return "离线" }
        let seconds = max(0, Int(now.timeIntervalSince(sampledAt)))
        if seconds < 60 {
            return "离线不足 1 分钟"
        }
        let minutes = seconds / 60
        if minutes < 60 {
            return "离线 \(minutes) 分钟"
        }
        let hours = minutes / 60
        if hours < 24 {
            return "离线 \(hours) 小时"
        }
        return "离线 \(hours / 24) 天"
    }
}

// MARK: - Previews (IOS-WATCH-EXECUTION.md §4: All Host Row States, Dark & Light)

#if DEBUG
private enum FleetHostRowPreviewData {
    static let now = Date()

    static func curve(_ vals: [Double]) -> [SnapshotPoint] {
        vals.enumerated().map { idx, v in
            SnapshotPoint(sampledAt: now.addingTimeInterval(Double(idx - vals.count) * 3), value: v)
        }
    }

    static let normal = HostSnapshot(
        hostID: UUID(), name: "mysql-01", status: .connected, sampledAt: now,
        cpuPercent: 12, memoryPercent: 78, diskPercent: 40,
        cpuHistory: curve([10, 14, 12, 18, 11, 13, 12, 12])
    )

    static let attention = HostSnapshot(
        hostID: UUID(), name: "prod-01", status: .connected, sampledAt: now,
        cpuPercent: 94, memoryPercent: 42, diskPercent: 63,
        cpuHistory: curve([40, 52, 61, 70, 82, 91, 88, 94])
    )

    static let offline = HostSnapshot(
        hostID: UUID(), name: "staging", status: .disconnected,
        sampledAt: now.addingTimeInterval(-300)
    )

    static let noData = HostSnapshot(
        hostID: UUID(), name: "fresh-node-01", status: .disconnected, sampledAt: nil
    )

    static let longName = HostSnapshot(
        hostID: UUID(), name: "prod-eu-west-kubernetes-ingress-worker-node-01",
        status: .connected, sampledAt: now,
        cpuPercent: 55, memoryPercent: 64, diskPercent: 71,
        cpuHistory: curve([20, 48, 70, 62, 58, 44, 60, 55])
    )
}

private struct FleetHostRowPreviewGallery: View {
    var body: some View {
        VStack(spacing: 0) {
            FleetHostRow(host: FleetHostRowPreviewData.normal, health: .normal)
            Divider().overlay(MobilePalette.line)
            FleetHostRow(host: FleetHostRowPreviewData.attention, health: .attention)
            Divider().overlay(MobilePalette.line)
            FleetHostRow(host: FleetHostRowPreviewData.offline, health: .offline)
            Divider().overlay(MobilePalette.line)
            FleetHostRow(host: FleetHostRowPreviewData.noData, health: .noData)
            Divider().overlay(MobilePalette.line)
            FleetHostRow(host: FleetHostRowPreviewData.longName, health: .normal)
        }
        .padding(.leading, 14)
        .background(MobilePalette.surface, in: RoundedRectangle(cornerRadius: MobileMetrics.groupCornerRadius, style: .continuous))
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(MobilePalette.background)
    }
}

#Preview("主机行 · 深色全状态") {
    FleetHostRowPreviewGallery()
        .preferredColorScheme(.dark)
}

#Preview("主机行 · 浅色全状态") {
    FleetHostRowPreviewGallery()
        .preferredColorScheme(.light)
}

#Preview("主机行 · AX3 深色") {
    FleetHostRowPreviewGallery()
        .environment(\.dynamicTypeSize, .accessibility3)
        .preferredColorScheme(.dark)
}

#Preview("主机行 · AX3 浅色") {
    FleetHostRowPreviewGallery()
        .environment(\.dynamicTypeSize, .accessibility3)
        .preferredColorScheme(.light)
}
#endif
