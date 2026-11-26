import SwiftUI
import WidgetKit
import SSHMonShared

struct MonitorWatchEntry: TimelineEntry {
    var date: Date
    let host: HostSnapshot?
    let metric: ComplicationMetric
    var layout: ComplicationLayout = .resources
    var style: WatchWidgetStyle = .resources
    var hosts: [HostSnapshot] = []
    var failed = false
    var configured = true
    var appGroupUnavailable = false
    var hostRemoved = false
    var preview = false
    // WidgetKit scheduling is not a realtime sampling clock. The sample time is always visible.
    static let maximumAge = WatchDisplayPolicy.maximumAge
    var stale: Bool { failed || host?.isStale(at: date, maximumAge: Self.maximumAge) != false }
    var value: Double? { metric.value(in: host) }
    var status: String {
        if preview { return "预览" }
        if !configured { return appGroupUnavailable ? "需签名共享组" : "请在 iPhone 配对" }
        if failed { return "连接失败" }
        guard let host else { return hostRemoved ? "服务器已移除" : "暂无服务器" }
        switch host.status {
        case .connecting: return "采样中"
        case .disconnected: return "已断开"
        case .error: return "采集失败"
        case .connected:
            if stale { return "数据过期" }
            if [host.cpuPercent, host.memoryPercent, host.diskPercent].contains(where: { ($0 ?? 0) >= 90 }) { return "高占用" }
            return "快照"
        }
    }
    var tint: Color {
        if let host, host.status == .disconnected || host.status == .error {
            return WatchPalette.critical
        }
        if stale { return WatchPalette.secondary }
        return (value ?? 0) >= 90 ? WatchPalette.warning : WatchPalette.accent
    }
    static var sample: Self {
        let now = Date()
        let hosts = (0..<3).map { index in
            let value = [23.0, 13, 94][index]
            return HostSnapshot(
                hostID: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", index + 1)) ?? UUID(),
                name: ["production-01", "mysql-01", "worker-01"][index],
                status: .connected,
                sampledAt: now,
                cpuPercent: value,
                memoryPercent: [62, 79, 42][index],
                receiveBytesPerSecond: 2_400_000,
                sendBytesPerSecond: 186_000,
                diskPercent: [48, 65, 76][index],
                cpuHistory: (0..<30).map { SnapshotPoint(sampledAt: now.addingTimeInterval(Double($0 - 29) * 2), value: min(100, value + sin(Double($0)) * 5)) },
                memoryHistory: (0..<30).map { SnapshotPoint(sampledAt: now.addingTimeInterval(Double($0 - 29) * 2), value: [62.0, 79, 42][index] + sin(Double($0) / 4) * 2) }
            )
        }
        return Self(date: now, host: hosts[0], metric: .cpu, hosts: hosts, preview: true)
    }
}
