import Foundation
import SwiftUI
import SSHMonCore

struct CollapsedMonitorTelemetryStrip: View {
    let hostState: HostState
    let now: Date
    let isDark: Bool
    let primaryText: Color
    let secondary: Color
    let mint: Color
    let lineSeparator: Color

    var body: some View {
        let hasLiveOrCached = hostState.isDemo || hostState.isMonitoring || hostState.snapshot != nil
        if hasLiveOrCached {
            let fresh = hostState.isDemo || (hostState.isMonitoring && !hostState.isStale(at: now))
            let cpuVal: Double? = hostState.isDemo
                ? (hostState.demoMaximum ? 100.0 : 24.6)
                : hostState.snapshot?.cpu?.overallPercent
            let memUsage = hostState.snapshot?.memory.flatMap { $0.totalBytes > 0 ? $0 : nil }
            let memVal: Double? = hostState.isDemo
                ? (hostState.demoMaximum ? 100.0 : 38.2)
                : memUsage?.usedPercent
            let cpuPoints: [MetricPoint] = hostState.isDemo
                ? HostState.demoSparklinePoints(
                    hostState.demoMaximum
                        ? [98.0, 99.0, 100.0, 99.0, 100.0, 100.0]
                        : [18.0, 17.0, 22.0, 20.0, 25.0, 19.0, 23.0, 26.0, 22.0, 24.6],
                    endingAt: now
                )
                : hostState.cpuHistory
            let memPoints: [MetricPoint] = hostState.isDemo
                ? HostState.demoSparklinePoints(
                    hostState.demoMaximum
                        ? [99.0, 100.0, 100.0, 100.0, 100.0, 100.0]
                        : [36.5, 36.8, 37.1, 37.4, 37.9, 38.0, 38.1, 38.2],
                    endingAt: now
                )
                : hostState.memoryHistory
            let cpuChartColor: Color = !fresh ? secondary : ((cpuVal ?? 0) >= 85 ? MonitorColor.copper : mint)
            let cpuValueColor: Color = !fresh ? secondary : ((cpuVal ?? 0) >= 85 ? MonitorColor.copper : mint)
            let memChartColor: Color = !fresh ? secondary : ((memVal ?? 0) >= 90 ? MonitorColor.copper : MonitorColor.blue)
            let memValueColor: Color = !fresh ? secondary : ((memVal ?? 0) >= 90 ? MonitorColor.copper : primaryText)
            let upText = hostState.isDemo
                ? (hostState.demoMaximum ? "999 MB/s" : "1.2 MB/s")
                : MetricFormat.rate(hostState.selectedNetwork?.transmitBytesPerSecond)
            let downText = hostState.isDemo
                ? (hostState.demoMaximum ? "999 MB/s" : "8.6 MB/s")
                : MetricFormat.rate(hostState.selectedNetwork?.receiveBytesPerSecond)

            HStack(spacing: 8) {
                HStack(spacing: 4) {
                    Text("CPU")
                        .foregroundStyle(secondary)
                        .fixedSize()
                    Sparkline(points: cpuPoints, color: cpuChartColor, ceiling: 100, lineWidth: 1.25, showBaseline: true)
                        .frame(width: 54, height: 13)
                    Text(MetricFormat.percent(cpuVal))
                        .fontWeight(.medium)
                        .monospacedDigit()
                        .foregroundStyle(cpuValueColor)
                        .frame(width: 44, alignment: .trailing)
                }
                .help(cpuVal.map { "CPU 使用率 \(MetricFormat.percent($0))" } ?? "CPU 使用率")

                lineSeparator.frame(width: 1, height: 11)

                HStack(spacing: 4) {
                    Text("内存")
                        .foregroundStyle(secondary)
                        .fixedSize()
                    Sparkline(points: memPoints, color: memChartColor, ceiling: 100, lineWidth: 1.25, showBaseline: true)
                        .frame(width: 54, height: 13)
                    Text(MetricFormat.percent(memVal))
                        .fontWeight(.medium)
                        .monospacedDigit()
                        .foregroundStyle(memValueColor)
                        .frame(width: 44, alignment: .trailing)
                }
                .help(memUsage.map { "已用 \(MetricFormat.bytes($0.usedBytes)) / 总量 \(MetricFormat.bytes($0.totalBytes))" } ?? "内存使用率")

                lineSeparator.frame(width: 1, height: 11)

                HStack(spacing: 6) {
                    HStack(spacing: 2) {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 10, weight: .semibold))
                        Text(upText)
                            .monospacedDigit()
                            .frame(width: 58, alignment: .trailing)
                    }
                    .foregroundStyle(fresh ? mint : secondary)

                    HStack(spacing: 2) {
                        Image(systemName: "arrow.down")
                            .font(.system(size: 10, weight: .semibold))
                        Text(downText)
                            .monospacedDigit()
                            .frame(width: 58, alignment: .trailing)
                    }
                    .foregroundStyle(fresh ? MonitorColor.blue : secondary)
                }
            }
            .monospacedDigit()
            .lineLimit(1)
            .padding(.horizontal, 8)
            .padding(.vertical, 2.5)
            .background((isDark ? Color.white : Color.black).opacity(0.045), in: Capsule())
        } else {
            Button {
                hostState.connectSelected?()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "play.fill").font(.system(size: 10))
                    Text(hostState.connecting ? "正在连接监控…" : "开启实时监控指标")
                }
                .foregroundStyle(hostState.connecting ? MonitorColor.copper : mint)
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background(mint.opacity(0.10), in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(hostState.connecting)
            .help("开启 \(cleanLabel(hostState.title)) 的 CPU / 内存 / 网络实时采集")
        }
    }
}
