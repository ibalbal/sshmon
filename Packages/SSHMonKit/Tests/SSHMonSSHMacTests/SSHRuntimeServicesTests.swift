import XCTest
import Foundation
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class SSHRuntimeServicesTests: XCTestCase {
    func testOrphanSweeperRemovesDeadAppDirectoryAndKeepsLiveDirectory() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("sshmon-sweep-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let deadDir = root.appendingPathComponent("sm-dead0001", isDirectory: true)
        let liveDir = root.appendingPathComponent("sm-live0002", isDirectory: true)
        try FileManager.default.createDirectory(at: deadDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: liveDir, withIntermediateDirectories: true)

        let deadRecord = SSHOrphanSweeper.OwnerRecord(appPID: 999_999, sshPID: 0, createdAt: Date().timeIntervalSince1970 - 60)
        try JSONEncoder().encode(deadRecord).write(to: deadDir.appendingPathComponent("owner.json"))
        SSHOrphanSweeper.recordOwner(directory: liveDir, sshPID: 0)

        SSHOrphanSweeper.sweep(in: root, currentPID: getpid())

        XCTAssertFalse(FileManager.default.fileExists(atPath: deadDir.path), "Dead app's sm-* directory must be swept")
        XCTAssertTrue(FileManager.default.fileExists(atPath: liveDir.path), "Current live app's sm-* directory must stay intact")
    }

    func testPseudoFilesystemsAndSnapMountsAreFilteredWhileRealDataVolumesStay() {
        var processor = LinuxMetricsProcessor()
        let basic = LinuxRawFrame(
            kind: "basic", sequence: 1, uptime: 100, bootID: "boot-1", hostname: "prod",
            coreCount: 4, clockTicks: 100, pageSize: 4096,
            cpu: ["cpu 100 0 50 850 0 0 0 0"], load: "0.20 0.15 0.10",
            memory: ["MemTotal: 8000000 kB", "MemAvailable: 6000000 kB"]
        )
        XCTAssertNotNil(processor.process(basic))

        let volumes = LinuxRawFrame(
            kind: "volumes", sequence: 1, uptime: 101, bootID: "boot-1",
            volumeLines: [
                "Filesystem 1024-blocks Used Available Capacity Mounted on",
                "/dev/vda1 41943040 12582912 29360128 30% /",
                "/dev/loop0 65536 65536 0 100% /snap/core20/2015",
                "squashfs 131072 131072 0 100% /var/snap/lxd/common",
                "tmpfs 4000000 40000 3960000 1% /run/user/1000",
                "overlay 104857600 98566144 6291456 94% /var/lib/docker/overlay2/abc/merged",
                "/dev/vdb1 524288000 492830720 31457280 94% /data"
            ]
        )
        let snapshot = processor.process(volumes)
        let mounts = snapshot?.volumes.map(\.mountPoint) ?? []
        XCTAssertEqual(mounts, ["/", "/data"], "Pseudo/snap/overlay mounts must be filtered while real block volumes remain")
    }

}
