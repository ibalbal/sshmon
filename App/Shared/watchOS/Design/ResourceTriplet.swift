import SwiftUI
import SSHMonShared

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
