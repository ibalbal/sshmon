import SSHMonShared
import SwiftUI
import WidgetKit

struct FleetWidgetView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.widgetRenderingMode) private var renderingMode
    @Environment(\.colorScheme) private var colorScheme
    let entry: MonitorEntry

    private var maxVisibleHosts: Int {
        family == .systemMedium ? 3 : 5
    }

    var body: some View {
        let theme = OpsWidgetTheme(renderingMode: renderingMode, colorScheme: colorScheme)
        let isMedium = family == .systemMedium
        let visibleHosts = Array(entry.hosts.prefix(maxVisibleHosts))
        let overflowCount = max(0, entry.hosts.count - visibleHosts.count)
        let onlineCount = entry.hosts.filter {
            WidgetHostHealth.evaluate($0, at: entry.date, isPreview: entry.isPreview).isLive
        }.count

        Group {
            if entry.hosts.isEmpty {
                EmptySnapshot(message: entry.message ?? "尚无快照")
            } else {
                VStack(alignment: .leading, spacing: isMedium ? 5 : 8) {
                    fleetHeader(
                        total: entry.hosts.count,
                        online: onlineCount,
                        overflow: overflowCount,
                        isMedium: isMedium,
                        theme: theme
                    )

                    VStack(spacing: isMedium ? 4 : 6) {
                        ForEach(Array(visibleHosts.enumerated()), id: \.element.id) { index, host in
                            fleetHostRow(host: host, isMedium: isMedium, theme: theme)
                            if isMedium && index < visibleHosts.count - 1 {
                                Rectangle()
                                    .fill(theme.hairline)
                                    .frame(height: 0.6)
                            }
                        }
                    }

                    Spacer(minLength: 0)

                    if !isMedium || visibleHosts.count < 3 {
                        Text(
                            overflowCount > 0
                                ? "另有 \(overflowCount) 台 · 点击主机打开悬浮面板"
                                : "系统按预算刷新 · 点击主机打开悬浮面板"
                        )
                        .font(.system(size: 10, weight: .regular))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    }
                }
            }
        }
        .containerBackground(for: .widget) {
            theme.containerSurface
        }
    }

    private func fleetHeader(
        total: Int,
        online: Int,
        overflow: Int,
        isMedium: Bool,
        theme: OpsWidgetTheme
    ) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "server.rack")
                .font(.system(size: isMedium ? 11.5 : 13, weight: .semibold))
                .foregroundStyle(theme.mint)
                .widgetAccentable()
            Text("服务器摘要")
                .font(.system(size: isMedium ? 13 : 14.5, weight: .semibold))
                .lineLimit(1)
            Spacer(minLength: 6)
            Text(fleetSummaryBadgeText(total: total, online: online, overflow: overflow, isMedium: isMedium))
                .font(.system(size: 10.5, weight: .medium, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private func fleetSummaryBadgeText(total: Int, online: Int, overflow: Int, isMedium: Bool) -> String {
        if entry.isPreview {
            return "示例 · \(min(total, maxVisibleHosts)) 台"
        }
        if isMedium && overflow > 0 {
            return "\(online)/\(total) 在线 · +\(overflow)"
        }
        return "\(online)/\(total) 在线"
    }

    private func fleetHostRow(
        host: HostSnapshot,
        isMedium: Bool,
        theme: OpsWidgetTheme
    ) -> some View {
        let health = WidgetHostHealth.evaluate(host, at: entry.date, isPreview: entry.isPreview)
        let stale = !entry.isPreview && host.isStale(at: entry.date, maximumAge: WidgetSnapshotContract.maximumAge)

        return Link(destination: WidgetSnapshotContract.hostURL(host.hostID)) {
            VStack(alignment: .leading, spacing: isMedium ? 2 : 4) {
                HStack(spacing: 6) {
                    StatusIndicatorDot(health: health, size: isMedium ? 6.5 : 7)
                    Text(host.name)
                        .font(.system(size: isMedium ? 12.5 : 13, weight: .semibold))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    fleetMetricColumn(
                        label: "CPU",
                        value: host.cpuPercent,
                        kind: .cpu,
                        stale: stale,
                        showMiniBar: !isMedium,
                        width: isMedium ? 58 : 64,
                        theme: theme
                    )
                    fleetMetricColumn(
                        label: "内存",
                        value: host.memoryPercent,
                        kind: .memory,
                        stale: stale,
                        showMiniBar: !isMedium,
                        width: isMedium ? 58 : 64,
                        theme: theme
                    )
                    fleetMetricColumn(
                        label: "磁盘",
                        value: host.diskPercent,
                        kind: .disk,
                        stale: stale,
                        showMiniBar: !isMedium,
                        width: isMedium ? 58 : 64,
                        theme: theme
                    )
                }

                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Text("↓ \(WidgetMetricFormatter.rate(host.receiveBytesPerSecond, compact: true))")
                            .foregroundStyle(theme.isFullColor && !stale ? theme.blue : .secondary)
                        Text("↑ \(WidgetMetricFormatter.rate(host.sendBytesPerSecond, compact: true))")
                            .foregroundStyle(theme.isFullColor && !stale ? theme.mint : .secondary)
                    }
                    .font(.system(size: 10, weight: .medium, design: .rounded))
                    .monospacedDigit()

                    Spacer(minLength: 4)

                    HStack(spacing: 4) {
                        Text(entry.isPreview ? "快照" : health.badgeLabel)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(health == .highLoad || health == .error ? theme.healthColor(health) : .secondary)
                        Text("·")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                        CaptureTime(host: host, compact: true)
                    }
                }
            }
            .padding(.horizontal, isMedium ? 0 : 8)
            .padding(.vertical, isMedium ? 1 : 5)
            .background {
                if !isMedium {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(theme.rowSurface)
                }
            }
            .opacity(health.isDimmed ? 0.68 : 1)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func fleetMetricColumn(
        label: String,
        value: Double?,
        kind: MetricKind,
        stale: Bool,
        showMiniBar: Bool,
        width: CGFloat,
        theme: OpsWidgetTheme
    ) -> some View {
        let isWarning = (value ?? 0) >= WidgetHostHealth.highLoadThreshold
        let shouldAccent = !stale && (kind == .cpu || isWarning)
        return VStack(alignment: .trailing, spacing: 2) {
            HStack(spacing: 3) {
                Text(label)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(WidgetMetricFormatter.percent(value))
                    .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .foregroundStyle(theme.valueForeground(for: kind, value: value, stale: stale, emphasizePrimary: false))
                    .widgetAccentable(shouldAccent)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.85)

            if showMiniBar {
                UtilizationBar(value: value, kind: kind, stale: stale, height: 2.6)
            }
        }
        .frame(width: width, alignment: .trailing)
    }
}
