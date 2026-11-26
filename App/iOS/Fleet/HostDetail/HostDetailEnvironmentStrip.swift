import SSHMonCore
import SwiftUI
import SSHMonPersistence
import SSHMonShared

/// Status / OS / uptime strip at the top of `MobileHostDetailView`.
struct HostDetailEnvironmentStrip: View {
    let host: HostSnapshot
    let health: HostHealth
    let liveMetrics: LinuxMetricsSnapshot?

    private var isOffline: Bool {
        health == .offline
    }

    var body: some View {
        let osText = liveMetrics?.host?.operatingSystem.isEmpty == false
            ? (liveMetrics?.host?.operatingSystem ?? "Linux")
            : (FleetHostRow.inferRoleCode(name: host.name) == "MAC" ? "macOS" : "Linux")
        let rightMeta: String = {
            if isOffline {
                return host.sampledAt.map { "最后采样 \(MobileFormat.shortTime($0))" } ?? "无心跳"
            }
            if let up = liveMetrics?.serverUptime, up > 0 {
                return MobileFormat.uptime(up)
            }
            return host.sampledAt.map { "采样 \(MobileFormat.clockTime($0))" } ?? ""
        }()

        return HStack(spacing: 6) {
            Circle()
                .fill(health.color)
                .frame(width: 7, height: 7)
            Text(primaryStatusTitle)
                .font(MobileType.captionStrong)
                .foregroundStyle(health.color)
            Text("· \(osText)")
                .font(MobileType.monoCaption)
                .foregroundStyle(MobilePalette.secondary)
                .lineLimit(1)
            Spacer(minLength: 6)
            Text(rightMeta)
                .font(MobileType.monoCaption)
                .foregroundStyle(MobilePalette.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 4)
        .accessibilityElement(children: .combine)
    }

    private var primaryStatusTitle: String {
        switch health {
        case .offline: return FleetHostRow.offlineDurationLabel(sampledAt: host.sampledAt)
        case .noData: return "等待数据"
        case .attention:
            if HostHealth.isMetricAttention(host.cpuPercent) { return "CPU 高负载" }
            if HostHealth.isMetricAttention(host.memoryPercent) { return "内存偏高" }
            if HostHealth.isMetricAttention(host.diskPercent) { return "存储偏紧" }
            return "需要关注"
        case .normal: return "在线运行"
        }
    }
}
