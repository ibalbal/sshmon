import SSHMonTestSupport
import SSHMonShared
import AppKit
import Foundation
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

extension MeshAppTests {

    @MainActor
    func testPlanAAdaptiveSyncLoopAdjustsInterval15sTo3sAndPersistsToggle() async throws {
        let testDefaults = AirTTYPreferences()

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sm-plana-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mockIPC = MockSnapshotMeshIPCClient(
            statusToReturn: MeshDaemonStatus(
                running: true,
                loggedIn: true,
                serverUrl: "https://mesh.sshmon.app",
                signalConnected: true,
                selfNodeId: "node-mac-plan-a"
            ),
            scriptedIntervals: [15, 3, 1, 120]
        )
        let intervals = AsyncStream<Int>.makeStream()
        let ticks = AsyncStream<Void>.makeStream()
        defer { ticks.continuation.finish(); intervals.continuation.finish() }

        let controller = MeshDaemonController(
            isDemo: false,
            autoLaunchDaemon: false,
            dataRoot: AirTTYDataRoot.process.paths,
            customSocketPath: tempDir.appendingPathComponent("ctrl.sock").path,
            customStateDirectory: tempDir.appendingPathComponent("state", isDirectory: true),
            ipcClient: mockIPC,
            defaults: testDefaults,
            snapshotDebounceDuration: .milliseconds(20),
            syncSleepHandler: { seconds in
                intervals.continuation.yield(seconds)
                for await _ in ticks.stream { return }
                try Task.checkCancellation()
            }
        )
        addTeardownBlock { @MainActor in await controller.shutdown() }

        XCTAssertTrue(controller.cloudSnapshotSyncEnabled)

        let sampleHostID = UUID().uuidString
        controller.snapshotCollector = {
            [
                MeshScalarHostSnapshot(
                    hostID: sampleHostID,
                    name: "edge-api",
                    status: "connected",
                    sampledAt: 1_731_945_598_000,
                    cpuPercent: 31.2,
                    memoryPercent: 48.5
                )
            ]
        }

        await controller.refreshStatusSilently()

        for index in 0..<4 {
            let interval = try await nextAirTTYTestEvent(intervals.stream, "snapshot interval \(index)")
            XCTAssertEqual(interval, [15, 3, 2, 60][index])
            if index < 3 { ticks.continuation.yield(()) }
        }
        XCTAssertEqual(mockIPC.reports.count, 4)
        let syncLoop = try XCTUnwrap(controller.snapshotSyncTask)
        XCTAssertEqual(controller.syncedHostCount, 1)
        XCTAssertNotNil(controller.lastSnapshotSyncAt)
        XCTAssertEqual(controller.snapshotSyncError, "")
        XCTAssertEqual(mockIPC.reports.first?.sourceNodeId, "node-mac-plan-a")
        XCTAssertEqual(mockIPC.reports.first?.hosts.first?.hostID, sampleHostID)

        let countAfterDisable = mockIPC.reports.count
        controller.cloudSnapshotSyncEnabled = false
        XCTAssertEqual(testDefaults.object(forKey: "mesh.sync-snapshots.v1") as? Bool, false)
        XCTAssertFalse(controller.isSnapshotSyncActive)
        await syncLoop.value
        XCTAssertEqual(mockIPC.reports.count, countAfterDisable)
    }

    @MainActor
    func testAppModelPrivacyRedactionAndImmediateDebouncedPushOnStateChange() async throws {
        _ = NSApplication.shared
        let testDefaults = AirTTYPreferences()

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sm-privacy-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sshServer = ServerDefinition(
            id: UUID(uuidString: "AAAAAAAA-1111-2222-3333-BBBBBBBBBBBB")!,
            name: "Prod Core DB", host: "198.51.100.77", port: 22022,
            username: "topsecret_ssh_user", authentication: .privateKey,
            privateKeyPath: "/Users/ops/.ssh/id_ed25519_ultra_secret", usesSSHConfig: false
        )
        let unnamedSSHServer = ServerDefinition(
            id: UUID(uuidString: "CCCCCCCC-1111-2222-3333-DDDDDDDDDDDD")!,
            name: "", host: "10.99.88.55", port: 22,
            username: "internal_admin", authentication: .password, usesSSHConfig: false
        )
        let peerSelfServer = ServerDefinition(
            id: UUID(uuidString: "EEEEEEEE-1111-2222-3333-FFFFFFFFFFFF")!,
            name: "Peer Mac Node", host: "peer.local", port: 22, username: "",
            authentication: .agent, usesSSHConfig: false, peerNodeID: "node-remote-peer", isPeerSelfHost: true
        )
        testDefaults.set(try JSONEncoder().encode([sshServer, unnamedSSHServer, peerSelfServer]), forKey: "servers.v1")
        testDefaults.set(false, forKey: "strip.visible.v1")

        let mockIPC = MockSnapshotMeshIPCClient(
            statusToReturn: MeshDaemonStatus(
                running: true, loggedIn: true, serverUrl: "https://mesh.sshmon.app",
                signalConnected: true, selfNodeId: "node-mac-main"
            ),
            scriptedIntervals: [15, 3, 3]
        )
        let controller = MeshDaemonController(
            isDemo: false, autoLaunchDaemon: false,
            dataRoot: AirTTYDataRoot.process.paths,
            customSocketPath: tempDir.appendingPathComponent("ctrl.sock").path,
            customStateDirectory: tempDir.appendingPathComponent("state", isDirectory: true),
            ipcClient: mockIPC, defaults: testDefaults, snapshotDebounceDuration: .milliseconds(35)
        )
        let model = AppModel(
            isDemo: true,
            autoLaunchMeshDaemon: false, storage: .memory(defaults: testDefaults), customMeshController: controller,
            initialServers: [sshServer, unnamedSSHServer, peerSelfServer]
        )

        await controller.refreshStatusSilently()
        try await nextAirTTYTestEvent(mockIPC.submissions.stream, "snapshot report") { $0 >= 1 }
        XCTAssertGreaterThanOrEqual(mockIPC.reports.count, 1)

        let sampledDate = Date(timeIntervalSince1970: 1_731_945_600.0)
        let state = try XCTUnwrap(model.states[sshServer.id])
        let richSnapshot = LinuxMetricsSnapshot(
            receivedAt: sampledDate, serverUptime: 86_400, sequence: 1,
            host: LinuxHostInfo(hostname: "internal-secret-hostname", operatingSystem: "Ubuntu 24.04", kernel: "6.8", coreCount: 16),
            cpu: LinuxCPUUsage(overallPercent: 44.5, perCore: [:], loadAverages: [1.2, 1.0, 0.8]),
            memory: LinuxMemoryUsage(totalBytes: 10_000, availableBytes: 3_500, usedBytes: 6_500, swapTotalBytes: 0, swapUsedBytes: 0, cachedBytes: 1_000),
            networks: [
                LinuxNetworkInterface(
                    name: "eth0", receivedBytes: 100_000, transmittedBytes: 50_000,
                    receiveBytesPerSecond: 1_250_000, transmitBytesPerSecond: 320_000,
                    receiveErrors: 0, transmitErrors: 0, receiveDrops: 0, transmitDrops: 0,
                    addresses: ["198.51.100.77"], isVirtual: false
                )
            ],
            disks: [],
            volumes: [
                LinuxVolumeUsage(filesystem: "/dev/nvme0n1p1", mountPoint: "/", totalBytes: 1_000, usedBytes: 580, availableBytes: 420, capacityPercent: 58.0)
            ],
            temperatures: [
                LinuxTemperature(id: "cpu-0", device: "coretemp", label: "Package", celsius: 57.5, isCPUCandidate: true)
            ],
            processes: [
                LinuxProcessUsage(pid: 101, startTimeTicks: 1, name: "postgres --password=leaked_db_pass", cpuPercent: 12.0, residentBytes: 1024, state: "R")
            ],
            containers: [
                LinuxContainerUsage(id: "c1", name: "secret-billing-vault", state: "running", status: "Up", cpuPercent: 4.0, memoryBytes: 512, memoryLimitBytes: 1024, memoryPercent: 50.0)
            ],
            modules: [
                "cpu": LinuxModuleStatus(.available, sampledAt: sampledDate),
                "memory": LinuxModuleStatus(.available, sampledAt: sampledDate),
                "network": LinuxModuleStatus(.available, sampledAt: sampledDate),
                "volumes": LinuxModuleStatus(.available, sampledAt: sampledDate),
                "temperatures": LinuxModuleStatus(.available, sampledAt: sampledDate),
                "processes": LinuxModuleStatus(.available, sampledAt: sampledDate),
                "containers": LinuxModuleStatus(.available, sampledAt: sampledDate)
            ]
        )

        let countBeforeConnect = mockIPC.reports.count
        state.apply(richSnapshot)
        try await nextAirTTYTestEvent(mockIPC.submissions.stream, "snapshot report") { $0 > countBeforeConnect }
        XCTAssertGreaterThan(mockIPC.reports.count, countBeforeConnect)
        XCTAssertEqual(controller.currentSnapshotSyncIntervalSeconds, 3)

        let connectedReport = try XCTUnwrap(mockIPC.reports.last)
        XCTAssertEqual(connectedReport.hosts.count, 2)
        let reportedProd = try XCTUnwrap(connectedReport.hosts.first { $0.hostID == sshServer.id.uuidString })
        XCTAssertEqual(reportedProd.name, "Prod Core DB")
        XCTAssertEqual(reportedProd.status, "connected")
        XCTAssertEqual(reportedProd.sampledAt, 1_731_945_600_000)
        XCTAssertEqual(try XCTUnwrap(reportedProd.cpuPercent), 44.5, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(reportedProd.memoryPercent), 65.0, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(reportedProd.diskPercent), 58.0, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(reportedProd.temperatureCelsius), 57.5, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(reportedProd.receiveBytesPerSecond), 1_250_000, accuracy: 0.1)
        XCTAssertEqual(try XCTUnwrap(reportedProd.sendBytesPerSecond), 320_000, accuracy: 0.1)

        let reportedUnnamed = try XCTUnwrap(connectedReport.hosts.first { $0.hostID == unnamedSSHServer.id.uuidString })
        XCTAssertEqual(reportedUnnamed.name, "服务器 CCCCCC")

        let wireJSON = String(decoding: try MeshJSON.makeEncoder().encode(connectedReport), as: UTF8.self)
        for secret in [
            "198.51.100.77", "22022", "topsecret_ssh_user", "id_ed25519_ultra_secret",
            "10.99.88.55", "internal_admin", "internal-secret-hostname", "leaked_db_pass", "secret-billing-vault"
        ] {
            XCTAssertFalse(wireJSON.contains(secret), "Wire payload MUST NOT leak \(secret)")
        }

        let countBeforeDisconnect = mockIPC.reports.count
        state.invalidateConnection()
        try await nextAirTTYTestEvent(mockIPC.submissions.stream, "snapshot report") { $0 > countBeforeDisconnect }
        XCTAssertGreaterThan(mockIPC.reports.count, countBeforeDisconnect)
        let disconnectedReport = try XCTUnwrap(mockIPC.reports.last)
        let afterDisconnect = try XCTUnwrap(disconnectedReport.hosts.first { $0.hostID == sshServer.id.uuidString })
        XCTAssertEqual(afterDisconnect.status, "disconnected")

        await model.shutdown()
    }
}

private final class MockSnapshotMeshIPCClient: MeshIPCClientProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var currentStatus: MeshDaemonStatus
    private var intervals: [Int]
    let submissions = AsyncStream<Int>.makeStream()
    private var storedReports: [MeshSnapshotReportRequest] = []

    init(statusToReturn: MeshDaemonStatus, scriptedIntervals: [Int]) {
        self.currentStatus = statusToReturn
        self.intervals = scriptedIntervals
    }

    var reports: [MeshSnapshotReportRequest] { lock.withLock { storedReports } }
    func renegotiateControl(timeout: TimeInterval) async throws {}
    func readiness(timeout: TimeInterval) async throws -> MeshDaemonReadiness {
        MeshDaemonReadiness(status: lock.withLock { currentStatus }, instanceID: "snapshot-stub-instance")
    }
    func restart(confirmedSessions: [String], timeout: TimeInterval) async throws { throw MeshIPCError.daemonUnavailable }
    func restart(confirmedSessions: [String], verifyingPeer: @escaping @Sendable (Int32) -> Bool, timeout: TimeInterval) async throws {
        throw MeshIPCError.daemonUnavailable
    }
    func status(timeout: TimeInterval) async throws -> MeshDaemonStatus { lock.withLock { currentStatus } }
    func login(serverURL: String, username: String, password: String, deviceName: String, timeout: TimeInterval) async throws -> MeshDaemonStatus {
        lock.withLock { currentStatus.loggedIn = true; currentStatus.serverUrl = serverURL; return currentStatus }
    }
    func register(serverURL: String, username: String, password: String, deviceName: String, timeout: TimeInterval) async throws -> MeshDaemonStatus {
        try await login(serverURL: serverURL, username: username, password: password, deviceName: deviceName, timeout: timeout)
    }
    func logout(timeout: TimeInterval) async throws -> MeshDaemonStatus {
        lock.withLock { currentStatus.loggedIn = false; return currentStatus }
    }
    func updateSelfPolicy(_ policy: MeshNodeSelfPolicy, timeout: TimeInterval) async throws -> MeshDaemonStatus {
        lock.withLock { currentStatus.selfPolicy = policy; return currentStatus }
    }
    func createShare(_ createRequest: MeshCreateShareRequest, timeout: TimeInterval) async throws -> MeshShareCodeInfo {
        MeshShareCodeInfo(id: "s1", code: "AT-TEST-0001", shareUrl: "airtty://share/AT-TEST-0001", nodeId: createRequest.nodeId)
    }
    func revokeShare(shareID: String, timeout: TimeInterval) async throws {}
    func revokeGrant(grantID: String, timeout: TimeInterval) async throws {}
    func redeemShare(serverURL: String, code: String, timeout: TimeInterval) async throws -> MeshShareGrantInfo {
        MeshShareGrantInfo(id: "g1", code: code, nodeId: "node-shared")
    }
    func pingPeer(nodeID: String, timeout: TimeInterval) async throws -> MeshPeerRuntimeStatus {
        MeshPeerRuntimeStatus(node: MeshNodeInfo(id: nodeID, name: "Peer", online: true), route: AirTTYRoute(kind: .meshDirect, engine: .netd, rttMs: 5, peerService: .peer, observedAt: .now))
    }
    func refreshPeers(timeout: TimeInterval) async throws -> MeshDaemonStatus { lock.withLock { currentStatus } }
    func reportSnapshots(_ request: MeshSnapshotReportRequest, timeout: TimeInterval) async throws -> MeshSnapshotReportResponse {
        let (next, count) = lock.withLock {
            storedReports.append(request)
            return (intervals.isEmpty ? 15 : intervals.removeFirst(), storedReports.count)
        }
        submissions.continuation.yield(count)
        return MeshSnapshotReportResponse(ok: true, nextIntervalSeconds: next)
    }
    func createWatchToken(timeout: TimeInterval) async throws -> MeshWatchTokenResponse {
        MeshWatchTokenResponse(token: "smw_fedcba9876543210fedcba9876543210fedcba9876543210", createdAt: "2026-11-18T15:55:57Z")
    }
}
