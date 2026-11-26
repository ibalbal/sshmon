import SSHMonShared
import SwiftUI
import WidgetKit

/// Lock-screen accessory widgets. Offline or stale hosts never show their last numbers as if live.
struct IOSLockScreenCircularView: View {
    let entry: IOSWidgetEntry

    var body: some View {
        Group {
            if let host = entry.host, entry.isHostLive {
                let cpu = (host.cpuPercent ?? 0) / 100.0
                Gauge(value: cpu.isFinite ? min(1, max(0, cpu)) : 0) {
                    Text("CPU")
                        .font(MobileType.badge)
                } currentValueLabel: {
                    Text(MobileFormat.percent(host.cpuPercent))
                        .font(MobileType.captionBold)
                        .monospacedDigit()
                }
                .gaugeStyle(.accessoryCircular)
            } else {
                ZStack {
                    AccessoryWidgetBackground()
                    Image(systemName: unavailableSymbol)
                        .font(MobileType.captionBold)
                }
                .accessibilityLabel(Text(unavailableLabel))
            }
        }
        .widgetURL(entry.host.map { WidgetSnapshotContract.hostURL($0.hostID) })
        .containerBackground(.fill.tertiary, for: .widget)
    }

    private var unavailableSymbol: String {
        if entry.host == nil { return entry.isConfiguredHostMissing ? "questionmark.circle" : "server.rack" }
        return entry.host?.status == .connected ? "clock.badge.exclamationmark" : "bolt.horizontal.circle"
    }

    private var unavailableLabel: LocalizedStringKey {
        if entry.host == nil { return entry.isConfiguredHostMissing ? "服务器不可用" : "未同步服务器" }
        return entry.host?.status == .connected ? "数据已过期" : "服务器离线"
    }
}

struct IOSLockScreenRectangularView: View {
    let entry: IOSWidgetEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let host = entry.host {
                HStack(spacing: 4) {
                    Image(systemName: "server.rack")
                        .font(MobileType.micro)
                    Text(host.name)
                        .font(MobileType.captionBold)
                        .lineLimit(1)
                }
                if entry.isHostLive {
                    HStack(spacing: 8) {
                        Text("CPU \(MobileFormat.percent(host.cpuPercent))")
                        Text("内存 \(MobileFormat.percent(host.memoryPercent))")
                    }
                    .font(MobileType.captionStrong)
                    .monospacedDigit()
                    Text("磁盘 \(MobileFormat.percent(host.diskPercent)) · ↓\(MobileFormat.rate(host.receiveBytesPerSecond, compact: true))")
                        .font(MobileType.micro)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                } else {
                    Text(host.status == .connected ? "数据已过期" : "服务器离线")
                        .font(MobileType.captionStrong)
                    Text("最后更新 \(MobileFormat.shortTime(host.sampledAt))")
                        .font(MobileType.micro)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                }
            } else if entry.isConfiguredHostMissing {
                Text("服务器不可用")
                    .font(MobileType.captionBold)
                Text("所选服务器已移除，请重新选择")
                    .font(MobileType.micro)
                    .foregroundStyle(.secondary)
            } else {
                Text("SSH Mon 监控")
                    .font(MobileType.captionBold)
                Text("打开 iPhone App 同步服务器")
                    .font(MobileType.micro)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .widgetURL(entry.host.map { WidgetSnapshotContract.hostURL($0.hostID) })
        .containerBackground(.fill.tertiary, for: .widget)
    }
}
