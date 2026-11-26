import SwiftUI
import WidgetKit
import SSHMonShared

struct MonitorComplicationView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.widgetRenderingMode) private var renderingMode
    let entry: MonitorWatchEntry

    private var core: [(String, Double?)] {
        let values = [("C", entry.host?.cpuPercent), ("M", entry.host?.memoryPercent), ("D", entry.host?.diskPercent)]
        let first = entry.metric == .cpu ? 0 : (entry.metric == .memory ? 1 : 2)
        return [values[first]] + values.enumerated().filter { $0.offset != first }.map(\.element)
    }

    var body: some View {
        Group {
            switch family {
            case .accessoryCircular:
                CompactResourceReadings(
                    host: entry.host,
                    stale: entry.stale,
                    firstIndex: entry.metric == .cpu ? 0 : (entry.metric == .memory ? 1 : 2)
                )
                .widgetLabel { Text(entry.stale ? entry.status : "C / M / D %") }
            case .accessoryCorner:
                Text(core.map { $0.1.flatMap { $0.isFinite ? String(format: "%.0f", $0) : nil } ?? "—" }.joined(separator: "·"))
                    .font(.system(size: 10, weight: .semibold, design: .rounded)).monospacedDigit()
                    .contentTransition(.numericText())
                    .lineLimit(1).minimumScaleFactor(0.8)
                    .widgetCurvesContent()
                    .widgetLabel { Text(entry.stale ? entry.status : "C / M / D %") }
            case .accessoryInline:
                Text("\(entry.stale ? "! " : "")C\(WatchFormat.percent(entry.host?.cpuPercent)) M\(WatchFormat.percent(entry.host?.memoryPercent)) D\(WatchFormat.percent(entry.host?.diskPercent))")
                    .contentTransition(.numericText())
            default:
                InstrumentWidget(
                    style: entry.style,
                    host: entry.host,
                    hosts: entry.hosts,
                    now: entry.date,
                    failed: entry.failed,
                    message: entry.status
                )
            }
        }
        .invalidatableContent()
        .containerBackground(for: .widget) { renderingMode == .fullColor ? WatchPalette.surface : Color.clear }
        .widgetURL(deepLink)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilitySummary)
    }

    private var deepLink: URL {
        guard let host = entry.host else { return URL(string: "sshmon-watch://settings")! }
        return URL(string: "sshmon-watch://host/\(host.hostID.uuidString)")!
    }

    private var accessibilitySummary: String {
        if entry.style == .fleet, !entry.hosts.isEmpty {
            return entry.hosts.map { host in
                let stale = entry.failed || host.isStale(at: entry.date, maximumAge: MonitorWatchEntry.maximumAge)
                return "\(host.name)，\(stale ? "旧快照，" : "")CPU \(WatchFormat.percent(host.cpuPercent))，内存 \(WatchFormat.percent(host.memoryPercent))，磁盘 \(WatchFormat.percent(host.diskPercent))，采样于 \(WatchFormat.time(host.sampledAt))"
            }.joined(separator: "；")
        }
        return "\(entry.host?.name ?? "SSH Mon")，\(entry.status)，CPU \(WatchFormat.percent(entry.host?.cpuPercent))，内存 \(WatchFormat.percent(entry.host?.memoryPercent))，磁盘 \(WatchFormat.percent(entry.host?.diskPercent))，下载 \(WatchFormat.rate(entry.host?.receiveBytesPerSecond))，上传 \(WatchFormat.rate(entry.host?.sendBytesPerSecond))，采样于 \(WatchFormat.time(entry.host?.sampledAt))"
    }
}
