import SwiftUI
import SSHMonShared

struct AnomalySpotlightCard: View {
    let host: HostSnapshot
    let metadata: (endpoint: String, tag: String?)

    private var primaryAnomalyLabel: (badge: String, value: Double?) {
        let cpu = host.cpuPercent ?? 0
        let mem = host.memoryPercent ?? 0
        let disk = host.diskPercent ?? 0
        if cpu >= mem && cpu >= disk {
            return ("CPU 持续偏高", host.cpuPercent)
        } else if mem >= disk {
            return ("内存高水位", host.memoryPercent)
        } else {
            return ("磁盘高水位", host.diskPercent)
        }
    }

    var body: some View {
        MobileGlassCard(cornerRadius: 19, tintGlow: MobilePalette.amber, padding: 13) {
            VStack(spacing: 10) {
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(MobileType.captionStrong)
                                .foregroundStyle(MobilePalette.amber)
                            Text(host.name)
                                .font(MobileType.headline)
                                .foregroundStyle(MobilePalette.text)
                                .lineLimit(1)
                            Text(primaryAnomalyLabel.badge)
                                .font(MobileType.badge)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(MobilePalette.amber.opacity(0.18), in: Capsule())
                                .foregroundStyle(MobilePalette.amber)
                                .fixedSize()
                        }
                        Text("\(metadata.endpoint) · 内存 \(MobileFormat.percent(host.memoryPercent)) · 盘 \(MobileFormat.percent(host.diskPercent))")
                            .font(MobileType.monoCaption)
                            .monospacedDigit()
                            .foregroundStyle(MobilePalette.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 6)
                    Text(MobileFormat.percent(primaryAnomalyLabel.value))
                        .font(MobileType.spotlightMetric)
                        .monospacedDigit()
                        .minimumScaleFactor(0.75)
                        .lineLimit(1)
                        .foregroundStyle(MobilePalette.amber)
                        .fixedSize()
                }

                MobileStocksWaveform(
                    points: host.cpuHistory.isEmpty ? host.memoryHistory : host.cpuHistory,
                    color: MobilePalette.amber
                )
                .frame(height: 28)
            }
            .contentShape(Rectangle())
        }
    }
}
