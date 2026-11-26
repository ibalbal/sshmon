import SwiftUI
import SSHMonShared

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

    /// Curve span label that follows the adaptive sampling window ("60s", "3分", "1小时").
    static func windowLabel(for host: HostSnapshot) -> String {
        let window = WatchCurveSampling.parameters(for: [host.cpuHistory, host.memoryHistory]).window
        if window < 120 { return "\(Int(window.rounded()))s" }
        if window < 3_600 { return "\(Int((window / 60).rounded()))分" }
        return "\(Int((window / 3_600).rounded()))小时"
    }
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
                            Text("CPU / 内存 · \(Self.windowLabel(for: host))").foregroundStyle(WatchPalette.secondary)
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
