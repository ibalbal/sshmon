import SwiftUI
import SSHMonShared

/// Clean OLED Server Ops Host Card: monospace primary CPU readout + single focused load bar.
struct WatchHomeHostRow: View {
    let host: HostSnapshot
    var now: Date = Date()
    var failed: Bool = false

    private var health: WatchHostHealth {
        WatchHostHealth.evaluate(host, at: now, failed: failed)
    }

    private var isOffline: Bool {
        health == .offline
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(host.name)
                    .font(.headline)
                    .foregroundStyle(isOffline ? WatchPalette.secondary : WatchPalette.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if isOffline {
                    Text("离线")
                        .font(.system(.caption2, design: .monospaced).bold())
                        .foregroundStyle(WatchPalette.critical)
                        .fixedSize()
                } else {
                    Text(WatchFormat.percent(host.cpuPercent))
                        .font(.system(.footnote, design: .monospaced).bold())
                        .foregroundStyle(health == .attention ? WatchPalette.warning : WatchPalette.text)
                        .contentTransition(.numericText())
                        .fixedSize()
                }
            }

            if !isOffline {
                WatchMetricCapsuleBar(
                    value: host.cpuPercent,
                    primaryTint: WatchPalette.opsBlueText,
                    height: 3.5
                )
            }
        }
        .padding(.vertical, 3)
        .frame(minHeight: 44)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
    }

    private var accessibilityLabel: String {
        if isOffline { return "\(host.name)，已离线" }
        return "\(host.name)，CPU \(WatchFormat.percent(host.cpuPercent))，内存 \(WatchFormat.percent(host.memoryPercent))，磁盘 \(WatchFormat.percent(host.diskPercent))"
    }
}
