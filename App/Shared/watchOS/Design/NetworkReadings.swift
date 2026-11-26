import SwiftUI
import SSHMonShared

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
