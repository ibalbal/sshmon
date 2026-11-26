import SSHMonShared
import SwiftUI
import WidgetKit

struct IOSHostWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: IOSWidgetEntry

    var body: some View {
        switch family {
        case .accessoryCircular:
            IOSLockScreenCircularView(entry: entry)
        case .accessoryRectangular:
            IOSLockScreenRectangularView(entry: entry)
        case .systemSmall:
            IOSHomeSmallWidgetView(entry: entry)
        default:
            IOSHomeMediumWidgetView(entry: entry)
        }
    }
}

struct IOSHomeSmallWidgetView: View {
    let entry: IOSWidgetEntry

    var body: some View {
        Group {
            if let host = entry.host {
                let stale = entry.isHostStale
                let cpuAccent = MobilePalette.metricColor(host.cpuPercent, primaryTint: MobilePalette.pulse, stale: stale)
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 5) {
                        MobileSlashMark(color: stale ? MobilePalette.secondary : MobilePalette.pulse)
                            .frame(width: 10, height: 8)
                        Text(host.name)
                            .font(MobileType.captionBold)
                            .foregroundStyle(MobilePalette.text)
                            .lineLimit(1)
                    }

                    VStack(alignment: .leading, spacing: 0) {
                        Text("CPU")
                            .font(MobileType.micro)
                            .foregroundStyle(MobilePalette.secondary)
                        Text(MobileFormat.percent(host.cpuPercent))
                            .font(MobileType.spotlightMetric)
                            .monospacedDigit()
                            .minimumScaleFactor(0.75)
                            .lineLimit(1)
                            .foregroundStyle(cpuAccent)
                    }

                    MobileStocksWaveform(points: host.cpuHistory, color: cpuAccent, showEndDot: true)
                        .frame(height: 22)

                    Spacer(minLength: 0)

                    HStack {
                        Text("M \(MobileFormat.percent(host.memoryPercent))")
                        Spacer()
                        Text("D \(MobileFormat.percent(host.diskPercent))")
                    }
                    .font(MobileType.monoMicro)
                    .monospacedDigit()
                    .foregroundStyle(MobilePalette.secondary)
                }
                .widgetURL(entry.isPreview ? nil : WidgetSnapshotContract.hostURL(host.hostID))
            } else {
                IOSWidgetEmptyPlaceholder(isConfiguredHostMissing: entry.isConfiguredHostMissing)
            }
        }
        .containerBackground(MobilePalette.surface, for: .widget)
    }
}

struct IOSHomeMediumWidgetView: View {
    let entry: IOSWidgetEntry

    var body: some View {
        Group {
            if let host = entry.host {
                let stale = entry.isHostStale
                let cpuAccent = MobilePalette.metricColor(host.cpuPercent, primaryTint: MobilePalette.pulse, stale: stale)
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        MobileSlashMark(color: stale ? MobilePalette.secondary : MobilePalette.pulse)
                            .frame(width: 12, height: 9)
                        Text(host.name)
                            .font(MobileType.footnoteBold)
                            .foregroundStyle(MobilePalette.text)
                            .lineLimit(1)
                        Spacer()
                        Text(MobileFormat.shortTime(host.sampledAt))
                            .font(MobileType.monoMicro)
                            .monospacedDigit()
                            .foregroundStyle(MobilePalette.muted)
                    }

                    HStack(spacing: 14) {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 12) {
                                compactReading("CPU", host.cpuPercent, tint: MobilePalette.pulse, stale: stale)
                                compactReading("内存", host.memoryPercent, tint: MobilePalette.text, stale: stale)
                                compactReading("磁盘", host.diskPercent, tint: MobilePalette.text, stale: stale)
                            }
                            HStack(spacing: 10) {
                                Text("↓ \(MobileFormat.rate(host.receiveBytesPerSecond, compact: true))")
                                    .foregroundStyle(MobilePalette.cyan)
                                Text("↑ \(MobileFormat.rate(host.sendBytesPerSecond, compact: true))")
                                    .foregroundStyle(MobilePalette.secondary)
                            }
                            .font(MobileType.monoMicro)
                            .monospacedDigit()
                        }

                        MobileDualSparkline(
                            cpuPoints: host.cpuHistory,
                            memoryPoints: host.memoryHistory,
                            stale: stale,
                            cpuTint: cpuAccent
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .widgetURL(entry.isPreview ? nil : WidgetSnapshotContract.hostURL(host.hostID))
            } else {
                IOSWidgetEmptyPlaceholder(isConfiguredHostMissing: entry.isConfiguredHostMissing)
            }
        }
        .containerBackground(MobilePalette.surface, for: .widget)
    }

    private func compactReading(_ label: LocalizedStringKey, _ value: Double?, tint: Color, stale: Bool) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(MobileType.micro)
                .foregroundStyle(MobilePalette.secondary)
            Text(MobileFormat.percent(value))
                .font(MobileType.cardMetric)
                .monospacedDigit()
                .minimumScaleFactor(0.75)
                .lineLimit(1)
                .foregroundStyle(MobilePalette.metricColor(value, primaryTint: tint, stale: stale))
        }
    }
}

struct IOSWidgetEmptyPlaceholder: View {
    let isConfiguredHostMissing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                MobileSlashMark(color: isConfiguredHostMissing ? MobilePalette.secondary : MobilePalette.pulse)
                    .frame(width: 13, height: 10)
                Text(isConfiguredHostMissing ? "服务器不可用" : "SSH Mon")
                    .font(MobileType.footnoteBold)
                    .foregroundStyle(MobilePalette.text)
            }
            Text(isConfiguredHostMissing
                 ? "所选服务器已被移除，请长按小组件重新选择服务器。"
                 : "打开 App 登录组网账号或添加主机即可启用实时仪表。")
                .font(MobileType.caption)
                .foregroundStyle(MobilePalette.secondary)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
