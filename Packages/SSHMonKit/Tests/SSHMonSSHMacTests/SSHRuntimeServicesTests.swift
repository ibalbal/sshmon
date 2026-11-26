import XCTest
import Foundation
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class SSHRuntimeServicesTests: XCTestCase {
    func testAppScopedKnownHostsOptionAndSurgicalTrustReset() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("sshmon-kh test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let khFile = dir.appendingPathComponent("SSHMon/known_hosts")
        SSHKnownHostsStore.ensurePrepared(at: khFile)
        XCTAssertTrue(FileManager.default.fileExists(atPath: khFile.path))

        let jump = SSHJumpChannel(name: "Corp", host: "jump.corp.invalid", port: 22, username: "relay")
        var config = SSHConnectionConfiguration(identifier: "srv-1", host: "10.0.0.15", username: "ubuntu", port: 2222, usesSSHConfig: false)
        config.jumpChannelID = jump.id
        config.jumpHost = jump
        config.knownHostsPath = khFile.path

        // Verify stock /usr/bin/ssh -G parses UserKnownHostsFile with spaces in path cleanly.
        let args = SSHArguments.make(config)
        let proc = Process(); let out = Pipe()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        proc.arguments = ["-G"] + args
        proc.standardInput = FileHandle.nullDevice; proc.standardOutput = out; proc.standardError = FileHandle.nullDevice
        try proc.run()
        let parsed = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        proc.waitUntilExit()
        XCTAssertEqual(proc.terminationStatus, 0)
        XCTAssertTrue(parsed.contains(khFile.path), parsed)

        let alias = try XCTUnwrap(SSHArguments.hostKeyAlias(config))
        let dummyKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILM+fK8b2fakekeymaterialforunittestonly0000"
        let initialContent = """
        \(alias) \(dummyKey)
        [10.0.0.15]:2222 \(dummyKey)
        unrelated-server.example.com \(dummyKey)
        """
        try Data(initialContent.utf8).write(to: khFile)

        try SSHKnownHostsStore.resetHostTrust(for: config, appFile: khFile, includeUserKnownHosts: false)
        let remaining = try String(contentsOf: khFile, encoding: .utf8)
        XCTAssertFalse(remaining.contains(alias))
        XCTAssertFalse(remaining.contains("[10.0.0.15]:2222"))
        XCTAssertTrue(remaining.contains("unrelated-server.example.com"))
    }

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

    func testHandshakeLimiterCapsPerScopeConcurrency() async throws {
        let limiter = SSHHandshakeLimiter(maxGlobal: 4, maxPerScope: 2, minimumSpacing: 0.02)
        let tracker = ConcurrencyTracker()

        await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<5 {
                group.addTask {
                    let release = try await limiter.acquire(scope: "jump:shared-bastion")
                    let current = tracker.enter()
                    XCTAssertLessThanOrEqual(current, 2, "Per-bastion concurrent handshakes must never exceed maxPerScope")
                    try? await Task.sleep(for: .milliseconds(35))
                    tracker.leave()
                    release()
                }
            }
        }
        XCTAssertEqual(tracker.maxObserved, 2)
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

    func testStreamPipeReadsEachFrameImmediatelyWithoutWaitingForLargeBuffer() throws {
        let pipe = Pipe()
        let reader = pipe.fileHandleForReading
        let writer = pipe.fileHandleForWriting
        defer {
            try? writer.close()
            try? reader.close()
        }

        let arrived = expectation(description: "Single small frame delivered while pipe stays open")
        let box = ByteCountBox()
        DispatchQueue.global().async {
            if let chunk = SSHStreamPipe.readChunk(from: reader, maxBytes: 16_384) {
                box.set(chunk.count)
                arrived.fulfill()
            }
        }

        let payload = Data("SM2\t{\"kind\":\"basic\",\"sequence\":0,\"uptime\":10.0,\"bootID\":\"b\"}\n".utf8)
        try writer.write(contentsOf: payload)

        // Note: writer is intentionally NOT closed yet (simulating a live 1 Hz SSH stream).
        wait(for: [arrived], timeout: 0.5)
        XCTAssertEqual(box.value, payload.count)
    }

    func testLongRunningMonitorStreamSurvivesOver64KBStderrWithTailRetained() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("sshmon-stderr-ring-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fakeNetd = dir.appendingPathComponent("fake-netd")
        let script = """
        #!/bin/sh
        printf 'SM2\\t{"kind":"basic","sequence":0,"uptime":10.0,"bootID":"b1","hostname":"mac","operatingSystem":"macOS 15","coreCount":8,"cpuPercent":12.5,"memory":["MemTotal: 8388608 kB","MemAvailable: 4194304 kB"]}\\n'
        i=0
        while [ "$i" -lt 900 ]; do
          printf 'warn-%04d-xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\\n' "$i" >&2
          i=$((i + 1))
        done
        printf 'TAIL_MARKER_899\\n' >&2
        printf 'SM2\\t{"kind":"basic","sequence":1,"uptime":11.0,"bootID":"b1","hostname":"mac","operatingSystem":"macOS 15","coreCount":8,"cpuPercent":15.0,"memory":["MemTotal: 8388608 kB","MemAvailable: 4194304 kB"]}\\n'
        exit 0
        """
        try Data(script.utf8).write(to: fakeNetd)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeNetd.path)

        let peerID = UUID().uuidString.lowercased()
        let countBox = ByteCountBox()
        let runner = try MeshPeerMonitorRunner(
            netdURL: fakeNetd,
            controlSocket: dir.appendingPathComponent("ctrl.sock").path,
            peerNodeID: peerID,
            timeoutSeconds: 10,
            onSnapshot: { snap in countBox.set(Int(snap.sequence) + 1) }
        )
        let result = try runner.execute()
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(countBox.value, 2)
        XCTAssertTrue(result.standardError.contains("TAIL_MARKER_899"))
        XCTAssertLessThanOrEqual(result.standardError.utf8.count, 65_536)
    }

    func testOnSnapshotCallbackRunsUnlockedWithoutReentrantDeadlock() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("sshmon-unlock-cb-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fakeNetd = dir.appendingPathComponent("fake-netd")
        let script = """
        #!/bin/sh
        printf 'SM2\\t{"kind":"basic","sequence":0,"uptime":10.0,"bootID":"b1","hostname":"mac","operatingSystem":"macOS 15","coreCount":8,"cpuPercent":20.0,"memory":["MemTotal: 8388608 kB","MemAvailable: 4194304 kB"]}\\n'
        sleep 5
        """
        try Data(script.utf8).write(to: fakeNetd)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeNetd.path)

        final class RunnerHolder: @unchecked Sendable {
            var runner: MeshPeerMonitorRunner?
        }
        let holder = RunnerHolder()
        let peerID = UUID().uuidString.lowercased()
        let runner = try MeshPeerMonitorRunner(
            netdURL: fakeNetd,
            controlSocket: dir.appendingPathComponent("ctrl.sock").path,
            peerNodeID: peerID,
            timeoutSeconds: 10,
            onSnapshot: { _ in
                // Re-entering cancel() synchronously inside onSnapshot acquires runner.lock.
                // If onSnapshot were called while holding NSLock, this would deadlock immediately.
                holder.runner?.cancel(reason: .cancelled)
            }
        )
        holder.runner = runner
        XCTAssertThrowsError(try runner.execute()) { err in
            XCTAssertEqual(err as? SSHError, .cancelled)
        }
    }
}

private final class ByteCountBox: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    func set(_ newValue: Int) { lock.lock(); count = newValue; lock.unlock() }
}

private final class ConcurrencyTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var current = 0
    private(set) var maxObserved = 0
    func enter() -> Int {
        lock.lock(); defer { lock.unlock() }
        current += 1
        if current > maxObserved { maxObserved = current }
        return current
    }
    func leave() {
        lock.lock(); defer { lock.unlock() }
        current -= 1
    }
}
