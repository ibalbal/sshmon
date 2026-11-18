import AppIntents
import Foundation
import ServerMonitorShared
import SwiftUI
import WidgetKit

private struct Catalog {
    let hosts: [HostSnapshot]
    let message: String?
    static func load() -> Catalog {
        guard let directory = WidgetSnapshotContract.sharedDirectory() else {
            return Catalog(hosts: [], message: "共享容器未配置。请使用同一团队签名并启用 App Group 的 App 与小组件。")
        }
        do { return Catalog(hosts: try WidgetSnapshotReader(directory: directory).catalog(), message: nil) }
        catch { return Catalog(hosts: [], message: "共享快照暂不可读。请打开主 App 检查共享容器。") }
    }
}

struct MonitoredHost: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "服务器"
    static let defaultQuery = HostQuery()
    var id: UUID
    var name: String
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }
}

struct HostQuery: EntityQuery {
    func entities(for identifiers: [UUID]) async throws -> [MonitoredHost] {
        Catalog.load().hosts.filter { identifiers.contains($0.hostID) }.map { MonitoredHost(id: $0.hostID, name: $0.name) }
    }
    func suggestedEntities() async throws -> [MonitoredHost] {
        Catalog.load().hosts.map { MonitoredHost(id: $0.hostID, name: $0.name) }
    }
}

struct HostConfiguration: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "服务器快照"
    static let description = IntentDescription("选择主 App 已采样的服务器。小组件不建立 SSH 连接。")
    @Parameter(title: "服务器") var host: MonitoredHost?
}

struct MonitorEntry: TimelineEntry {
    let date: Date
    let hosts: [HostSnapshot]
    let message: String?
    let isPreview: Bool
    static var placeholder: MonitorEntry {
        let date = Date(), id = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let host = HostSnapshot(hostID: id, name: "示例服务器", status: .connected, sampledAt: date,
            cpuPercent: 24, memoryPercent: 62, temperatureCelsius: nil, receiveBytesPerSecond: 12_800,
            sendBytesPerSecond: 3_200, diskPercent: 47,
            cpuHistory: (0..<30).map { SnapshotPoint(sampledAt: date.addingTimeInterval(Double($0 - 29)), value: Double(20 + $0 % 9)) })
        return MonitorEntry(date: date, hosts: [host], message: nil, isPreview: true)
    }
}

private func makeTimeline(_ entry: MonitorEntry) -> Timeline<MonitorEntry> {
    // A scheduled stale transition uses sample time, never WidgetKit's load time.
    let refresh = entry.date.addingTimeInterval(WidgetSnapshotContract.reloadInterval)
    let transitions = Set(entry.hosts.compactMap { host -> Date? in
        guard host.status == .connected, let sample = host.sampledAt else { return nil }
        let date = sample.addingTimeInterval(WidgetSnapshotContract.maximumAge + 1)
        return date > entry.date && date < refresh ? date : nil
    }).sorted()
    return Timeline(entries: [entry] + transitions.map { MonitorEntry(date: $0, hosts: entry.hosts, message: entry.message, isPreview: false) }, policy: .after(refresh))
}

struct HostProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> MonitorEntry { .placeholder }
    func snapshot(for configuration: HostConfiguration, in context: Context) async -> MonitorEntry {
        context.isPreview ? .placeholder : load(configuration)
    }
    func timeline(for configuration: HostConfiguration, in context: Context) async -> Timeline<MonitorEntry> {
        makeTimeline(load(configuration))
    }
    private func load(_ configuration: HostConfiguration) -> MonitorEntry {
        let catalog = Catalog.load()
        let selected = configuration.host.map { selected in catalog.hosts.filter { $0.hostID == selected.id } } ?? Array(catalog.hosts.prefix(1))
        let message = catalog.message ?? (selected.isEmpty ? (configuration.host == nil ? "打开主 App，添加服务器并完成首次采样。" : "此服务器已移除或尚无快照。请重新选择服务器。") : nil)
        return MonitorEntry(date: Date(), hosts: selected, message: message, isPreview: false)
    }
}

struct FleetProvider: TimelineProvider {
    func placeholder(in context: Context) -> MonitorEntry { .placeholder }
    func getSnapshot(in context: Context, completion: @escaping (MonitorEntry) -> Void) { completion(context.isPreview ? .placeholder : load()) }
    func getTimeline(in context: Context, completion: @escaping (Timeline<MonitorEntry>) -> Void) { completion(makeTimeline(load())) }
    private func load() -> MonitorEntry {
        let catalog = Catalog.load()
        return MonitorEntry(date: Date(), hosts: catalog.hosts, message: catalog.message ?? (catalog.hosts.isEmpty ? "打开主 App，添加服务器并完成首次采样。" : nil), isPreview: false)
    }
}

private func percent(_ value: Double?) -> String { value.map { String(format: "%.0f%%", $0) } ?? "—" }
private func rate(_ value: Double?) -> String {
    guard let value else { return "—" }
    if value >= 1_000_000 { return String(format: "%.1f MB/s", value / 1_000_000) }
    if value >= 1_000 { return String(format: "%.1f KB/s", value / 1_000) }
    return String(format: "%.0f B/s", value)
}
private func state(_ host: HostSnapshot, at date: Date) -> String {
    switch host.status {
    case .connecting: return "正在连接 · 快照"
    case .disconnected: return "已断开 · 最后快照"
    case .error: return "连接异常 · 最后快照"
    case .connected: return host.isStale(at: date, maximumAge: WidgetSnapshotContract.maximumAge) ? "数据已过期" : "状态快照"
    }
}
private let mint = Color(red: 0.42, green: 0.83, blue: 0.69)

private struct EmptySnapshot: View {
    let message: String
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("服务器快照", systemImage: "waveform.path.ecg.rectangle").font(.headline)
            Text(message).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Text("实时查看请打开悬浮面板").font(.caption2).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

private struct CaptureTime: View {
    let host: HostSnapshot
    var body: some View {
        HStack(spacing: 3) {
            Text("采样于")
            if let date = host.sampledAt { Text(date, style: .time) } else { Text("—") }
        }.font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        .accessibilityElement(children: .combine)
    }
}

private struct Metric: View {
    let label: String
    let value: String
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.caption2).foregroundStyle(.secondary)
            Text(value).font(.system(size: 23, weight: .semibold, design: .rounded)).monospacedDigit().minimumScaleFactor(0.7).lineLimit(1)
        }.frame(maxWidth: .infinity, alignment: .leading).accessibilityElement(children: .combine)
    }
}

private struct CPUCurve: View {
    let host: HostSnapshot
    var body: some View {
        GeometryReader { geometry in
            if let end = host.sampledAt {
                Path { path in
                    for segment in WidgetSnapshotContract.segments(host.cpuHistory, endingAt: end) {
                        for (index, point) in segment.enumerated() {
                            let x = point.sampledAt.timeIntervalSince(end.addingTimeInterval(-60)) / 60 * geometry.size.width
                            let y = (1 - (point.value ?? 0) / 100) * geometry.size.height
                            if index == 0 { path.move(to: CGPoint(x: x, y: y)) } else { path.addLine(to: CGPoint(x: x, y: y)) }
                        }
                    }
                }.stroke(mint, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
            }
        }.clipped().accessibilityLabel("CPU 最近 60 秒曲线，缺失样本留空，范围零至百分之百")
    }
}

struct HostWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: MonitorEntry
    var body: some View {
        Group {
            if let host = entry.hosts.first {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(host.name).font(.headline).lineLimit(1)
                        Spacer(minLength: 0)
                        Image(systemName: host.isStale(at: entry.date, maximumAge: WidgetSnapshotContract.maximumAge) ? "clock.badge.exclamationmark" : "server.rack").foregroundStyle(.secondary)
                    }
                    if family == .systemSmall {
                        Text(entry.isPreview ? "示例数据" : state(host, at: entry.date)).font(.caption2).foregroundStyle(.secondary)
                    }
                    HStack(spacing: 16) { Metric(label: "CPU", value: percent(host.cpuPercent)); Metric(label: "内存", value: percent(host.memoryPercent)) }
                        .opacity(host.isStale(at: entry.date, maximumAge: WidgetSnapshotContract.maximumAge) ? 0.6 : 1)
                    if family != .systemSmall {
                        CPUCurve(host: host).frame(height: 22)
                        HStack(spacing: 12) {
                            Text("↓ \(rate(host.receiveBytesPerSecond))").foregroundStyle(.blue)
                            Text("↑ \(rate(host.sendBytesPerSecond))").foregroundStyle(mint)
                            Spacer(minLength: 0)
                            Text(host.temperatureCelsius.map { String(format: "%.0f °C", $0) } ?? "温度 —")
                        }.font(.caption2).monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
                    } else { Spacer(minLength: 0) }
                    HStack(spacing: 4) {
                        if family != .systemSmall {
                            Text(entry.isPreview ? "示例数据" : state(host, at: entry.date)).font(.caption2).foregroundStyle(.secondary)
                            Spacer(minLength: 0)
                        }
                        CaptureTime(host: host)
                    }
                }.widgetURL(entry.isPreview ? nil : WidgetSnapshotContract.hostURL(host.hostID))
            } else { EmptySnapshot(message: entry.message ?? "尚无快照") }
        }.containerBackground(.background, for: .widget)
    }
}

struct FleetWidgetView: View {
    let entry: MonitorEntry
    var body: some View {
        Group {
            if entry.hosts.isEmpty { EmptySnapshot(message: entry.message ?? "尚无快照") }
            else {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Label("服务器摘要", systemImage: "server.rack").font(.headline)
                        Spacer()
                        Text(entry.isPreview ? "示例" : "\(entry.hosts.count) 台").font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(Array(entry.hosts.prefix(5))) { host in
                        Link(destination: WidgetSnapshotContract.hostURL(host.hostID)) {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(host.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                                    Spacer(minLength: 8)
                                    Text("CPU \(percent(host.cpuPercent))").frame(width: 67, alignment: .trailing)
                                    Text("内存 \(percent(host.memoryPercent))").frame(width: 70, alignment: .trailing)
                                }.font(.caption).monospacedDigit()
                                HStack {
                                    Text(state(host, at: entry.date)).font(.caption2).foregroundStyle(.secondary)
                                    Spacer(minLength: 4)
                                    CaptureTime(host: host)
                                }
                            }.opacity(host.isStale(at: entry.date, maximumAge: WidgetSnapshotContract.maximumAge) ? 0.6 : 1)
                        }.buttonStyle(.plain)
                    }
                    Spacer(minLength: 0)
                    Text(entry.hosts.count > 5 ? "另有 \(entry.hosts.count - 5) 台 · 点击主机打开悬浮面板" : "系统按预算刷新 · 点击主机打开悬浮面板").font(.caption2).foregroundStyle(.secondary)
                }
            }
        }.containerBackground(.background, for: .widget)
    }
}

struct HostWidget: Widget {
    let kind = WidgetSnapshotContract.kind
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: kind, intent: HostConfiguration.self, provider: HostProvider()) { HostWidgetView(entry: $0) }
            .configurationDisplayName("服务器快照")
            .description("选择一台服务器，查看最近采样的 CPU、内存和网络。")
            .supportedFamilies([.systemSmall, .systemMedium])
    }
}
struct FleetWidget: Widget {
    let kind = WidgetSnapshotContract.fleetKind
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: FleetProvider()) { FleetWidgetView(entry: $0) }
            .configurationDisplayName("多机摘要")
            .description("最多显示五台服务器的最近快照。点击打开对应悬浮面板。")
            .supportedFamilies([.systemLarge])
    }
}
@main
struct ServerMonitorWidgets: WidgetBundle {
    var body: some Widget { HostWidget(); FleetWidget() }
}
