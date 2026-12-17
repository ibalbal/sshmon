import Foundation
import SSHMonPersistence
import SSHMonShared

extension FleetStore {
    public static func demoFleetSnapshots() -> [HostSnapshot] {
        let now = Date()
        func curve(_ values: [Double], stepSeconds: TimeInterval = 15.0) -> [SnapshotPoint] {
            values.enumerated().map { idx, val in
                let t = now.addingTimeInterval(Double(idx - (values.count - 1)) * stepSeconds)
                return SnapshotPoint(sampledAt: t, value: min(100, max(0, val)))
            }
        }
        return [
            HostSnapshot(
                hostID: demoIDs[0], name: "prod-01", status: .connected, sampledAt: now,
                cpuPercent: 94, memoryPercent: 42, temperatureCelsius: 52,
                receiveBytesPerSecond: 2_400_000, sendBytesPerSecond: 186_000, diskPercent: 63,
                cpuHistory: curve([40, 46, 52, 57, 61, 66, 70, 76, 82, 87, 91, 88, 92, 94]),
                memoryHistory: curve([41, 41, 42, 43, 42, 41, 42, 42, 43, 42, 42, 42, 42, 42])
            ),
            HostSnapshot(
                hostID: demoIDs[1], name: "mysql-01", status: .connected, sampledAt: now,
                cpuPercent: 12, memoryPercent: 78, temperatureCelsius: 46,
                receiveBytesPerSecond: 4_120_000, sendBytesPerSecond: 2_890_000, diskPercent: 40,
                cpuHistory: curve([10, 14, 12, 18, 11, 13, 12, 12]),
                memoryHistory: curve([76, 77, 78, 77, 78, 78, 78, 78])
            ),
            HostSnapshot(
                hostID: demoIDs[2], name: "worker-01", status: .connected, sampledAt: now,
                cpuPercent: 37, memoryPercent: 51, temperatureCelsius: 55,
                receiveBytesPerSecond: 920_000, sendBytesPerSecond: 410_000, diskPercent: 22,
                cpuHistory: curve([30, 42, 35, 50, 33, 39, 36, 37]),
                memoryHistory: curve([49, 50, 51, 52, 51, 51, 51, 51])
            ),
            HostSnapshot(
                hostID: demoIDs[3], name: "edge-gw", status: .connected, sampledAt: now,
                cpuPercent: 8, memoryPercent: 26, temperatureCelsius: 41,
                receiveBytesPerSecond: 620_000, sendBytesPerSecond: 310_000, diskPercent: 18,
                cpuHistory: curve([6, 9, 7, 8, 10, 7, 8, 8]),
                memoryHistory: curve([25, 26, 26, 26, 26, 26, 26, 26])
            ),
            HostSnapshot(
                hostID: demoIDs[4], name: "build-mac", status: .connected, sampledAt: now,
                cpuPercent: 55, memoryPercent: 64, temperatureCelsius: 59,
                receiveBytesPerSecond: 1_850_000, sendBytesPerSecond: 640_000, diskPercent: 71,
                cpuHistory: curve([20, 48, 70, 62, 58, 44, 60, 55]),
                memoryHistory: curve([60, 62, 63, 64, 64, 63, 64, 64])
            ),
            HostSnapshot(
                hostID: demoIDs[5], name: "staging", status: .disconnected,
                sampledAt: now.addingTimeInterval(-300),
                cpuPercent: 15, memoryPercent: 38, temperatureCelsius: 44,
                receiveBytesPerSecond: 0, sendBytesPerSecond: 0, diskPercent: 29,
                cpuHistory: [], memoryHistory: []
            ),
        ]
    }

    public static func demoHistorySamples(hostID: UUID, hours: Double) -> [BasicHistorySample] {
        let now = Date()
        let count = 48
        let step = (hours * 3600) / Double(count)
        let seed = Double(hostID.uuidString.utf8.last ?? 1)
        return (0..<count).map { i in
            let ts = now.addingTimeInterval(-Double(count - 1 - i) * step)
            let cpu = min(98, max(8, 42 + sin(Double(i) * 0.35 + seed) * 24))
            let mem = min(95, max(20, 62 + cos(Double(i) * 0.20 + seed) * 10))
            return BasicHistorySample(
                hostID: hostID, sampledAt: ts, cpuPercent: cpu, memoryPercent: mem,
                receiveBytesPerSecond: 2_400_000, sendBytesPerSecond: 950_000,
                temperatureCelsius: 54, volumePercent: 58
            )
        }
    }
}
