import SSHMonShared
import SwiftUI
import WidgetKit

struct HostWidgetView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.widgetRenderingMode) private var renderingMode
    @Environment(\.colorScheme) private var colorScheme
    let entry: MonitorEntry

    var body: some View {
        let theme = OpsWidgetTheme(renderingMode: renderingMode, colorScheme: colorScheme)
        Group {
            if let host = entry.hosts.first {
                let health = WidgetHostHealth.evaluate(host, at: entry.date, isPreview: entry.isPreview)
                let stale = !entry.isPreview && host.isStale(at: entry.date, maximumAge: WidgetSnapshotContract.maximumAge)
                if family == .systemSmall {
                    smallHostLayout(host: host, health: health, stale: stale, theme: theme)
                } else {
                    mediumHostLayout(host: host, health: health, stale: stale, theme: theme)
                }
            } else {
                EmptySnapshot(message: entry.message ?? "尚无快照")
            }
        }
        .containerBackground(for: .widget) {
            theme.containerSurface
        }
    }

    private func smallHostLayout(
        host: HostSnapshot,
        health: WidgetHostHealth,
        stale: Bool,
        theme: OpsWidgetTheme
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                StatusIndicatorDot(health: health, size: 7)
                Text(host.name)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 2)
                if stale {
                    Image(systemName: "clock.badge.exclamationmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 10) {
                MetricBarTile(label: "CPU", value: host.cpuPercent, kind: .cpu, stale: stale, compact: true)
                MetricBarTile(label: "内存", value: host.memoryPercent, kind: .memory, stale: stale, compact: true)
            }
            .opacity(health.isDimmed ? 0.72 : 1)

            CPUCurve(host: host, stale: stale)
                .frame(minHeight: 16, maxHeight: 22)

            HStack(spacing: 5) {
                networkRatePair(host: host, stale: stale, theme: theme, compact: true)
                Spacer(minLength: 2)
                if let aux = smallAuxiliaryReadout(host: host) {
                    Text(aux)
                        .foregroundStyle(.secondary)
                }
            }
            .font(.system(size: 9.5, weight: .medium, design: .rounded))
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.78)

            Spacer(minLength: 0)

            HStack(spacing: 4) {
                Text(entry.isPreview ? "示例数据" : health.badgeLabel)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(health == .highLoad || health == .error ? theme.healthColor(health) : .secondary)
                    .lineLimit(1)
                Spacer(minLength: 2)
                CaptureTime(host: host, compact: true)
            }
        }
        .widgetURL(entry.isPreview ? nil : WidgetSnapshotContract.hostURL(host.hostID))
    }

    private func mediumHostLayout(
        host: HostSnapshot,
        health: WidgetHostHealth,
        stale: Bool,
        theme: OpsWidgetTheme
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                StatusIndicatorDot(health: health, size: 7.5)
                Text(host.name)
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 6)
                StatusBadgePill(
                    text: WidgetHostHealth.stateDescription(host, at: entry.date, isPreview: entry.isPreview),
                    health: health
                )
            }

            HStack(spacing: 14) {
                MetricBarTile(label: "CPU", value: host.cpuPercent, kind: .cpu, stale: stale, compact: false)
                MetricBarTile(label: "内存", value: host.memoryPercent, kind: .memory, stale: stale, compact: false)
                if let diskPercent = host.diskPercent {
                    MetricBarTile(label: "磁盘", value: diskPercent, kind: .disk, stale: stale, compact: false)
                }
            }
            .opacity(health.isDimmed ? 0.72 : 1)

            CPUCurve(host: host, stale: stale)
                .frame(minHeight: 20, maxHeight: 28)

            HStack(spacing: 10) {
                networkRatePair(host: host, stale: stale, theme: theme, compact: false)
                if let temp = WidgetMetricFormatter.temperatureText(host.temperatureCelsius) {
                    HStack(spacing: 2.5) {
                        Image(systemName: "thermometer.medium")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text(temp)
                    }
                    .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                CaptureTime(host: host, compact: false)
            }
            .font(.system(size: 10.5, weight: .medium, design: .rounded))
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.82)
        }
        .widgetURL(entry.isPreview ? nil : WidgetSnapshotContract.hostURL(host.hostID))
    }

    @ViewBuilder
    private func networkRatePair(
        host: HostSnapshot,
        stale: Bool,
        theme: OpsWidgetTheme,
        compact: Bool
    ) -> some View {
        HStack(spacing: compact ? 6 : 10) {
            HStack(spacing: 2) {
                Text("↓")
                    .foregroundStyle(stale ? .secondary : theme.blue)
                    .widgetAccentable(!stale && !theme.isFullColor)
                Text(WidgetMetricFormatter.rate(host.receiveBytesPerSecond, compact: compact))
                    .foregroundStyle(theme.isFullColor && !stale ? theme.blue : .primary.opacity(stale ? 0.65 : 0.9))
            }
            HStack(spacing: 2) {
                Text("↑")
                    .foregroundStyle(stale ? .secondary : theme.mint)
                    .widgetAccentable(!stale)
                Text(WidgetMetricFormatter.rate(host.sendBytesPerSecond, compact: compact))
                    .foregroundStyle(theme.isFullColor && !stale ? theme.mint : .primary.opacity(stale ? 0.65 : 0.9))
            }
        }
    }

    private func smallAuxiliaryReadout(host: HostSnapshot) -> String? {
        let temp = WidgetMetricFormatter.temperatureText(host.temperatureCelsius)?.replacingOccurrences(of: " ", with: "")
        let disk = host.diskPercent.map { "盘\(WidgetMetricFormatter.percent($0))" }
        switch (temp, disk) {
        case let (temp?, disk?):
            return "\(disk)·\(temp)"
        case let (temp?, nil):
            return temp
        case let (nil, disk?):
            return disk
        case (nil, nil):
            return nil
        }
    }
}
