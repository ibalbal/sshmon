import SSHMonCore
import SwiftUI
import SSHMonPersistence
import SSHMonShared

/// 2×2 hardware telemetry spec grid (memory / storage / network / thermal).
struct HostDetailHardwareSpecGrid: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let host: HostSnapshot
    let liveMetrics: LinuxMetricsSnapshot?
    let isOffline: Bool

    var body: some View {
        let memDetail: String = {
            if let mem = liveMetrics?.memory {
                return "\(Self.gibText(mem.usedBytes)) / \(Self.gibText(mem.totalBytes))"
            }
            return "物理内存占用"
        }()

        let diskDetail: String = {
            if let vol = liveMetrics?.volumes.first {
                return "\(Self.gibText(vol.usedBytes)) / \(Self.gibText(vol.totalBytes))"
            }
            return "根挂载分区"
        }()

        let coreTag: String = {
            if let cores = liveMetrics?.host?.coreCount, cores > 0 {
                return "\(cores) vCPU"
            }
            return "THERMAL"
        }()

        let tempSub: String = {
            if let load = liveMetrics?.cpu?.loadAverages.first {
                return String(format: "Load %.2f", load)
            }
            return isOffline ? "节点离线" : "传感器读数"
        }()

        return Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(spacing: 10) {
                    progressSpecTile(title: "内存", tag: "RAM", value: host.memoryPercent, detail: memDetail, barTint: MobilePalette.accentText)
                    progressSpecTile(title: "存储", tag: "/ root", value: host.diskPercent, detail: diskDetail, barTint: MobilePalette.text.opacity(0.8))
                    networkSpecTile
                    thermalSpecTile(tag: coreTag, subtitle: tempSub)
                }
            } else {
                VStack(spacing: 10) {
                    HStack(spacing: 10) {
                        progressSpecTile(title: "内存", tag: "RAM", value: host.memoryPercent, detail: memDetail, barTint: MobilePalette.accentText)
                        progressSpecTile(title: "存储", tag: "/ root", value: host.diskPercent, detail: diskDetail, barTint: MobilePalette.text.opacity(0.8))
                    }
                    HStack(spacing: 10) {
                        networkSpecTile
                        thermalSpecTile(tag: coreTag, subtitle: tempSub)
                    }
                }
            }
        }
    }

    private func progressSpecTile(title: String, tag: String, value: Double?, detail: String, barTint: Color) -> some View {
        let hot = !isOffline && HostHealth.isMetricAttention(value)
        let frac: CGFloat = {
            guard !isOffline, let value, value.isFinite else { return 0 }
            return CGFloat(min(100, max(0, value)) / 100.0)
        }()

        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(title)
                    .font(MobileType.captionStrong)
                    .foregroundStyle(MobilePalette.secondary)
                Spacer(minLength: 4)
                Text(tag)
                    .font(MobileType.monoMicro)
                    .foregroundStyle(MobilePalette.muted)
            }

            Group {
                if !isOffline, let value, value.isFinite {
                    Text(Int(value.rounded()), format: .percent)
                        .contentTransition(.numericText(value: value))
                        .motionAware(MobileMotion.value, value: Int(value.rounded()))
                } else {
                    Text("—")
                }
            }
            .font(.system(.title2, design: .monospaced, weight: .bold))
            .foregroundStyle(hot ? MobilePalette.amber : MobilePalette.text)
            .lineLimit(1)

            Text(detail)
                .font(MobileType.monoMicro)
                .foregroundStyle(MobilePalette.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)

            GeometryReader { proxy in
                let w = max(0, proxy.size.width)
                let fillW = frac > 0 ? max(3.5, w * frac) : 0
                ZStack(alignment: .leading) {
                    Capsule().fill(MobilePalette.progressTrack)
                    Capsule()
                        .fill(hot ? MobilePalette.amber : barTint)
                        .frame(width: fillW)
                        .motionAware(MobileMotion.value, value: frac)
                }
            }
            .frame(height: 3.5)
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(MobileMetrics.tilePadding)
        .serverCard()
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title) \(MobileFormat.percent(value))，\(detail)")
    }

    private var networkSpecTile: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("网络吞吐")
                    .font(MobileType.captionStrong)
                    .foregroundStyle(MobilePalette.secondary)
                Spacer(minLength: 4)
                Text("eth0")
                    .font(MobileType.monoMicro)
                    .foregroundStyle(MobilePalette.muted)
            }

            Text("↓ \(MobileFormat.rate(isOffline ? nil : host.receiveBytesPerSecond))")
                .font(.system(.callout, design: .monospaced, weight: .bold))
                .foregroundStyle(MobilePalette.text)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .padding(.top, 2)

            Text("↑ \(MobileFormat.rate(isOffline ? nil : host.sendBytesPerSecond))")
                .font(MobileType.monoCaption)
                .foregroundStyle(MobilePalette.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(MobileMetrics.tilePadding)
        .serverCard()
        .accessibilityElement(children: .combine)
        .accessibilityLabel("网络下载 \(MobileFormat.rate(host.receiveBytesPerSecond))，上传 \(MobileFormat.rate(host.sendBytesPerSecond))")
    }

    private func thermalSpecTile(tag: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("核心与温度")
                    .font(MobileType.captionStrong)
                    .foregroundStyle(MobilePalette.secondary)
                Spacer(minLength: 4)
                Text(tag)
                    .font(MobileType.monoMicro)
                    .foregroundStyle(MobilePalette.muted)
            }

            Text(MobileFormat.temperature(isOffline ? nil : host.temperatureCelsius))
                .font(.system(.title2, design: .monospaced, weight: .bold))
                .foregroundStyle(MobilePalette.text)
                .lineLimit(1)

            Text(subtitle)
                .font(MobileType.monoMicro)
                .foregroundStyle(MobilePalette.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(MobileMetrics.tilePadding)
        .serverCard()
        .accessibilityElement(children: .combine)
        .accessibilityLabel("核心温度 \(MobileFormat.temperature(host.temperatureCelsius))，\(subtitle)")
    }

    private static func gibText(_ bytes: UInt64) -> String {
        let gib = Double(bytes) / 1_073_741_824.0
        if gib >= 100 { return String(format: "%.0f GiB", gib) }
        return String(format: "%.1f GiB", gib)
    }
}
