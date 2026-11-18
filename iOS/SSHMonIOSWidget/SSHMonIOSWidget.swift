import AppIntents
import Foundation
import SSHMonShared
import SwiftUI
import WidgetKit

struct IOSHostEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "监控主机"
    static let defaultQuery = IOSHostEntityQuery()

    var id: UUID
    var name: String
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }
}

struct IOSHostEntityQuery: EntityQuery {
    func entities(for identifiers: [UUID]) async throws -> [IOSHostEntity] {
        let hosts = IOSWidgetCatalogLoader.loadHosts()
        return hosts.filter { identifiers.contains($0.hostID) }.map { IOSHostEntity(id: $0.hostID, name: $0.name) }
    }

    func suggestedEntities() async throws -> [IOSHostEntity] {
        IOSWidgetCatalogLoader.loadHosts().map { IOSHostEntity(id: $0.hostID, name: $0.name) }
    }
}

struct IOSHostWidgetIntent: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "服务器监控"
    static let description = IntentDescription("选择一台服务器显示实时资源快照，点击直达主机详情。")
    @Parameter(title: "服务器") var host: IOSHostEntity?
}

enum IOSWidgetCatalogLoader {
    static func loadHosts() -> [HostSnapshot] {
        if let catalog = MobileAppGroupCache.loadCatalog(allowLocalFallback: false), !catalog.hosts.isEmpty {
            return catalog.hosts
        }
        if let dir = MobileAppGroupCache.containerDirectory(allowLocalFallback: false)?
            .appendingPathComponent(WidgetSnapshotContract.directoryName, isDirectory: true),
           let snapshots = try? WidgetSnapshotReader(directory: dir).catalog(),
           !snapshots.isEmpty {
            return snapshots
        }
        return []
    }
}

struct IOSWidgetEntry: TimelineEntry {
    let date: Date
    let host: HostSnapshot?
    let fleet: [HostSnapshot]
    let isPreview: Bool

    static var placeholder: IOSWidgetEntry {
        let now = Date()
        let id = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let curve = (0..<24).map { i in
            SnapshotPoint(sampledAt: now.addingTimeInterval(Double(i - 23) * 2.5), value: 32 + sin(Double(i) * 0.4) * 14)
        }
        let demo = HostSnapshot(
            hostID: id, name: "hk-prod-api-01", status: .connected, sampledAt: now,
            cpuPercent: 38, memoryPercent: 64, temperatureCelsius: 51,
            receiveBytesPerSecond: 3_600_000, sendBytesPerSecond: 1_120_000, diskPercent: 52,
            cpuHistory: curve, memoryHistory: curve
        )
        return IOSWidgetEntry(date: now, host: demo, fleet: [demo], isPreview: true)
    }
}

struct IOSHostTimelineProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> IOSWidgetEntry { .placeholder }

    func snapshot(for configuration: IOSHostWidgetIntent, in context: Context) async -> IOSWidgetEntry {
        context.isPreview ? .placeholder : makeEntry(configuration)
    }

    func timeline(for configuration: IOSHostWidgetIntent, in context: Context) async -> Timeline<IOSWidgetEntry> {
        let entry = makeEntry(configuration)
        let nextRefresh = Calendar.current.date(byAdding: .minute, value: 5, to: entry.date) ?? entry.date.addingTimeInterval(300)
        return Timeline(entries: [entry], policy: .after(nextRefresh))
    }

    private func makeEntry(_ configuration: IOSHostWidgetIntent) -> IOSWidgetEntry {
        let hosts = IOSWidgetCatalogLoader.loadHosts()
        let chosen = configuration.host.flatMap { sel in hosts.first(where: { $0.hostID == sel.id }) } ?? hosts.first
        return IOSWidgetEntry(date: Date(), host: chosen, fleet: hosts, isPreview: false)
    }
}

struct IOSHostWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: IOSWidgetEntry

    var body: some View {
        switch family {
        case .accessoryCircular:
            circularLockScreenView
        case .accessoryRectangular:
            rectangularLockScreenView
        case .systemSmall:
            smallHomeWidgetView
        default:
            mediumHomeWidgetView
        }
    }

    private var circularLockScreenView: some View {
        let cpu = (entry.host?.cpuPercent ?? 0) / 100.0
        return Gauge(value: min(1, max(0, cpu))) {
            Text("CPU")
                .font(.system(size: 9, weight: .bold))
        } currentValueLabel: {
            Text(MobileFormat.percent(entry.host?.cpuPercent))
                .font(.system(size: 12, weight: .bold, design: .rounded))
                .monospacedDigit()
        }
        .gaugeStyle(.accessoryCircular)
        .widgetURL(entry.host.map { WidgetSnapshotContract.hostURL($0.hostID) })
        .containerBackground(.fill.tertiary, for: .widget)
    }

    private var rectangularLockScreenView: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let host = entry.host {
                HStack(spacing: 4) {
                    Image(systemName: "server.rack")
                        .font(.system(size: 10))
                    Text(host.name)
                        .font(.system(size: 12, weight: .bold))
                        .lineLimit(1)
                }
                HStack(spacing: 8) {
                    Text("CPU \(MobileFormat.percent(host.cpuPercent))")
                    Text("内存 \(MobileFormat.percent(host.memoryPercent))")
                }
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .monospacedDigit()
                Text("磁盘 \(MobileFormat.percent(host.diskPercent)) · ↓\(MobileFormat.rate(host.receiveBytesPerSecond, compact: true))")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
            } else {
                Text("SSH Mon 监控")
                    .font(.system(size: 12, weight: .bold))
                Text("打开 iPhone App 同步服务器")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .widgetURL(entry.host.map { WidgetSnapshotContract.hostURL($0.hostID) })
        .containerBackground(.fill.tertiary, for: .widget)
    }

    private var smallHomeWidgetView: some View {
        Group {
            if let host = entry.host {
                let stale = !entry.isPreview && host.isStale(at: entry.date, maximumAge: 90)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(MobilePalette.statusColor(host, now: entry.date))
                            .frame(width: 7, height: 7)
                        Text(host.name)
                            .font(.system(size: 12.5, weight: .bold))
                            .foregroundStyle(MobilePalette.text)
                            .lineLimit(1)
                    }

                    VStack(alignment: .leading, spacing: 1) {
                        Text("CPU")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(MobilePalette.secondary)
                        Text(MobileFormat.percent(host.cpuPercent))
                            .font(.system(size: 28, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(MobilePalette.metricColor(host.cpuPercent, primaryTint: MobilePalette.mint, stale: stale))
                    }

                    Spacer(minLength: 0)

                    HStack {
                        Text("内存 \(MobileFormat.percent(host.memoryPercent))")
                        Spacer()
                        Text("盘 \(MobileFormat.percent(host.diskPercent))")
                    }
                    .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(MobilePalette.secondary)
                }
                .widgetURL(entry.isPreview ? nil : WidgetSnapshotContract.hostURL(host.hostID))
            } else {
                emptyHomePlaceholder
            }
        }
        .containerBackground(MobilePalette.background, for: .widget)
    }

    private var mediumHomeWidgetView: some View {
        Group {
            if let host = entry.host {
                let stale = !entry.isPreview && host.isStale(at: entry.date, maximumAge: 90)
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Circle()
                            .fill(MobilePalette.statusColor(host, now: entry.date))
                            .frame(width: 7, height: 7)
                        Text(host.name)
                            .font(.system(size: 13.5, weight: .bold))
                            .foregroundStyle(MobilePalette.text)
                            .lineLimit(1)
                        Spacer()
                        Text(MobileFormat.shortTime(host.sampledAt))
                            .font(.system(size: 10.5, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(MobilePalette.muted)
                    }

                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 12) {
                                compactReading("CPU", host.cpuPercent, tint: MobilePalette.mint, stale: stale)
                                compactReading("内存", host.memoryPercent, tint: MobilePalette.cyan, stale: stale)
                                compactReading("磁盘", host.diskPercent, tint: MobilePalette.amber, stale: stale)
                            }
                            HStack(spacing: 10) {
                                Text("↓ \(MobileFormat.rate(host.receiveBytesPerSecond, compact: true))")
                                    .foregroundStyle(MobilePalette.cyan)
                                Text("↑ \(MobileFormat.rate(host.sendBytesPerSecond, compact: true))")
                                    .foregroundStyle(MobilePalette.mint)
                            }
                            .font(.system(size: 11, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                        }

                        MobileDualSparkline(cpuPoints: host.cpuHistory, memoryPoints: host.memoryHistory, stale: stale)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .widgetURL(entry.isPreview ? nil : WidgetSnapshotContract.hostURL(host.hostID))
            } else {
                emptyHomePlaceholder
            }
        }
        .containerBackground(MobilePalette.background, for: .widget)
    }

    private func compactReading(_ label: String, _ value: Double?, tint: Color, stale: Bool) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(MobilePalette.secondary)
            Text(MobileFormat.percent(value))
                .font(.system(size: 18, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(MobilePalette.metricColor(value, primaryTint: tint, stale: stale))
        }
    }

    private var emptyHomePlaceholder: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("SSH Mon", systemImage: "waveform.path.ecg.rectangle")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(MobilePalette.mint)
            Text("打开主 App 登录组网账号或添加服务器以启用桌面快照。")
                .font(.system(size: 11))
                .foregroundStyle(MobilePalette.secondary)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct SSHMonIOSHostWidget: Widget {
    let kind = "SSHMonIOSHost"

    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: kind, intent: IOSHostWidgetIntent.self, provider: IOSHostTimelineProvider()) { entry in
            IOSHostWidgetView(entry: entry)
        }
        .configurationDisplayName("服务器实时仪表")
        .description("在主屏幕或锁屏查看 CPU、内存、磁盘与网速趋势。")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryCircular, .accessoryRectangular])
    }
}

@main
struct SSHMonIOSWidgetBundle: WidgetBundle {
    var body: some Widget {
        SSHMonIOSHostWidget()
    }
}
