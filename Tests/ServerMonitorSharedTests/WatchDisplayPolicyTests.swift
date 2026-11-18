import Foundation
import XCTest
@testable import ServerMonitorShared

final class WatchDisplayPolicyTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func host(_ name: String, age: TimeInterval = 0, cpu: Double? = 20, memory: Double? = 30,
                      disk: Double? = 40, status: SnapshotConnectionStatus = .connected) -> HostSnapshot {
        HostSnapshot(hostID: UUID(), name: name, status: status, sampledAt: now.addingTimeInterval(-age),
                     cpuPercent: cpu, memoryPercent: memory, diskPercent: disk)
    }

    func testFleetUsesThreeHostsAndKeepsExplicitHostVisible() {
        let hosts = [host("z"), host("b"), host("a"), host("c")]
        XCTAssertEqual(WatchDisplayPolicy.fleet(hosts).map(\.name), ["a", "b", "c"])
        XCTAssertEqual(WatchDisplayPolicy.fleet(hosts, preferredID: hosts[0].hostID).map(\.name), ["z", "a", "b"])
    }

    func testAttentionIncludesMemoryAndDiskAndPrioritizesLostVisibility() {
        let cpu = host("cpu", cpu: 94), disk = host("disk", disk: 99), memory = host("memory", memory: 100)
        XCTAssertEqual(WatchDisplayPolicy.attentionHost([cpu, disk], at: now)?.hostID, disk.hostID)
        XCTAssertEqual(WatchDisplayPolicy.attentionHost([cpu, disk, memory], at: now)?.hostID, memory.hostID)
        let offline = host("offline", status: .disconnected)
        XCTAssertEqual(WatchDisplayPolicy.attentionHost([memory, offline], at: now)?.hostID, offline.hostID)
        XCTAssertNil(WatchDisplayPolicy.attentionHost([], at: now))
    }

    func testEveryVisibleHostsExpiryGetsATimelineEntryWithoutRefreshingItsSampleTime() {
        let hosts = [host("a", age: 10), host("b", age: 100), host("same", age: 100),
                     host("old", age: 2_000), host("disconnected", status: .disconnected), host("clock-error", age: -10)]
        XCTAssertEqual(WatchDisplayPolicy.expiryDates(hosts, after: now), [now.addingTimeInterval(1_101), now.addingTimeInterval(1_191)])
        XCTAssertFalse(hosts[1].isStale(at: now.addingTimeInterval(1_100), maximumAge: WatchDisplayPolicy.maximumAge))
        XCTAssertTrue(hosts[1].isStale(at: now.addingTimeInterval(1_101), maximumAge: WatchDisplayPolicy.maximumAge))
        XCTAssertEqual(hosts[1].sampledAt, now.addingTimeInterval(-100))
    }
}
