import AppIntents
import Foundation
import SSHMonShared
import SwiftUI
import WidgetKit

// MARK: - Snapshot Catalog & AppIntents Configuration

private struct Catalog {
    let hosts: [HostSnapshot]
    let message: String?

    static func load() -> Catalog {
        guard let directory = WidgetSnapshotContract.sharedDirectory() else {
            return Catalog(hosts: [], message: "共享容器未配置。请使用同一团队签名并启用 App Group 的 App 与小组件。")
        }
        do {
            return Catalog(hosts: try WidgetSnapshotReader(directory: directory).catalog(), message: nil)
        } catch {
            return Catalog(hosts: [], message: "共享快照暂不可读。请打开主 App 检查共享容器。")
        }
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
        Catalog.load().hosts
            .filter { identifiers.contains($0.hostID) }
            .map { MonitoredHost(id: $0.hostID, name: $0.name) }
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

// MARK: - Timeline & Providers

struct MonitorEntry: TimelineEntry {
    let date: Date
    let hosts: [HostSnapshot]
    let message: String?
    let isPreview: Bool

    static var placeholder: MonitorEntry {
        let date = Date()
        let specs: [(String, String, Double, Double, Double?, Double, Double, Double)] = [
            ("00000000-0000-0000-0000-000000000001", "示例服务器", 24, 62, nil, 128_400, 34_200, 47),
            ("00000000-0000-0000-0000-000000000002", "db-primary-01", 41, 76, 52, 1_840_000, 620_000, 68),
            ("00000000-0000-0000-0000-000000000003", "worker-node-02", 68, 54, 58, 420_000, 910_000, 53),
            ("00000000-0000-0000-0000-000000000004", "edge-gateway-hk", 15, 38, nil, 3_600_000, 2_150_000, 31)
        ]
        let sampleHosts = specs.enumerated().map { index, item in
            let curve = (0..<31).map { step in
                let wave = sin(Double(step + index * 4) * 0.36) * 9.0 + cos(Double(step) * 0.75) * 3.5
                let sampleValue = min(98, max(4, item.2 + wave))
                return SnapshotPoint(sampledAt: date.addingTimeInterval(Double(step - 30) * 2), value: sampleValue)
            }
            return HostSnapshot(
                hostID: UUID(uuidString: item.0)!,
                name: item.1,
                status: .connected,
                sampledAt: date,
                cpuPercent: item.2,
                memoryPercent: item.3,
                temperatureCelsius: item.4,
                receiveBytesPerSecond: item.5,
                sendBytesPerSecond: item.6,
                diskPercent: item.7,
                cpuHistory: curve
            )
        }
        return MonitorEntry(date: date, hosts: sampleHosts, message: nil, isPreview: true)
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
    let entries = [entry] + transitions.map {
        MonitorEntry(date: $0, hosts: entry.hosts, message: entry.message, isPreview: false)
    }
    return Timeline(entries: entries, policy: .after(refresh))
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
        let selected = configuration.host.map { chosen in
            catalog.hosts.filter { $0.hostID == chosen.id }
        } ?? Array(catalog.hosts.prefix(1))
        let fallbackMessage: String? = selected.isEmpty
            ? (configuration.host == nil ? "打开主 App，添加服务器并完成首次采样。" : "此服务器已移除或尚无快照。请重新选择服务器。")
            : nil
        return MonitorEntry(date: Date(), hosts: selected, message: catalog.message ?? fallbackMessage, isPreview: false)
    }
}

struct FleetProvider: TimelineProvider {
    func placeholder(in context: Context) -> MonitorEntry { .placeholder }

    func getSnapshot(in context: Context, completion: @escaping (MonitorEntry) -> Void) {
        completion(context.isPreview ? .placeholder : load())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<MonitorEntry>) -> Void) {
        completion(makeTimeline(load()))
    }

    private func load() -> MonitorEntry {
        let catalog = Catalog.load()
        let fallback = catalog.hosts.isEmpty ? "打开主 App，添加服务器并完成首次采样。" : nil
        return MonitorEntry(date: Date(), hosts: catalog.hosts, message: catalog.message ?? fallback, isPreview: false)
    }
}

// MARK: - Formatting & Semantic Host Health

private let highLoadThreshold: Double = 90

private enum WidgetHostHealth: Equatable {
    case online
    case highLoad
    case connecting
    case stale
    case disconnected
    case error

    static func evaluate(_ host: HostSnapshot, at date: Date, isPreview: Bool) -> WidgetHostHealth {
        switch host.status {
        case .connecting:
            return .connecting
        case .disconnected:
            return .disconnected
        case .error:
            return .error
        case .connected:
            if !isPreview && host.isStale(at: date, maximumAge: WidgetSnapshotContract.maximumAge) {
                return .stale
            }
            let hasHighLoad = [host.cpuPercent, host.memoryPercent, host.diskPercent].contains { ($0 ?? 0) >= highLoadThreshold }
            return hasHighLoad ? .highLoad : .online
        }
    }

    var isLive: Bool {
        self == .online || self == .highLoad
    }

    var isDimmed: Bool {
        self == .stale || self == .disconnected
    }

    var badgeLabel: String {
        switch self {
        case .online: return "在线"
        case .highLoad: return "高占用"
        case .connecting: return "连接中"
        case .stale: return "已过期"
        case .disconnected: return "已断开"
        case .error: return "异常"
        }
    }
}

private func percent(_ value: Double?) -> String {
    guard let value, value.isFinite else { return "—" }
    return String(format: "%.0f%%", value)
}

private func rate(_ value: Double?, compact: Bool = false) -> String {
    guard var current = value, current.isFinite, current >= 0 else { return "—" }
    let units = compact ? ["B/s", "K/s", "M/s", "G/s"] : ["B/s", "KB/s", "MB/s", "GB/s"]
    var unitIndex = 0
    while current >= 1_000 && unitIndex < units.count - 1 {
        current /= 1_000
        unitIndex += 1
    }
    if unitIndex == 0 || current >= 100 {
        return String(format: compact ? "%.0f%@" : "%.0f %@", current, units[unitIndex])
    }
    return String(format: compact ? "%.1f%@" : "%.1f %@", current, units[unitIndex])
}

private func temperatureText(_ celsius: Double?) -> String? {
    guard let celsius, celsius.isFinite else { return nil }
    return String(format: "%.0f °C", celsius)
}

private func stateDescription(_ host: HostSnapshot, at date: Date, isPreview: Bool) -> String {
    if isPreview { return "示例数据" }
    switch WidgetHostHealth.evaluate(host, at: date, isPreview: false) {
    case .connecting: return "正在连接 · 快照"
    case .disconnected: return "已断开 · 最后快照"
    case .error: return "连接异常 · 最后快照"
    case .stale: return "数据已过期"
    case .highLoad: return "高负载 · 快照"
    case .online: return "状态快照"
    }
}

// MARK: - Vibrant & Full-Color Adaptive Server Ops Theme

private enum MetricKind {
    case cpu
    case memory
    case disk
}

private struct OpsWidgetTheme {
    let renderingMode: WidgetRenderingMode
    let colorScheme: ColorScheme

    var isFullColor: Bool { renderingMode == .fullColor }
    private var isDark: Bool { colorScheme == .dark }

    var mint: Color {
        guard isFullColor else { return .primary }
        return isDark ? Color(red: 0.22, green: 0.85, blue: 0.62) : Color(red: 0.06, green: 0.52, blue: 0.35)
    }

    var blue: Color {
        guard isFullColor else { return .primary.opacity(0.9) }
        return isDark ? Color(red: 0.34, green: 0.65, blue: 0.98) : Color(red: 0.12, green: 0.42, blue: 0.85)
    }

    var teal: Color {
        guard isFullColor else { return .primary.opacity(0.84) }
        return isDark ? Color(red: 0.36, green: 0.77, blue: 0.89) : Color(red: 0.09, green: 0.47, blue: 0.63)
    }

    var amber: Color {
        guard isFullColor else { return .primary }
        return isDark ? Color(red: 0.96, green: 0.64, blue: 0.08) : Color(red: 0.75, green: 0.41, blue: 0.02)
    }

    var coral: Color {
        guard isFullColor else { return .primary }
        return isDark ? Color(red: 0.97, green: 0.42, blue: 0.42) : Color(red: 0.78, green: 0.18, blue: 0.18)
    }

    var track: Color {
        guard isFullColor else { return .primary.opacity(0.16) }
        return isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.08)
    }

    var hairline: Color {
        guard isFullColor else { return .primary.opacity(0.13) }
        return isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.07)
    }

    var rowSurface: Color {
        guard isFullColor else { return .primary.opacity(0.06) }
        return isDark ? Color.white.opacity(0.045) : Color.black.opacity(0.035)
    }

    func healthColor(_ health: WidgetHostHealth) -> Color {
        guard isFullColor else {
            return health.isLive || health == .error ? .primary : .secondary
        }
        switch health {
        case .online: return mint
        case .highLoad, .connecting: return amber
        case .stale: return .secondary
        case .disconnected, .error: return coral
        }
    }

    func barTint(for kind: MetricKind, value: Double?, stale: Bool) -> Color {
        if stale {
            return isFullColor ? .secondary.opacity(0.55) : .primary.opacity(0.42)
        }
        guard let value, value.isFinite else {
            return isFullColor ? .secondary.opacity(0.4) : .primary.opacity(0.35)
        }
        if value >= highLoadThreshold { return amber }
        switch kind {
        case .cpu: return mint
        case .memory: return blue
        case .disk: return teal
        }
    }

    func valueForeground(for kind: MetricKind, value: Double?, stale: Bool, emphasizePrimary: Bool = true) -> Color {
        if stale {
            return isFullColor ? .secondary : .primary.opacity(0.62)
        }
        if let value, value.isFinite, value >= highLoadThreshold {
            return amber
        }
        if kind == .cpu && emphasizePrimary {
            return isFullColor ? mint : .primary
        }
        return .primary
    }

    @ViewBuilder
    var containerSurface: some View {
        if isFullColor {
            LinearGradient(
                colors: isDark
                    ? [Color(red: 0.105, green: 0.118, blue: 0.138), Color(red: 0.078, green: 0.086, blue: 0.102)]
                    : [Color(red: 0.988, green: 0.990, blue: 0.996), Color(red: 0.953, green: 0.961, blue: 0.976)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        } else {
            Color.clear
        }
    }
}

// MARK: - Reusable Widget Instrument Components

private struct StatusIndicatorDot: View {
    @Environment(\.widgetRenderingMode) private var renderingMode
    @Environment(\.colorScheme) private var colorScheme
    let health: WidgetHostHealth
    var size: CGFloat = 7.5

    var body: some View {
        let theme = OpsWidgetTheme(renderingMode: renderingMode, colorScheme: colorScheme)
        let color = theme.healthColor(health)
        Group {
            switch health {
            case .online, .highLoad:
                ZStack {
                    if theme.isFullColor {
                        Circle()
                            .fill(color.opacity(0.24))
                            .frame(width: size + 4, height: size + 4)
                    }
                    Circle()
                        .fill(color)
                        .frame(width: size, height: size)
                }
                .widgetAccentable()
            case .connecting:
                Circle()
                    .strokeBorder(color, lineWidth: 1.6)
                    .frame(width: size, height: size)
                    .widgetAccentable()
            case .stale:
                Circle()
                    .strokeBorder(color.opacity(0.75), lineWidth: 1.4)
                    .frame(width: size, height: size)
            case .disconnected:
                ZStack {
                    Circle()
                        .strokeBorder(color.opacity(0.85), lineWidth: 1.4)
                     Capsule()
                        .fill(color.opacity(0.85))
                        .frame(width: size * 0.45, height: 1.3)
                }
                .frame(width: size, height: size)
            case .error:
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: size + 2, weight: .bold))
                    .foregroundStyle(color)
                    .widgetAccentable(theme.isFullColor)
            }
        }
        .frame(width: size + 3, height: size + 3)
        .accessibilityHidden(true)
    }
}

private struct StatusBadgePill: View {
    @Environment(\.widgetRenderingMode) private var renderingMode
    @Environment(\.colorScheme) private var colorScheme
    let text: String
    let health: WidgetHostHealth

    var body: some View {
        let theme = OpsWidgetTheme(renderingMode: renderingMode, colorScheme: colorScheme)
        let tint = theme.healthColor(health)
        let shouldAccent = health.isLive || health == .error
        Text(text)
            .font(.system(size: 10, weight: .semibold, design: .rounded))
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .foregroundStyle(theme.isFullColor ? tint : (shouldAccent ? .primary : .secondary))
            .background {
                Capsule()
                    .fill(theme.isFullColor ? tint.opacity(0.14) : Color.primary.opacity(shouldAccent ? 0.14 : 0.08))
            }
            .widgetAccentable(shouldAccent)
    }
}

private struct UtilizationBar: View {
    @Environment(\.widgetRenderingMode) private var renderingMode
    @Environment(\.colorScheme) private var colorScheme
    let value: Double?
    let kind: MetricKind
    var stale: Bool = false
    var height: CGFloat = 3.8

    private var clampedFraction: CGFloat {
        guard let value, value.isFinite else { return 0 }
        return CGFloat(min(100, max(0, value)) / 100)
    }

    var body: some View {
        let theme = OpsWidgetTheme(renderingMode: renderingMode, colorScheme: colorScheme)
        let fill = theme.barTint(for: kind, value: value, stale: stale)
        GeometryReader { proxy in
            let totalWidth = max(0, proxy.size.width)
            let fillWidth = clampedFraction > 0 ? max(height, totalWidth * clampedFraction) : 0
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(theme.track)
                if fillWidth > 0 {
                    Capsule()
                        .fill(fill)
                        .frame(width: fillWidth)
                        .widgetAccentable(!stale)
                }
            }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}

private struct EmptySnapshot: View {
    @Environment(\.widgetRenderingMode) private var renderingMode
    @Environment(\.colorScheme) private var colorScheme
    let message: String

    var body: some View {
        let theme = OpsWidgetTheme(renderingMode: renderingMode, colorScheme: colorScheme)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "waveform.path.ecg.rectangle")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(theme.mint)
                    .widgetAccentable()
                Text("服务器快照")
                    .font(.headline)
                    .lineLimit(1)
            }
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Text("实时查看请打开悬浮面板")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

private struct CaptureTime: View {
    let host: HostSnapshot
    var compact: Bool = false

    var body: some View {
        HStack(spacing: 3) {
            if !compact {
                Text("采样于")
            }
            if let date = host.sampledAt {
                Text(date, style: .time)
            } else {
                Text("—")
            }
        }
        .font(.system(size: compact ? 10 : 10.5, weight: .medium, design: .rounded))
        .monospacedDigit()
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .accessibilityElement(children: .combine)
    }
}

private struct MetricBarTile: View {
    @Environment(\.widgetRenderingMode) private var renderingMode
    @Environment(\.colorScheme) private var colorScheme
    let label: String
    let value: Double?
    let kind: MetricKind
    var stale: Bool = false
    var compact: Bool = false

    var body: some View {
        let theme = OpsWidgetTheme(renderingMode: renderingMode, colorScheme: colorScheme)
        let isWarning = (value ?? 0) >= highLoadThreshold
        let accentMetric = !stale && (kind == .cpu || isWarning)
        VStack(alignment: .leading, spacing: compact ? 2 : 3) {
            Text(label)
                .font(.system(size: compact ? 10 : 10.5, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(percent(value))
                .font(.system(size: compact ? 19 : 21, weight: .bold, design: .rounded))
                .monospacedDigit()
                .contentTransition(.numericText())
                .minimumScaleFactor(0.72)
                .lineLimit(1)
                .foregroundStyle(theme.valueForeground(for: kind, value: value, stale: stale))
                .widgetAccentable(accentMetric)
            UtilizationBar(value: value, kind: kind, stale: stale, height: compact ? 3.4 : 4.0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - 60s CPU Sparkline Curve (.fullColor Gradient Fill + .vibrant Crisp Stroke)

private struct CurveSegmentGeometry {
    let strokePath: Path
    let areaPath: Path?
    let singlePoint: CGPoint?
    let endPoint: CGPoint
}

private struct CPUCurve: View {
    @Environment(\.widgetRenderingMode) private var renderingMode
    @Environment(\.colorScheme) private var colorScheme
    let host: HostSnapshot
    var stale: Bool = false

    var body: some View {
        let theme = OpsWidgetTheme(renderingMode: renderingMode, colorScheme: colorScheme)
        let isHot = (host.cpuPercent ?? 0) >= highLoadThreshold
        let strokeColor: Color = stale
            ? (theme.isFullColor ? .secondary.opacity(0.65) : .primary.opacity(0.5))
            : (isHot ? theme.amber : theme.mint)

        GeometryReader { geometry in
            let size = geometry.size
            let segments = buildSegments(in: size)

            ZStack {
                // Calibrated instrument reference guides (un-accented for subtle glass etching in .vibrant mode)
                Path { path in
                    let topY: CGFloat = 2.5
                    let midY = size.height * 0.5
                    let botY = max(topY, size.height - 1.5)
                    for y in [midY, botY] {
                        path.move(to: CGPoint(x: 0, y: y))
                        path.addLine(to: CGPoint(x: size.width, y: y))
                    }
                }
                .stroke(
                    theme.hairline,
                    style: StrokeStyle(lineWidth: 0.65, dash: [2.5, 3])
                )

                // Subtle vertical gradient fill strictly in .fullColor mode
                if theme.isFullColor && !segments.isEmpty {
                    Path { path in
                        for segment in segments {
                            if let area = segment.areaPath {
                                path.addPath(area)
                            }
                        }
                    }
                    .fill(
                        LinearGradient(
                            colors: [
                                strokeColor.opacity(colorScheme == .dark ? 0.28 : 0.17),
                                strokeColor.opacity(0.0)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                }

                // Crisp stroke across both .fullColor and .vibrant / .accented modes
                if !segments.isEmpty {
                    ZStack {
                        Path { path in
                            for segment in segments where segment.singlePoint == nil {
                                path.addPath(segment.strokePath)
                            }
                        }
                        .stroke(
                            strokeColor,
                            style: StrokeStyle(
                                lineWidth: theme.isFullColor ? 1.7 : 1.85,
                                lineCap: .round,
                                lineJoin: .round
                            )
                        )

                        Path { path in
                            for segment in segments {
                                if let pt = segment.singlePoint {
                                    path.addEllipse(in: CGRect(x: pt.x - 1.5, y: pt.y - 1.5, width: 3, height: 3))
                                }
                            }
                            if !stale, let latest = segments.last?.endPoint {
                                path.addEllipse(in: CGRect(x: latest.x - 2.1, y: latest.y - 2.1, width: 4.2, height: 4.2))
                            }
                        }
                        .fill(strokeColor)
                    }
                    .widgetAccentable(!stale)
                }
            }
        }
        .clipped()
        .accessibilityLabel("CPU 最近 60 秒曲线，缺失样本留空，范围零至百分之百")
    }

    private func buildSegments(in size: CGSize) -> [CurveSegmentGeometry] {
        guard let end = host.sampledAt, size.width > 4, size.height > 4 else { return [] }
        let rawSegments = WidgetSnapshotContract.segments(host.cpuHistory, endingAt: end)
        guard !rawSegments.isEmpty else { return [] }

        let topPad: CGFloat = 2.5
        let bottomPad: CGFloat = 2.0
        let leftPad: CGFloat = 1.0
        let rightPad: CGFloat = 3.0
        let usableWidth = max(2, size.width - leftPad - rightPad)
        let usableHeight = max(2, size.height - topPad - bottomPad)
        let minY = topPad
        let maxY = topPad + usableHeight
        let windowStart = end.addingTimeInterval(-60)

        return rawSegments.compactMap { segment -> CurveSegmentGeometry? in
            let coords: [CGPoint] = segment.compactMap { point in
                guard let value = point.value, value.isFinite else { return nil }
                let xRatio = min(1, max(0, point.sampledAt.timeIntervalSince(windowStart) / 60))
                let yRatio = 1 - min(100, max(0, value)) / 100
                return CGPoint(
                    x: leftPad + CGFloat(xRatio) * usableWidth,
                    y: topPad + CGFloat(yRatio) * usableHeight
                )
            }
            guard let first = coords.first, let last = coords.last else { return nil }
            if coords.count == 1 {
                return CurveSegmentGeometry(strokePath: Path(), areaPath: nil, singlePoint: first, endPoint: last)
            }

            var line = Path()
            line.move(to: first)
            for index in 0..<(coords.count - 1) {
                let p0 = coords[max(0, index - 1)]
                let p1 = coords[index]
                let p2 = coords[index + 1]
                let p3 = coords[min(coords.count - 1, index + 2)]
                let cp1 = CGPoint(
                    x: p1.x + (p2.x - p0.x) / 6,
                    y: min(maxY, max(minY, p1.y + (p2.y - p0.y) / 6))
                )
                let cp2 = CGPoint(
                    x: p2.x - (p3.x - p1.x) / 6,
                    y: min(maxY, max(minY, p2.y - (p3.y - p1.y) / 6))
                )
                line.addCurve(to: p2, control1: cp1, control2: cp2)
            }

            var area = line
            area.addLine(to: CGPoint(x: last.x, y: size.height))
            area.addLine(to: CGPoint(x: first.x, y: size.height))
            area.closeSubpath()

            return CurveSegmentGeometry(strokePath: line, areaPath: area, singlePoint: nil, endPoint: last)
        }
    }
}

// MARK: - Single Host Desktop Widget View (.systemSmall & .systemMedium)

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
                    text: stateDescription(host, at: entry.date, isPreview: entry.isPreview),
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
                if let temp = temperatureText(host.temperatureCelsius) {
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
                Text(rate(host.receiveBytesPerSecond, compact: compact))
                    .foregroundStyle(theme.isFullColor && !stale ? theme.blue : .primary.opacity(stale ? 0.65 : 0.9))
            }
            HStack(spacing: 2) {
                Text("↑")
                    .foregroundStyle(stale ? .secondary : theme.mint)
                    .widgetAccentable(!stale)
                Text(rate(host.sendBytesPerSecond, compact: compact))
                    .foregroundStyle(theme.isFullColor && !stale ? theme.mint : .primary.opacity(stale ? 0.65 : 0.9))
            }
        }
    }

    private func smallAuxiliaryReadout(host: HostSnapshot) -> String? {
        let temp = temperatureText(host.temperatureCelsius)?.replacingOccurrences(of: " ", with: "")
        let disk = host.diskPercent.map { "盘\(percent($0))" }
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

// MARK: - Multi-Host Fleet Widget View (.systemMedium up to 3 & .systemLarge up to 5)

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
                        Text("↓ \(rate(host.receiveBytesPerSecond, compact: true))")
                            .foregroundStyle(theme.isFullColor && !stale ? theme.blue : .secondary)
                        Text("↑ \(rate(host.sendBytesPerSecond, compact: true))")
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
        let isWarning = (value ?? 0) >= highLoadThreshold
        let shouldAccent = !stale && (kind == .cpu || isWarning)
        return VStack(alignment: .trailing, spacing: 2) {
            HStack(spacing: 3) {
                Text(label)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(percent(value))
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

// MARK: - Widget Configurations & Bundle

struct HostWidget: Widget {
    let kind = WidgetSnapshotContract.kind

    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: kind, intent: HostConfiguration.self, provider: HostProvider()) {
            HostWidgetView(entry: $0)
        }
        .configurationDisplayName("服务器快照")
        .description("选择一台服务器，查看最近采样的 CPU、内存、磁盘与网络趋势。")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

struct FleetWidget: Widget {
    let kind = WidgetSnapshotContract.fleetKind

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: FleetProvider()) {
            FleetWidgetView(entry: $0)
        }
        .configurationDisplayName("多机摘要")
        .description("同屏显示三至五台服务器的最近快照。点击主机打开对应悬浮面板。")
        .supportedFamilies([.systemMedium, .systemLarge])
    }
}

@main
struct SSHMonWidgets: WidgetBundle {
    var body: some Widget {
        HostWidget()
        FleetWidget()
    }
}
