import Foundation
import SSHMonShared
import WidgetKit

struct MonitorEntry: TimelineEntry {
    let date: Date
    let hosts: [HostSnapshot]
    let message: String?
    let isPreview: Bool

    static var placeholder: MonitorEntry {
        let date = Date()
        let specs: [(String, String, Double, Double, Double?, Double, Double, Double)] = [
            ("00000000-0000-0000-0000-000000000001", "示例服务器", 24, 62, nil, 128_400, 34_200, 47),
            ("00000000-0000-0000-0000-000000000002", "db-primary-01", 41, 76, 52, 1_840_000, 620_000, 68),
            ("00000000-0000-0000-0000-000000000003", "worker-node-02", 68, 54, 58, 420_000, 910_000, 53),
            ("00000000-0000-0000-0000-000000000004", "edge-gateway-hk", 15, 38, nil, 3_600_000, 2_150_000, 31)
        ]
        let sampleHosts = specs.enumerated().map { index, item in
            let curve = (0..<31).map { step in
                let wave = sin(Double(step + index * 4) * 0.36) * 9.0 + cos(Double(step) * 0.75) * 3.5
                let sampleValue = min(98, max(4, item.2 + wave))
                return SnapshotPoint(sampledAt: date.addingTimeInterval(Double(step - 30) * 2), value: sampleValue)
            }
            return HostSnapshot(
                hostID: UUID(uuidString: item.0) ?? UUID(),
                name: item.1,
                status: .connected,
                sampledAt: date,
                cpuPercent: item.2,
                memoryPercent: item.3,
                temperatureCelsius: item.4,
                receiveBytesPerSecond: item.5,
                sendBytesPerSecond: item.6,
                diskPercent: item.7,
                cpuHistory: curve
            )
        }
        return MonitorEntry(date: date, hosts: sampleHosts, message: nil, isPreview: true)
    }

    func makeTimeline() -> Timeline<MonitorEntry> {
        // A scheduled stale transition uses sample time, never WidgetKit's load time.
        let refresh = date.addingTimeInterval(WidgetSnapshotContract.reloadInterval)
        let transitions = Set(hosts.compactMap { host -> Date? in
            guard host.status == .connected, let sample = host.sampledAt else { return nil }
            let staleDate = sample.addingTimeInterval(WidgetSnapshotContract.maximumAge + 1)
            return staleDate > date && staleDate < refresh ? staleDate : nil
        }).sorted()
        let entries = [self] + transitions.map {
            MonitorEntry(date: $0, hosts: hosts, message: message, isPreview: false)
        }
        return Timeline(entries: entries, policy: .after(refresh))
    }
}
