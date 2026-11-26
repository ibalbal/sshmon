import SSHMonCore
import SwiftUI
import SSHMonShared

/// Context-menu preview card for a host row in `FleetDashboardView`.
struct HostRowContextPreview: View {
    let host: HostSnapshot
    let health: HostHealth
    let endpoint: String

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                HardwareLEDBadge(code: FleetHostRow.inferRoleCode(name: host.name), health: health)
                VStack(alignment: .leading, spacing: 2) {
                    Text(host.name)
                        .font(MobileType.headline)
                        .foregroundStyle(MobilePalette.text)
                    Text(endpoint)
                        .font(MobileType.monoCaption)
                        .foregroundStyle(MobilePalette.secondary)
                }
                Spacer()
                Text(health == .offline ? "离线" : (health == .attention ? "高负载" : "在线"))
                    .font(MobileType.monoCaptionStrong)
                    .foregroundStyle(health.color)
            }

            if health != .offline && health != .noData {
                HStack(spacing: 12) {
                    previewStat("CPU", host.cpuPercent)
                    previewStat("MEM", host.memoryPercent)
                    previewStat("DISK", host.diskPercent)
                }
                HStack {
                    Text("↓ \(MobileFormat.rate(host.receiveBytesPerSecond))")
                    Text("↑ \(MobileFormat.rate(host.sendBytesPerSecond))")
                    Spacer()
                    Text(MobileFormat.temperature(host.temperatureCelsius))
                }
                .font(MobileType.monoCaption)
                .foregroundStyle(MobilePalette.secondary)
            } else {
                Text(health == .offline ? FleetHostRow.offlineDurationLabel(sampledAt: host.sampledAt) : "等待数据上报")
                    .font(MobileType.footnote)
                    .foregroundStyle(MobilePalette.muted)
            }
        }
        .padding(16)
        .frame(width: 304)
        .background(MobilePalette.surface)
    }

    private func previewStat(_ title: String, _ value: Double?) -> some View {
        let hot = HostHealth.isMetricAttention(value)
        return VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(MobileType.monoMicro)
                .foregroundStyle(MobilePalette.muted)
            Text(MobileFormat.percent(value))
                .font(.system(.headline, design: .monospaced, weight: .bold))
                .foregroundStyle(hot ? MobilePalette.amber : MobilePalette.text)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}
