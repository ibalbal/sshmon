import SwiftUI
import SSHMonShared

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
