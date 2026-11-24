import SwiftUI
import SSHMonShared

struct StocksFleetHostCard: View {
    let host: HostSnapshot
    let metadata: (endpoint: String, tag: String?)
    let isOffline: Bool

    var body: some View {
        MobileGlassCard(cornerRadius: 17, tintGlow: isOffline ? MobilePalette.coral : nil, padding: 12) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 3.5) {
                    HStack(spacing: 5.5) {
                        Circle()
                            .fill(isOffline ? MobilePalette.coral : MobilePalette.mint)
                            .frame(width: 6.5, height: 6.5)
                        Text(host.name)
                            .font(MobileType.cardTitle)
                            .foregroundStyle(MobilePalette.text)
                            .lineLimit(1)
                        if isOffline {
                            Text("离线")
                                .font(MobileType.badge)
                                .padding(.horizontal, 5.5)
                                .padding(.vertical, 1.5)
                                .background(MobilePalette.coral.opacity(0.14), in: Capsule())
                                .foregroundStyle(MobilePalette.coral)
                                .fixedSize()
                        }
                    }

                    let lineTwo = (!isOffline && metadata.tag != nil) ? "\(metadata.tag!) · \(metadata.endpoint)" : metadata.endpoint
                    Text(lineTwo)
                        .font(MobileType.monoMicro)
                        .monospacedDigit()
                        .foregroundStyle(isOffline ? MobilePalette.coral.opacity(0.88) : MobilePalette.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if !isOffline {
                    MobileStocksWaveform(points: host.cpuHistory, color: MobilePalette.mint)
                        .frame(width: 58, height: 26)
                }

                VStack(alignment: .trailing, spacing: 3) {
                    Text(isOffline ? "—" : MobileFormat.percent(host.cpuPercent))
                        .font(MobileType.cardMetric)
                        .monospacedDigit()
                        .minimumScaleFactor(0.75)
                        .lineLimit(1)
                        .foregroundStyle(isOffline ? MobilePalette.muted : MobilePalette.text)

                    if isOffline {
                        Text("查看详情 ›")
                            .font(MobileType.micro)
                            .foregroundStyle(MobilePalette.secondary)
                    } else {
                        HStack(spacing: 5) {
                            Text("M \(MobileFormat.percent(host.memoryPercent))")
                            Text("D \(MobileFormat.percent(host.diskPercent))")
                        }
                        .font(MobileType.monoMicro)
                        .monospacedDigit()
                        .foregroundStyle(MobilePalette.secondary)
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            .contentShape(Rectangle())
        }
    }
}
