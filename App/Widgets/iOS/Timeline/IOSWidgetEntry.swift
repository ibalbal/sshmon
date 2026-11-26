import Foundation
import SSHMonShared
import WidgetKit

struct IOSWidgetEntry: TimelineEntry {
    /// Readings older than this are rendered as stale (matches the home-screen widgets).
    static let staleAge: TimeInterval = 90

    let date: Date
    let host: HostSnapshot?
    let fleet: [HostSnapshot]
    let isPreview: Bool
    /// The user pinned a specific server in the widget configuration, but it no longer exists.
    var isConfiguredHostMissing: Bool = false

    var isHostStale: Bool {
        guard let host, !isPreview else { return false }
        return host.isStale(at: date, maximumAge: Self.staleAge)
    }

    /// Live, connected and fresh — the only state in which raw readings may be shown unqualified.
    var isHostLive: Bool {
        guard let host else { return false }
        return isPreview || (host.status == .connected && !isHostStale)
    }

    static var placeholder: IOSWidgetEntry {
        let now = Date()
        let id = UUID(uuidString: "00000000-0000-0000-0000-000000000001") ?? UUID()
        let curve = (0..<24).map { i in
            SnapshotPoint(sampledAt: now.addingTimeInterval(Double(i - 23) * 2.5), value: 32 + sin(Double(i) * 0.4) * 14)
        }
        let demo = HostSnapshot(
            hostID: id, name: "hk-prod-api-01", status: .connected, sampledAt: now,
            cpuPercent: 38, memoryPercent: 64, temperatureCelsius: 51,
            receiveBytesPerSecond: 3_600_000, sendBytesPerSecond: 1_120_000, diskPercent: 52,
            cpuHistory: curve, memoryHistory: curve
        )
        return IOSWidgetEntry(date: now, host: demo, fleet: [demo], isPreview: true)
    }
}
