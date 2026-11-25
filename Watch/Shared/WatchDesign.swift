import SwiftUI
import SSHMonShared

enum WatchPalette {
    static let surface = Color(red: 0.082, green: 0.090, blue: 0.106)
    static let card = Color(red: 0.082, green: 0.090, blue: 0.106)
    static let attentionCard = Color(red: 0.082, green: 0.090, blue: 0.106)
    static let chip = Color(red: 0.11, green: 0.122, blue: 0.14)
    static let text = Color(red: 0.957, green: 0.961, blue: 0.969)
    static let secondary = Color(red: 0.545, green: 0.573, blue: 0.620)
    static let accent = Color(red: 0.79, green: 0.93, blue: 0.42)
    static let opsBlue = Color(red: 0.145, green: 0.388, blue: 0.922)
    static let opsBlueText = Color(red: 0.376, green: 0.647, blue: 0.980)
    static let opsGreen = Color(red: 0.204, green: 0.827, blue: 0.600)
    static let accentInk = Color(red: 0.055, green: 0.078, blue: 0.0)
    static let flow = Color(red: 0.53, green: 0.80, blue: 0.82)
    static let memory = Color(red: 0.76, green: 0.83, blue: 0.88)
    static let memoryBlue = Color(red: 0.376, green: 0.647, blue: 0.980)
    static let warning = Color(red: 0.961, green: 0.620, blue: 0.043)
    static let critical = Color(red: 0.973, green: 0.443, blue: 0.443)
    static let track = Color.white.opacity(0.10)
    static let line = Color.white.opacity(0.14)

    static func resource(_ value: Double?, primary: Bool = false, stale: Bool = false) -> Color {
        if stale { return secondary }
        if (value ?? 0) >= 90 { return warning }
        return primary ? accent : text
    }

    static func ringColor(_ value: Double?, stale: Bool = false) -> Color {
        if stale { return secondary }
        guard let value, value.isFinite else { return secondary }
        return value >= 90 ? warning : accent
    }

    static func vitalsBarColor(_ value: Double?, primaryTint: Color = opsBlueText, stale: Bool = false) -> Color {
        if stale { return secondary }
        guard let value, value.isFinite else { return secondary }
        return value >= 90 ? warning : primaryTint
    }
}

/// Pure OLED black canvas for Server Ops Watch screens (zero Weather/Health gradient glow).
struct WatchAmbientGradient: View {
    let tint: Color

    var body: some View {
        Color.black.ignoresSafeArea()
    }
}

/// Glanceable capsule progress bar for watchOS Vitals host cards & metric tiles.
struct WatchMetricCapsuleBar: View {
    let value: Double?
    var primaryTint: Color = WatchPalette.accent
    var stale: Bool = false
    var height: CGFloat = 4.5

    private var clampedFraction: CGFloat {
        guard let value, value.isFinite else { return 0 }
        return CGFloat(min(100, max(0, value)) / 100.0)
    }

    private var fillColor: Color {
        WatchPalette.vitalsBarColor(value, primaryTint: primaryTint, stale: stale)
    }

    var body: some View {
        GeometryReader { proxy in
            let w = max(0, proxy.size.width)
            let fillW = clampedFraction > 0 ? max(height, w * clampedFraction) : 0
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(WatchPalette.track)
                Capsule()
                    .fill(fillColor)
                    .frame(width: fillW)
                    .watchMotionAware(WatchMotion.value, value: clampedFraction)
            }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}

enum WatchHostHealth: Equatable, Sendable {
    case normal
    case attention
    case offline

    static let attentionThreshold: Double = 90.0

    static func evaluate(_ host: HostSnapshot, at now: Date = Date(), failed: Bool = false) -> WatchHostHealth {
        if host.status == .disconnected || host.status == .error {
            return .offline
        }
        if failed || host.isStale(at: now) {
            return .offline
        }
        let values = [host.cpuPercent, host.memoryPercent, host.diskPercent]
        if values.contains(where: { ($0 ?? -1) >= attentionThreshold }) {
            return .attention
        }
        return .normal
    }

    static func hotMetricSummary(_ host: HostSnapshot) -> (label: String, value: Double)? {
        let candidates: [(String, Double?)] = [
            ("CPU", host.cpuPercent),
            ("内存", host.memoryPercent),
            ("磁盘", host.diskPercent),
        ]
        let valid = candidates.compactMap { label, val -> (String, Double)? in
            guard let val, val.isFinite else { return nil }
            return (label, val)
        }
        return valid.max(by: { $0.1 < $1.1 })
    }
}

enum WatchFormat {
    static func percent(_ value: Double?) -> String { value.map { String(format: "%.0f%%", $0) } ?? "—" }
    static func rate(_ value: Double?, compact: Bool = false) -> String {
        guard var value, value.isFinite, value >= 0 else { return "—" }
        let units = compact ? ["B/s", "K/s", "M/s", "G/s", "T/s"] : ["B/s", "KB/s", "MB/s", "GB/s", "TB/s"]
        var index = 0
        while value >= 1000, index < units.count - 1 { value /= 1000; index += 1 }
        return String(format: value >= 100 || index == 0 ? "%.0f%@" : "%.1f%@", value, units[index])
    }
    static func time(_ date: Date?) -> String {
        date?.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)) ?? "未采样"
    }
}

enum WatchWidgetStyle: String, CaseIterable, Identifiable {
    case resources, trends, network, storage, fleet, attention
    var id: String { rawValue }
    var title: String {
        switch self {
        case .resources: "综合监控"
        case .trends: "资源趋势"
        case .network: "网络监控"
        case .storage: "磁盘监控"
        case .fleet: "多机总览"
        case .attention: "异常优先"
        }
    }
    var subtitle: String {
        switch self {
        case .resources: "三项资源与上下行"
        case .trends: "CPU / 内存曲线与磁盘刻度"
        case .network: "双向速率与三项资源"
        case .storage: "容量优先，保留 CPU 与内存"
        case .fleet: "三台主机，三项资源"
        case .attention: "优先发现断线与高占用"
        }
    }
}

struct ResourceMark: View {
    var color: Color = WatchPalette.accent
    var body: some View {
        Canvas { context, size in
            for index in 0..<3 {
                var path = Path()
                let x = CGFloat(index) * size.width / 3
                path.move(to: CGPoint(x: x + 1, y: size.height - 1))
                path.addLine(to: CGPoint(x: x + size.width / 5, y: 1))
                context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: max(1.4, size.width / 8), lineCap: .round))
            }
        }.accessibilityHidden(true)
    }
}

struct InstrumentRail: View {
    let value: Double?
    var color: Color = WatchPalette.text
    var ticks = true
    var body: some View {
        Canvas { context, size in
            let y = size.height * 0.75
            var track = Path()
            track.move(to: CGPoint(x: 2, y: y)); track.addLine(to: CGPoint(x: size.width - 2, y: y))
            context.stroke(track, with: .color(WatchPalette.secondary.opacity(0.32)), style: StrokeStyle(lineWidth: 2, lineCap: .round))
            if ticks {
                var scale = Path()
                for index in 0...10 {
                    let x = 2 + (size.width - 4) * CGFloat(index) / 10
                    scale.move(to: CGPoint(x: x, y: 0)); scale.addLine(to: CGPoint(x: x, y: size.height * 0.24))
                }
                context.stroke(scale, with: .color(WatchPalette.secondary.opacity(0.65)), lineWidth: 0.5)
            }
            guard let value else { return }
            let x = 2 + (size.width - 4) * min(100, max(0, value)) / 100
            var filled = Path()
            filled.move(to: CGPoint(x: 2, y: y)); filled.addLine(to: CGPoint(x: x, y: y))
            context.stroke(filled, with: .color(color), style: StrokeStyle(lineWidth: 2, lineCap: .round))
            context.fill(Path(ellipseIn: CGRect(x: x - 2, y: y - 2, width: 4, height: 4)), with: .color(color))
        }.accessibilityHidden(true)
    }
}

struct ResourceFingerprint: View {
    let host: HostSnapshot
    var stale = false
    var body: some View {
        VStack(spacing: 2) {
            InstrumentRail(value: host.cpuPercent, color: WatchPalette.resource(host.cpuPercent, primary: true, stale: stale), ticks: false)
            InstrumentRail(value: host.memoryPercent, color: WatchPalette.resource(host.memoryPercent, stale: stale), ticks: false)
            InstrumentRail(value: host.diskPercent, color: WatchPalette.resource(host.diskPercent, stale: stale), ticks: false)
        }.accessibilityHidden(true)
    }
}

struct ResourceTriplet: View {
    let host: HostSnapshot
    var compact = false
    var stale = false
    var body: some View {
        HStack(spacing: 3) {
            cell("CPU", value: host.cpuPercent, primary: true)
            cell("内存", value: host.memoryPercent)
            cell("磁盘", value: host.diskPercent)
        }.accessibilityElement(children: .combine)
    }
    private func cell(_ label: String, value: Double?, primary: Bool = false) -> some View {
        Group {
            if compact {
                HStack(spacing: 2) {
                    Text(label).foregroundStyle(WatchPalette.secondary)
                    Text(WatchFormat.percent(value)).fontWeight(.semibold)
                        .foregroundStyle(WatchPalette.resource(value, primary: primary, stale: stale))
                }.font(.system(size: 9, design: .rounded)).lineLimit(1).minimumScaleFactor(0.9)
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    Text(label).font(.system(size: 10)).foregroundStyle(WatchPalette.secondary)
                    Text(WatchFormat.percent(value)).font(.system(size: 18, weight: .semibold, design: .rounded))
                        .foregroundStyle(WatchPalette.resource(value, primary: primary, stale: stale))
                    InstrumentRail(value: value, color: WatchPalette.resource(value, primary: primary, stale: stale)).frame(height: 7)
                }
            }
        }.monospacedDigit().frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct CompactResourceReadings: View {
    let host: HostSnapshot?
    var stale = false
    var firstIndex = 0
    var body: some View {
        let values = [("C", host?.cpuPercent), ("M", host?.memoryPercent), ("D", host?.diskPercent)]
        let ordered = [values[firstIndex]] + values.enumerated().filter { $0.offset != firstIndex }.map(\.element)
        return VStack(spacing: 0) {
            ForEach(ordered, id: \.0) { label, value in
                HStack(spacing: 1) {
                    Text(label).frame(width: 6, alignment: .leading)
                    Text(value.map { String(format: "%.0f", $0) } ?? "—")
                        .fixedSize(horizontal: true, vertical: false).frame(width: 21, alignment: .trailing)
                }.font(.system(size: 9, weight: .semibold, design: .rounded)).monospacedDigit()
                    .foregroundStyle(WatchPalette.resource(value, primary: label == "C", stale: stale))
            }
        }
    }
}

struct ResourceCurve: View {
    let cpu: [SnapshotPoint]
    var memory: [SnapshotPoint] = []
    var stale = false
    var filledGradient = false
    var body: some View {
        Canvas { context, size in
            guard let end = (cpu + memory).map(\.sampledAt).max() else { return }
            for (points, color) in [(memory, WatchPalette.memory), (cpu, WatchPalette.accent)] {
                for segment in WidgetSnapshotContract.segments(points, endingAt: end) {
                    var path = Path()
                    var positions: [CGPoint] = []
                    for point in segment {
                        guard let value = point.value else { continue }
                        positions.append(CGPoint(x: size.width * (point.sampledAt.timeIntervalSince(end) + 60) / 60,
                                                 y: 2 + max(0, size.height - 4) * (1 - value / 100)))
                    }
                    guard let first = positions.first, let last = positions.last else { continue }
                    path.move(to: first)
                    for position in positions.dropFirst() { path.addLine(to: position) }
                    let warning = (points.last?.value ?? nil).map { $0 >= 90 } ?? false
                    let ink = stale ? WatchPalette.secondary : (warning ? WatchPalette.warning : color)
                    if positions.count == 1 {
                        context.fill(Path(ellipseIn: CGRect(x: first.x - 1.5, y: first.y - 1.5, width: 3, height: 3)), with: .color(ink))
                    } else {
                        if memory.isEmpty {
                            var area = path
                            area.addLine(to: CGPoint(x: last.x, y: size.height))
                            area.addLine(to: CGPoint(x: first.x, y: size.height)); area.closeSubpath()
                            if filledGradient {
                                context.fill(
                                    area,
                                    with: .linearGradient(
                                        Gradient(colors: [ink.opacity(0.32), ink.opacity(0.0)]),
                                        startPoint: CGPoint(x: 0, y: 0),
                                        endPoint: CGPoint(x: 0, y: size.height)
                                    )
                                )
                            } else {
                                context.fill(area, with: .color(ink.opacity(0.10)))
                            }
                        }
                        context.stroke(
                            path,
                            with: .color(ink),
                            style: StrokeStyle(lineWidth: filledGradient ? 1.8 : 1.1, lineCap: .round, lineJoin: .round)
                        )
                        if filledGradient {
                            let dot = CGRect(x: last.x - 2.2, y: last.y - 2.2, width: 4.4, height: 4.4)
                            context.fill(Path(ellipseIn: dot), with: .color(ink))
                        }
                    }
                }
            }
        }.accessibilityHidden(true)
    }
}

struct NetworkReadings: View {
    let host: HostSnapshot
    var prominent = false
    var stale = false
    var body: some View {
        HStack(spacing: 4) {
            reading("↓", value: host.receiveBytesPerSecond)
            Spacer(minLength: 0)
            reading("↑", value: host.sendBytesPerSecond)
        }.monospacedDigit().lineLimit(1).minimumScaleFactor(0.85)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("下载 \(WatchFormat.rate(host.receiveBytesPerSecond))，上传 \(WatchFormat.rate(host.sendBytesPerSecond))")
    }
    private func reading(_ arrow: String, value: Double?) -> some View {
        HStack(spacing: 2) {
            Text(arrow).foregroundStyle(stale ? WatchPalette.secondary : WatchPalette.flow)
            Text(WatchFormat.rate(value)).foregroundStyle(WatchPalette.text)
        }.font(.system(size: prominent ? 14 : 9, weight: .medium, design: .rounded))
    }
}

/// A single rendering surface shared by the widget extension, App gallery and native QA export.
struct InstrumentWidget: View {
    let style: WatchWidgetStyle
    let host: HostSnapshot?
    var hosts: [HostSnapshot] = []
    var now = Date()
    var failed = false
    var message: String?
    var maximumAge = WatchDisplayPolicy.maximumAge

    private var stale: Bool { failed || host?.isStale(at: now, maximumAge: maximumAge) != false }
    var body: some View {
        GeometryReader { geometry in
            let roomy = geometry.size.height >= 95
            VStack(alignment: .leading, spacing: roomy ? 5 : 2) {
                if style == .fleet, !hosts.isEmpty {
                    fleet
                } else if let host {
                    header(host)
                    switch style {
                    case .resources, .attention: overview(host, disk: false, roomy: roomy)
                    case .storage: overview(host, disk: true, roomy: roomy)
                    case .network:
                        NetworkReadings(host: host, prominent: geometry.size.width > 165, stale: stale)
                            .frame(maxHeight: .infinity, alignment: .center)
                        Rectangle().fill(WatchPalette.line).frame(height: 0.5)
                        ResourceTriplet(host: host, compact: true, stale: stale)
                        if roomy {
                            ResourceCurve(cpu: host.cpuHistory, memory: host.memoryHistory, stale: stale).frame(maxHeight: .infinity)
                            Text("CPU / 内存趋势").font(.system(size: 9)).foregroundStyle(WatchPalette.secondary)
                        }
                    case .trends:
                        ResourceTriplet(host: host, compact: true, stale: stale)
                        ResourceCurve(cpu: host.cpuHistory, memory: host.memoryHistory, stale: stale).frame(maxHeight: .infinity)
                        HStack {
                            Text("CPU / 内存 · 60s").foregroundStyle(WatchPalette.secondary)
                            Spacer(minLength: 2)
                            Text("磁盘").foregroundStyle(WatchPalette.secondary)
                            InstrumentRail(value: host.diskPercent, color: WatchPalette.resource(host.diskPercent, stale: stale)).frame(width: 32, height: 6)
                        }.font(.system(size: 8))
                    case .fleet: overview(host, disk: false, roomy: roomy)
                    }
                } else {
                    HStack { ResourceMark().frame(width: 12, height: 9); Text(style.title).fontWeight(.semibold) }
                    Spacer(minLength: 1)
                    Text(message ?? "在 iPhone 打开 App 自动同步").font(.system(size: 11, weight: .medium))
                    Text("CPU —    内存 —    磁盘 —").font(.system(size: 9)).foregroundStyle(WatchPalette.secondary)
                    Spacer(minLength: 0)
                }
            }.padding(roomy ? 9 : 4)
                .foregroundStyle(WatchPalette.text)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .clipped()
        }
    }

    private func header(_ host: HostSnapshot) -> some View {
        let high = [host.cpuPercent, host.memoryPercent, host.diskPercent].contains { ($0 ?? 0) >= 90 }
        return HStack(spacing: 3) {
            ResourceMark(color: stale ? WatchPalette.secondary : WatchPalette.accent).frame(width: 9, height: 7)
            Text(host.name).font(.system(size: 9.5, weight: .semibold)).lineLimit(1).truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            if stale || high {
                Image(systemName: "exclamationmark.circle.fill").font(.system(size: 8)).foregroundStyle(WatchPalette.warning)
            }
            Text(stale ? (failed ? "失败" : "旧") : (high ? "高占用" : "采样"))
                .foregroundStyle(stale || high ? WatchPalette.warning : WatchPalette.secondary).fixedSize()
            Text(WatchFormat.time(host.sampledAt)).foregroundStyle(WatchPalette.secondary).monospacedDigit().fixedSize()
        }.font(.system(size: 8)).frame(maxWidth: .infinity).fixedSize(horizontal: false, vertical: true)
    }

    private func overview(_ host: HostSnapshot, disk: Bool, roomy: Bool) -> some View {
        let readings = [("CPU", host.cpuPercent), ("内存", host.memoryPercent), ("磁盘", host.diskPercent)]
        let focus = disk ? 2 : (style == .attention && !stale ? readings.indices.max(by: { (readings[$0].1 ?? -1) < (readings[$1].1 ?? -1) }) ?? 0 : 0)
        let focusValue = readings[focus].1
        let others = readings.indices.filter { $0 != focus }
        return VStack(spacing: roomy ? 5 : 2) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 3) {
                        Text(readings[focus].0).font(.system(size: roomy ? 10 : 8, weight: .medium)).foregroundStyle(WatchPalette.secondary)
                        if !roomy, focus != 2 {
                            ResourceCurve(cpu: focus == 0 ? host.cpuHistory : host.memoryHistory, stale: stale).frame(width: 26, height: 7)
                        }
                    }
                    Text(WatchFormat.percent(focusValue))
                        .font(.system(size: roomy ? 32 : 21, weight: .semibold, design: .rounded))
                        .monospacedDigit().lineLimit(1).minimumScaleFactor(0.9)
                        .contentTransition(.numericText())
                        .foregroundStyle(WatchPalette.resource(focusValue, primary: true, stale: stale))
                    if roomy {
                        if focus == 2 { InstrumentRail(value: focusValue, color: WatchPalette.resource(focusValue, primary: true, stale: stale)).frame(height: 8) }
                        else { ResourceCurve(cpu: focus == 0 ? host.cpuHistory : host.memoryHistory, stale: stale).frame(height: 12) }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                VStack(spacing: roomy ? 7 : 3) {
                    smallReading(readings[others[0]].0, value: readings[others[0]].1, roomy: roomy)
                    smallReading(readings[others[1]].0, value: readings[others[1]].1, roomy: roomy)
                }.frame(maxWidth: .infinity)
            }.frame(maxHeight: .infinity, alignment: .center)
            Rectangle().fill(WatchPalette.line).frame(height: 0.5)
            NetworkReadings(host: host, stale: stale)
        }
    }

    private func smallReading(_ title: String, value: Double?, roomy: Bool) -> some View {
        VStack(spacing: roomy ? 3 : 1) {
            HStack(spacing: 2) {
                Text(title).foregroundStyle(WatchPalette.secondary)
                Spacer(minLength: 1)
                Text(WatchFormat.percent(value)).fontWeight(.semibold).monospacedDigit()
                    .foregroundStyle(WatchPalette.resource(value, stale: stale))
            }.font(.system(size: roomy ? 13 : 10, design: .rounded)).lineLimit(1)
            InstrumentRail(value: value, color: WatchPalette.resource(value, stale: stale), ticks: roomy).frame(height: roomy ? 8 : 4)
        }
    }

    private var fleet: some View {
        VStack(spacing: 2) {
            HStack(spacing: 2) {
                HStack(spacing: 3) {
                    ResourceMark().frame(width: 8, height: 7)
                    Text("\(hosts.count)台").fontWeight(.medium)
                }.frame(maxWidth: .infinity, alignment: .leading)
                ForEach(["CPU", "内存", "磁盘"], id: \.self) { Text($0).frame(width: 32, alignment: .trailing) }
            }.font(.system(size: 8)).foregroundStyle(WatchPalette.secondary)
            Rectangle().fill(WatchPalette.line).frame(height: 0.5)
            ForEach(Array(hosts.prefix(3))) { host in
                let old = failed || host.isStale(at: now, maximumAge: maximumAge)
                HStack(spacing: 2) {
                    Text(host.name).font(.system(size: 9, weight: .medium)).lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    fleetValue(host.cpuPercent, primary: true, old: old)
                    fleetValue(host.memoryPercent, old: old)
                    fleetValue(host.diskPercent, old: old)
                }.frame(maxHeight: .infinity)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(host.name)，\(old ? "旧快照，" : "")CPU \(WatchFormat.percent(host.cpuPercent))，内存 \(WatchFormat.percent(host.memoryPercent))，磁盘 \(WatchFormat.percent(host.diskPercent))")
            }
            HStack(spacing: 2) {
                let old = failed || hosts.contains { $0.isStale(at: now, maximumAge: maximumAge) }
                Text(old ? "含旧快照" : "采样").foregroundStyle(old ? WatchPalette.warning : WatchPalette.secondary)
                Text(WatchFormat.time(hosts.compactMap(\.sampledAt).min())).foregroundStyle(WatchPalette.secondary)
                Spacer(minLength: 0)
            }.font(.system(size: 8)).monospacedDigit()
        }
    }
    private func fleetValue(_ value: Double?, primary: Bool = false, old: Bool) -> some View {
        Text(WatchFormat.percent(value)).font(.system(size: 9.5, weight: .semibold, design: .rounded)).monospacedDigit()
            .lineLimit(1).fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(WatchPalette.resource(value, primary: primary, stale: old)).frame(width: 32, alignment: .trailing)
    }
}
