#if DEBUG
import SwiftUI
import SSHMonShared

@MainActor
private enum WatchHomePreviewFixtures {
    static func makeHost(
        index: Int,
        name: String,
        cpu: Double?,
        mem: Double?,
        disk: Double?,
        status: SnapshotConnectionStatus = .connected,
        age: TimeInterval = 0
    ) -> HostSnapshot {
        let sampled = Date().addingTimeInterval(-age)
        return HostSnapshot(
            hostID: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", index + 1)) ?? UUID(),
            name: name, status: status, sampledAt: sampled,
            cpuPercent: cpu, memoryPercent: mem, temperatureCelsius: 52,
            receiveBytesPerSecond: 2_400_000, sendBytesPerSecond: 186_000, diskPercent: disk
        )
    }

    static var normalHosts: [HostSnapshot] {
        [
            makeHost(index: 0, name: "prod-01", cpu: 94, mem: 42, disk: 63),
            makeHost(index: 1, name: "mysql-01", cpu: 12, mem: 78, disk: 40),
            makeHost(index: 2, name: "worker-01", cpu: 37, mem: 51, disk: 22),
            makeHost(index: 3, name: "staging", cpu: nil, mem: nil, disk: nil, status: .disconnected, age: 300),
        ]
    }
}

#Preview("Watch Home · Server Ops") {
    WatchHomeView(model: .makePreview(hosts: WatchHomePreviewFixtures.normalHosts))
}
#endif
