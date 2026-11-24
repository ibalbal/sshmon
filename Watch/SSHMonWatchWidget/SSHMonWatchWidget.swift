import AppIntents
import SwiftUI
import WidgetKit
import SSHMonShared

enum ComplicationMetric: String, AppEnum {
    case cpu, memory, disk
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "指标"
    static let caseDisplayRepresentations: [ComplicationMetric: DisplayRepresentation] = [
        .cpu: "CPU", .memory: "内存", .disk: "磁盘容量"
    ]
    var title: String { switch self { case .cpu: "CPU"; case .memory: "内存"; case .disk: "磁盘" } }
    func value(in host: HostSnapshot?) -> Double? {
        switch self { case .cpu: host?.cpuPercent; case .memory: host?.memoryPercent; case .disk: host?.diskPercent }
    }
}

enum ComplicationLayout: String, AppEnum {
    case resources, network
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "矩形内容"
    static let caseDisplayRepresentations: [ComplicationLayout: DisplayRepresentation] = [
        .resources: "CPU / 内存 / 磁盘",
        .network: "网络与三项资源"
    ]
}

struct ComplicationHost: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "服务器"
    static let defaultQuery = ComplicationHostQuery()
    var id: String
    var name: String
    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)")
    }
    var hostID: UUID? { WatchSyncContract.parseComplicationHostID(id) }
}

struct ComplicationHostQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [ComplicationHost] {
        let available = WatchConnection.cached()?.hosts ?? []
        // Keep removed hosts identifiable so a widget never silently switches machines,
        // while seamlessly resolving legacy "mac:<uuid>" / "server:<uuid>" complication IDs.
        return identifiers.compactMap { rawID in
            guard let uuid = WatchSyncContract.parseComplicationHostID(rawID) else { return nil }
            if let found = available.first(where: { $0.hostID == uuid }) {
                return ComplicationHost(id: rawID, name: found.name)
            }
            return ComplicationHost(id: rawID, name: "服务器已移除")
        }
    }

    func suggestedEntities() async throws -> [ComplicationHost] { Self.all() }

    static func all() -> [ComplicationHost] {
        (WatchConnection.cached()?.hosts ?? []).map {
            ComplicationHost(id: $0.hostID.uuidString, name: $0.name)
        }
    }
}

struct MonitorComplicationIntent: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "SSH Mon"
    static let description = IntentDescription("选择一台服务器与核心指标。可在表盘和智能叠放中添加多个监控组件。")
    @Parameter(title: "服务器") var host: ComplicationHost?
    @Parameter(title: "圆形首项", default: .cpu) var metric: ComplicationMetric
    @Parameter(title: "矩形内容", default: .resources) var layout: ComplicationLayout
}

struct MonitorHostIntent: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "选择服务器"
    static let description = IntentDescription("组件固定保留 CPU、内存与磁盘，可独立选择服务器。")
    @Parameter(title: "服务器") var host: ComplicationHost?
}

struct MonitorWatchEntry: TimelineEntry {
    var date: Date
    let host: HostSnapshot?
    let metric: ComplicationMetric
    var layout: ComplicationLayout = .resources
    var style: WatchWidgetStyle = .resources
    var hosts: [HostSnapshot] = []
    var failed = false
    var configured = true
    var appGroupUnavailable = false
    var hostRemoved = false
    var preview = false
    // WidgetKit scheduling is not a realtime sampling clock. The sample time is always visible.
    static let maximumAge = WatchDisplayPolicy.maximumAge
    var stale: Bool { failed || host?.isStale(at: date, maximumAge: Self.maximumAge) != false }
    var value: Double? { metric.value(in: host) }
    var status: String {
        if preview { return "预览" }
        if !configured { return appGroupUnavailable ? "需签名共享组" : "请在 iPhone 配对" }
        if failed { return "连接失败" }
        guard let host else { return hostRemoved ? "服务器已移除" : "暂无服务器" }
        switch host.status {
        case .connecting: return "采样中"
        case .disconnected: return "已断开"
        case .error: return "采集失败"
        case .connected:
            if stale { return "数据过期" }
            if [host.cpuPercent, host.memoryPercent, host.diskPercent].contains(where: { ($0 ?? 0) >= 90 }) { return "高占用" }
            return "快照"
        }
    }
    var tint: Color {
        if let host, host.status == .disconnected || host.status == .error {
            return WatchPalette.critical
        }
        if stale { return WatchPalette.secondary }
        return (value ?? 0) >= 90 ? WatchPalette.warning : WatchPalette.accent
    }
    static var sample: Self {
        let now = Date()
        let hosts = (0..<3).map { index in
            let value = [23.0, 13, 94][index]
            return HostSnapshot(
                hostID: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", index + 1))!,
                name: ["production-01", "mysql-01", "worker-01"][index],
                status: .connected,
                sampledAt: now,
                cpuPercent: value,
                memoryPercent: [62, 79, 42][index],
                receiveBytesPerSecond: 2_400_000,
                sendBytesPerSecond: 186_000,
                diskPercent: [48, 65, 76][index],
                cpuHistory: (0..<30).map { SnapshotPoint(sampledAt: now.addingTimeInterval(Double($0 - 29) * 2), value: min(100, value + sin(Double($0)) * 5)) },
                memoryHistory: (0..<30).map { SnapshotPoint(sampledAt: now.addingTimeInterval(Double($0 - 29) * 2), value: [62.0, 79, 42][index] + sin(Double($0) / 4) * 2) }
            )
        }
        return Self(date: now, host: hosts[0], metric: .cpu, hosts: hosts, preview: true)
    }
}

struct MonitorWatchProvider: AppIntentTimelineProvider {
    var style: WatchWidgetStyle? = nil

    private func resolvedStyle(_ configuration: MonitorComplicationIntent) -> WatchWidgetStyle {
        style ?? (configuration.layout == .network ? .network : .resources)
    }

    func recommendations() -> [AppIntentRecommendation<MonitorComplicationIntent>] {
        let hosts = Array(ComplicationHostQuery.all().prefix(12))
        if hosts.isEmpty {
            return [AppIntentRecommendation(intent: MonitorComplicationIntent(), description: "SSH Mon")]
        }
        return hosts.map { host in
            let intent = MonitorComplicationIntent()
            intent.host = host
            return AppIntentRecommendation(intent: intent, description: host.name)
        }
    }

    func placeholder(in context: Context) -> MonitorWatchEntry {
        var entry = MonitorWatchEntry.sample
        entry.style = style ?? .resources
        return entry
    }

    func snapshot(for configuration: MonitorComplicationIntent, in context: Context) async -> MonitorWatchEntry {
        if context.isPreview {
            var entry = MonitorWatchEntry.sample
            entry.style = resolvedStyle(configuration)
            return entry
        }
        return await entry(for: configuration)
    }

    func timeline(for configuration: MonitorComplicationIntent, in context: Context) async -> Timeline<MonitorWatchEntry> {
        let value = await entry(for: configuration)
        var entries = [value]
        let visible = value.style == .fleet ? value.hosts : value.host.map { [$0] } ?? []
        if !value.failed {
            for expiry in WatchDisplayPolicy.expiryDates(visible, after: value.date) {
                var expired = value
                expired.date = expiry
                entries.append(expired)
            }
        }
        return Timeline(entries: entries, policy: .after(Date().addingTimeInterval(WatchDisplayPolicy.refreshInterval)))
    }

    private func entry(for configuration: MonitorComplicationIntent) async -> MonitorWatchEntry {
        let displayStyle = resolvedStyle(configuration)
        let now = Date()
        var catalog = WatchConnection.cached()
        let cacheUpdatedAt = WatchConnection.lastCacheUpdatedAt
        let serverURL = WatchConnection.serverURL
        let token = WatchCredential.read()
        let hasCloudFallback = !serverURL.isEmpty && !token.isEmpty

        guard catalog != nil || hasCloudFallback || WatchConnection.isPaired else {
            return MonitorWatchEntry(
                date: now,
                host: nil,
                metric: configuration.metric,
                layout: configuration.layout,
                style: displayStyle,
                configured: false,
                appGroupUnavailable: !WatchConnection.isAppGroupAvailable
            )
        }

        // L1 Cache Check: If WatchCatalog was pushed via WCSession (or refreshed) within the last
        // 12 minutes, serve the App Group cache directly with zero network radio wakeups.
        // L2 Cloud Fallback: If cache is older than 12 minutes and cloud credentials exist,
        // fetch aggregated multi-host snapshots from sshmon-server and update the shared cache.
        var failed = false
        let isFreshCache = WatchSyncContract.isFreshWidgetCache(
            hasCatalog: catalog != nil,
            updatedAt: cacheUpdatedAt,
            now: now
        )
        if !isFreshCache, hasCloudFallback {
            do {
                let fetched = try await WatchFetcher.fetch(address: serverURL, token: token)
                if WatchConnection.serverURL == serverURL {
                    catalog = fetched
                    WatchConnection.save(fetched, channel: .cloudServer, syncedAt: fetched.generatedAt)
                } else {
                    let latestCached = WatchConnection.cached()
                    guard latestCached != nil || WatchConnection.isConfigured else {
                        return MonitorWatchEntry(
                            date: .now,
                            host: nil,
                            metric: configuration.metric,
                            layout: configuration.layout,
                            style: displayStyle,
                            configured: false,
                            appGroupUnavailable: !WatchConnection.isAppGroupAvailable
                        )
                    }
                    catalog = latestCached
                }
            } catch {
                let latestCached = WatchConnection.cached()
                if WatchSyncContract.isFreshWidgetCache(
                    hasCatalog: latestCached != nil,
                    updatedAt: WatchConnection.lastCacheUpdatedAt,
                    now: Date()
                ) {
                    catalog = latestCached
                } else {
                    failed = true
                }
            }
        }

        let hosts = catalog?.hosts ?? []
        let host: HostSnapshot?
        var hostRemoved = false
        if let selected = configuration.host, let targetID = selected.hostID {
            host = hosts.first { $0.hostID == targetID }
            hostRemoved = host == nil && !hosts.isEmpty
        } else if displayStyle == .attention {
            host = WatchDisplayPolicy.attentionHost(hosts, at: now)
        } else if let defaultID = WatchConnection.selectedWidgetHostID {
            host = hosts.first { $0.hostID == defaultID } ?? hosts.first
        } else {
            host = hosts.first
        }

        return MonitorWatchEntry(
            date: now,
            host: host,
            metric: configuration.metric,
            layout: configuration.layout,
            style: displayStyle,
            hosts: WatchDisplayPolicy.fleet(hosts, preferredID: configuration.host?.hostID),
            failed: failed,
            hostRemoved: hostRemoved
        )
    }
}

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
                Text(core.map { $0.1.map { String(format: "%.0f", $0) } ?? "—" }.joined(separator: "·"))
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

struct FixedStyleProvider: AppIntentTimelineProvider {
    let style: WatchWidgetStyle
    private var base: MonitorWatchProvider { MonitorWatchProvider(style: style) }
    private func legacy(_ configuration: MonitorHostIntent) -> MonitorComplicationIntent {
        let value = MonitorComplicationIntent()
        value.host = configuration.host
        return value
    }
    func placeholder(in context: Context) -> MonitorWatchEntry { base.placeholder(in: context) }
    func recommendations() -> [AppIntentRecommendation<MonitorHostIntent>] {
        let hosts = Array(ComplicationHostQuery.all().prefix(12))
        if hosts.isEmpty { return [AppIntentRecommendation(intent: MonitorHostIntent(), description: style.title)] }
        return hosts.map { host in
            let intent = MonitorHostIntent()
            intent.host = host
            return AppIntentRecommendation(intent: intent, description: "\(host.name) · \(style.title)")
        }
    }
    func snapshot(for configuration: MonitorHostIntent, in context: Context) async -> MonitorWatchEntry {
        await base.snapshot(for: legacy(configuration), in: context)
    }
    func timeline(for configuration: MonitorHostIntent, in context: Context) async -> Timeline<MonitorWatchEntry> {
        await base.timeline(for: legacy(configuration), in: context)
    }
}

@main
struct SSHMonWatchWidgets: WidgetBundle {
    var body: some Widget {
        SSHMonComplication()
        TrendsWatchWidget()
        NetworkWatchWidget()
        StorageWatchWidget()
        FleetWatchWidget()
        AttentionWatchWidget()
    }
}

/// The original kind remains valid for already-installed complications.
struct SSHMonComplication: Widget {
    let kind = "SSHMonWatchHost"
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: kind, intent: MonitorComplicationIntent.self, provider: MonitorWatchProvider()) { entry in
            MonitorComplicationView(entry: entry)
        }
        .configurationDisplayName("综合监控")
        .description("CPU、内存、磁盘与上下行。小尺寸以 C / M / D 同时显示三项资源。")
        .supportedFamilies([.accessoryCircular, .accessoryRectangular, .accessoryInline, .accessoryCorner])
        .contentMarginsDisabled()
    }
}

@MainActor
private func instrumentConfiguration(_ style: WatchWidgetStyle) -> some WidgetConfiguration {
    AppIntentConfiguration(kind: "SSHMonWatch.\(style.rawValue)", intent: MonitorHostIntent.self,
                           provider: FixedStyleProvider(style: style)) { entry in
        MonitorComplicationView(entry: entry)
    }
    .configurationDisplayName(style.title)
    .description(style.subtitle + "。每款始终显示 CPU、内存和磁盘。")
    .supportedFamilies([.accessoryRectangular])
    .contentMarginsDisabled()
}

struct TrendsWatchWidget: Widget {
    var body: some WidgetConfiguration { instrumentConfiguration(.trends) }
}

struct NetworkWatchWidget: Widget {
    var body: some WidgetConfiguration { instrumentConfiguration(.network) }
}

struct StorageWatchWidget: Widget {
    var body: some WidgetConfiguration { instrumentConfiguration(.storage) }
}

struct FleetWatchWidget: Widget {
    var body: some WidgetConfiguration { instrumentConfiguration(.fleet) }
}

struct AttentionWatchWidget: Widget {
    var body: some WidgetConfiguration { instrumentConfiguration(.attention) }
}
