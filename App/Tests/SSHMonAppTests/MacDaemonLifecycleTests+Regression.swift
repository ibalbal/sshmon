import Foundation
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

extension MacDaemonLifecycleTests {
    private final class SequencedUpgradeIPCClient: MeshIPCClientProtocol, @unchecked Sendable {
        private let lock = NSLock()
        private var queuedStatuses: [MeshDaemonStatus]
        private var fallbackStatus: MeshDaemonStatus
        private var statusTimeouts: [TimeInterval] = []
        var shutdownDelay: Duration = .zero
        private(set) var shutdownCalls = 0
        private(set) var maxConcurrentShutdowns = 0
        private var activeShutdowns = 0

        init(statuses: [MeshDaemonStatus]) {
            self.queuedStatuses = statuses
            self.fallbackStatus = statuses.last ?? MeshDaemonStatus()
        }

        func setFallback(_ next: MeshDaemonStatus) {
            lock.withLock {
                queuedStatuses.removeAll()
                fallbackStatus = next
            }
        }

        func status(timeout: TimeInterval) async throws -> MeshDaemonStatus {
            lock.withLock {
                statusTimeouts.append(timeout)
                if !queuedStatuses.isEmpty {
                    let next = queuedStatuses.removeFirst()
                    fallbackStatus = next
                    return next
                }
                return fallbackStatus
            }
        }

        var recordedStatusTimeouts: [TimeInterval] { lock.withLock { statusTimeouts } }

        func shutdown(timeout: TimeInterval) async throws {
            let delay = lock.withLock { () -> Duration in
                shutdownCalls += 1
                activeShutdowns += 1
                if activeShutdowns > maxConcurrentShutdowns {
                    maxConcurrentShutdowns = activeShutdowns
                }
                return shutdownDelay
            }
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            lock.withLock {
                activeShutdowns -= 1
                fallbackStatus.version = MeshDaemonStatus.minimumRequiredDaemonVersion
                fallbackStatus.activePTYCount = 0
            }
        }

        func login(serverURL: String, username: String, password: String, deviceName: String, timeout: TimeInterval) async throws -> MeshDaemonStatus { fallbackStatus }
        func register(serverURL: String, username: String, password: String, deviceName: String, timeout: TimeInterval) async throws -> MeshDaemonStatus { fallbackStatus }
        func logout(timeout: TimeInterval) async throws -> MeshDaemonStatus { fallbackStatus }
        func updateSelfPolicy(_ policy: MeshNodeSelfPolicy, timeout: TimeInterval) async throws -> MeshDaemonStatus { fallbackStatus }
        func createShare(_ createRequest: MeshCreateShareRequest, timeout: TimeInterval) async throws -> MeshShareCodeInfo {
            MeshShareCodeInfo(id: "s", code: "AT-0000-0000", shareUrl: "airtty://share/AT-0000-0000", nodeId: createRequest.nodeId)
        }
        func revokeShare(shareID: String, timeout: TimeInterval) async throws {}
        func revokeGrant(grantID: String, timeout: TimeInterval) async throws {}
        func redeemShare(serverURL: String, code: String, timeout: TimeInterval) async throws -> MeshShareGrantInfo {
            MeshShareGrantInfo(id: "g", code: code, nodeId: "node-g")
        }
        func pingPeer(nodeID: String, timeout: TimeInterval) async throws -> MeshPeerRuntimeStatus {
            MeshPeerRuntimeStatus(node: MeshNodeInfo(id: nodeID, name: "Peer", online: true), linkType: .direct, rttMillis: 5)
        }
        func refreshPeers(timeout: TimeInterval) async throws -> MeshDaemonStatus { fallbackStatus }
        func reportSnapshots(_ request: MeshSnapshotReportRequest, timeout: TimeInterval) async throws -> MeshSnapshotReportResponse {
            MeshSnapshotReportResponse(ok: true, nextIntervalSeconds: 15)
        }
        func createWatchToken(timeout: TimeInterval) async throws -> MeshWatchTokenResponse {
            MeshWatchTokenResponse(token: "smw_0000", createdAt: "2026-12-07T00:00:00Z")
        }
    }

    @MainActor
    func testDaemonLinkEnsuresOncePerTransitionToDown() async throws {
        let ipc = SequencedUpgradeIPCClient(statuses: [MeshDaemonStatus(running: true)])
        let suiteName = "com.airtty.tests.daemon-link.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let controller = MeshDaemonController(isDemo: false, autoLaunchDaemon: false, ipcClient: ipc, defaults: defaults)
        defer { controller.shutdown() }
        let (states, continuation) = AsyncStream<ConnectionEventState>.makeStream()
        controller.startObservingDaemonLink { states }
        let observer = try XCTUnwrap(controller.daemonLinkTask)

        continuation.yield(ConnectionEventState())
        continuation.yield(ConnectionEventState(link: .down))
        continuation.yield(ConnectionEventState(link: .up(epoch: "first")))
        continuation.yield(ConnectionEventState(link: .up(epoch: "first")))
        continuation.yield(ConnectionEventState(link: .down))
        continuation.yield(ConnectionEventState(link: .down))
        continuation.finish()
        await observer.value

        // Ensure probes are 1.2 seconds. The one-time startup status refresh is 3 seconds.
        XCTAssertEqual(ipc.recordedStatusTimeouts, [1.2, 3, 1.2])
        XCTAssertNil(controller.daemonLinkTask)
    }

    @MainActor
    func testDaemonLinkObservationStopsBeforeShutdownCanTriggerANewEnsure() async throws {
        let ipc = SequencedUpgradeIPCClient(statuses: [MeshDaemonStatus(running: true)])
        let suiteName = "com.airtty.tests.daemon-link-shutdown.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let controller = MeshDaemonController(isDemo: false, autoLaunchDaemon: false, ipcClient: ipc, defaults: defaults)
        defer { controller.shutdown() }
        let (states, continuation) = AsyncStream<ConnectionEventState>.makeStream()
        let (subscriptions, subscribed) = AsyncStream<Void>.makeStream()
        controller.startObservingDaemonLink {
            subscribed.yield(())
            subscribed.finish()
            return states
        }
        let observer = try XCTUnwrap(controller.daemonLinkTask)
        var subscriptionsIterator = subscriptions.makeAsyncIterator()
        _ = await subscriptionsIterator.next()

        controller.shutdown()
        continuation.yield(ConnectionEventState(link: .down))
        continuation.finish()
        await observer.value

        XCTAssertTrue(controller.isShuttingDown)
        XCTAssertNil(controller.daemonLinkTask)
        XCTAssertTrue(ipc.recordedStatusTimeouts.isEmpty)
    }

    @MainActor
    func testConcurrentRestartNowAndEnsureDaemonAreSerializedWithoutDoubleShutdown() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("at-serial-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fakeBinary = tempDir.appendingPathComponent("sshmon-netd")
        try Data("#!/bin/sh\n".utf8).write(to: fakeBinary)

        let ipc = SequencedUpgradeIPCClient(statuses: [
            MeshDaemonStatus(running: true, version: "0.7.0", pid: 88881, activePTYCount: 2)
        ])
        ipc.shutdownDelay = .milliseconds(120)

        let suiteName = "com.airtty.tests.serial.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let controller = MeshDaemonController(
            isDemo: false,
            autoLaunchDaemon: true,
            customSocketPath: tempDir.appendingPathComponent("c.sock").path,
            customStateDirectory: tempDir.appendingPathComponent("mesh", isDirectory: true),
            ipcClient: ipc,
            defaults: defaults,
            netdURLProvider: { fakeBinary },
            allowUpgradeCheckWithInjectedClient: true
        )
        defer { controller.shutdown() }

        _ = await controller.ensureDaemonRunningIfNeeded(silent: true)
        XCTAssertEqual(controller.pendingDaemonUpgrade?.activePTYCount, 2)

        async let firstRestart = controller.handlePendingDaemonUpgrade(.restartNow)
        async let secondRestart = controller.handlePendingDaemonUpgrade(.restartNow)
        async let concurrentEnsure = controller.ensureDaemonRunningIfNeeded(silent: true)

        let results = await [firstRestart, secondRestart, concurrentEnsure]
        XCTAssertEqual(results, [true, true, true])
        XCTAssertEqual(ipc.shutdownCalls, 1, "Duplicate restartNow + concurrent ensure must coalesce to 1 upgrade restart")
        XCTAssertEqual(ipc.maxConcurrentShutdowns, 1)
        XCTAssertNil(controller.pendingDaemonUpgrade)
    }

    @MainActor
    func testDeferredUpgradeAbortsWhenFreshStatusShowsActivePTY() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("at-recheck-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fakeBinary = tempDir.appendingPathComponent("sshmon-netd")
        try Data("#!/bin/sh\n".utf8).write(to: fakeBinary)

        // 1st status: 2 PTYs (records pending); 2nd status (poll): stale 0 PTYs; 3rd status (fresh pre-stop check): 1 PTY!
        let ipc = SequencedUpgradeIPCClient(statuses: [
            MeshDaemonStatus(running: true, version: "0.7.0", pid: 88882, activePTYCount: 2),
            MeshDaemonStatus(running: true, version: "0.7.0", pid: 88882, activePTYCount: 0),
            MeshDaemonStatus(running: true, version: "0.7.0", pid: 88882, activePTYCount: 1)
        ])

        let suiteName = "com.airtty.tests.recheck.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let controller = MeshDaemonController(
            isDemo: false,
            autoLaunchDaemon: true,
            customSocketPath: tempDir.appendingPathComponent("c.sock").path,
            customStateDirectory: tempDir.appendingPathComponent("mesh", isDirectory: true),
            ipcClient: ipc,
            defaults: defaults,
            netdURLProvider: { fakeBinary },
            allowUpgradeCheckWithInjectedClient: true
        )
        defer { controller.shutdown() }

        _ = await controller.ensureDaemonRunningIfNeeded(silent: true)
        await controller.handlePendingDaemonUpgrade(.deferUntilIdle)
        await controller.refreshStatusSilently()

        for _ in 0..<25 {
            if !controller.isPerformingDeferredUpgrade && controller.pendingDaemonUpgrade?.activePTYCount == 1 {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(ipc.shutdownCalls, 0, "Deferred upgrade must abort when fresh status shows activePTYCount > 0")
        XCTAssertEqual(controller.pendingDaemonUpgrade?.activePTYCount, 1)
        XCTAssertEqual(controller.pendingDaemonUpgrade?.deferredUntilIdle, true)
    }

    @MainActor
    func testBridgeUpgradePendingSurvivesRoutineEnsureAndUpdatesZeroCountWhenNotDeferred() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("at-bridge-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fakeBinary = tempDir.appendingPathComponent("sshmon-netd")
        try Data("#!/bin/sh\nv1\n".utf8).write(to: fakeBinary)

        let ipc = SequencedUpgradeIPCClient(statuses: [
            MeshDaemonStatus(running: true, version: MeshDaemonStatus.minimumRequiredDaemonVersion, pid: 88883, activePTYCount: 2)
        ])

        let suiteName = "com.airtty.tests.bridge.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let controller = MeshDaemonController(
            isDemo: false,
            autoLaunchDaemon: true,
            customSocketPath: tempDir.appendingPathComponent("c.sock").path,
            customStateDirectory: tempDir.appendingPathComponent("mesh", isDirectory: true),
            ipcClient: ipc,
            defaults: defaults,
            netdURLProvider: { fakeBinary },
            allowUpgradeCheckWithInjectedClient: true
        )
        defer { controller.shutdown() }

        let restarted = await controller.restartDaemonForBridgeUpgrade()
        XCTAssertFalse(restarted)
        XCTAssertEqual(controller.pendingDaemonUpgrade?.reason, .bridgeUpgradeRequested)

        // Routine ensure while same PID still has active PTYs must NOT wipe pendingDaemonUpgrade.
        let ensured = await controller.ensureDaemonRunningIfNeeded(silent: true)
        XCTAssertTrue(ensured)
        XCTAssertEqual(controller.pendingDaemonUpgrade?.reason, .bridgeUpgradeRequested)
        XCTAssertEqual(controller.pendingDaemonUpgrade?.activePTYCount, 2)

        // When NOT deferred and activePTYCount drops to 0 on poll, displayed count updates to 0 (no stale 2).
        ipc.setFallback(MeshDaemonStatus(running: true, version: MeshDaemonStatus.minimumRequiredDaemonVersion, pid: 88883, activePTYCount: 0))
        await controller.refreshStatusSilently()
        XCTAssertEqual(controller.pendingDaemonUpgrade?.activePTYCount, 0)
        XCTAssertEqual(ipc.shutdownCalls, 0)

        // Cached SHA-256 hits identically on unchanged file and invalidates when content/size changes.
        let hash1 = await MeshDaemonController.cachedBinarySHA256(at: fakeBinary)
        let hash2 = await MeshDaemonController.cachedBinarySHA256(at: fakeBinary)
        XCTAssertNotNil(hash1)
        XCTAssertEqual(hash1, hash2)
        try Data("#!/bin/sh\nversion-two-updated\n".utf8).write(to: fakeBinary)
        let hash3 = await MeshDaemonController.cachedBinarySHA256(at: fakeBinary)
        XCTAssertNotEqual(hash1, hash3)

        // LaunchAgent detection avoids SIGKILL escalation on LaunchAgent-managed daemons.
        controller.launchAgentController.recordLaunchMode(.launchAgent)
        XCTAssertTrue(controller.isDaemonManagedByLaunchAgent(matchingHandle: nil))
        controller.launchAgentController.recordLaunchMode(.detachedSetsid)
        XCTAssertFalse(controller.isDaemonManagedByLaunchAgent(matchingHandle: nil))
    }
}
