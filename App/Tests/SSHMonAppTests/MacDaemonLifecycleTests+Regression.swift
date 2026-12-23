import Darwin
import Foundation
import SSHMonTestSupport
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

extension MacDaemonLifecycleTests {
    final class SequencedUpgradeIPCClient: MeshIPCClientProtocol, @unchecked Sendable {
        private let lock = NSLock()
        private var queuedStatuses: [MeshDaemonStatus]
        private var fallbackStatus: MeshDaemonStatus
        private var statusFailures: [MeshIPCError] = []
        private var statusTimeouts: [TimeInterval] = []
        private let statusOverride: (@Sendable () async throws -> MeshDaemonStatus)?
        var shutdownOverride: (@Sendable () async -> Void)?
        private(set) var shutdownCalls = 0
        private(set) var maxConcurrentShutdowns = 0
        private var activeShutdowns = 0

        init(
            statuses: [MeshDaemonStatus],
            statusOverride: (@Sendable () async throws -> MeshDaemonStatus)? = nil
        ) {
            self.queuedStatuses = statuses
            self.fallbackStatus = statuses.last ?? MeshDaemonStatus()
            self.statusOverride = statusOverride
        }

        func failNextStatus(with error: MeshIPCError) {
            lock.withLock { statusFailures.append(error) }
        }

        func setFallback(_ next: MeshDaemonStatus) {
            lock.withLock {
                queuedStatuses.removeAll()
                fallbackStatus = next
            }
        }

        func status(timeout: TimeInterval) async throws -> MeshDaemonStatus {
            if let statusOverride {
                lock.withLock { statusTimeouts.append(timeout) }
                return try await statusOverride()
            }
            return try lock.withLock {
                statusTimeouts.append(timeout)
                if !statusFailures.isEmpty { throw statusFailures.removeFirst() }
                if !queuedStatuses.isEmpty {
                    let next = queuedStatuses.removeFirst()
                    fallbackStatus = next
                    return next
                }
                return fallbackStatus
            }
        }

        var recordedStatusTimeouts: [TimeInterval] { lock.withLock { statusTimeouts } }

        private var renegotiations = 0
        private var renegotiationError: any Error = MeshIPCError.daemonUnavailable
        var renegotiateCalls: Int { lock.withLock { renegotiations } }

        /// What the new hello of `renegotiateControl` meets; by default no netd.
        func failRenegotiation(with error: any Error) {
            lock.withLock { renegotiationError = error }
        }

        func renegotiateControl(timeout: TimeInterval) async throws {
            throw lock.withLock {
                renegotiations += 1
                return renegotiationError
            }
        }

        private var restartRequests: [[String]] = []
        private var restartOutcome: (@Sendable ([String]) throws -> Void)?
        /// The `confirmedSessions` of every `restart`.
        var restarts: [[String]] { lock.withLock { restartRequests } }

        /// What netd does with a confirmed restart; by default no netd answers.
        func answerRestart(_ outcome: @escaping @Sendable ([String]) throws -> Void) {
            lock.withLock { restartOutcome = outcome }
        }

        func restart(confirmedSessions: [String], timeout: TimeInterval) async throws {
            let outcome = lock.withLock {
                restartRequests.append(confirmedSessions)
                return restartOutcome
            }
            guard let outcome else { throw MeshIPCError.daemonUnavailable }
            try outcome(confirmedSessions)
        }

        func shutdown(timeout: TimeInterval) async throws {
            lock.withLock {
                shutdownCalls += 1
                activeShutdowns += 1
                if activeShutdowns > maxConcurrentShutdowns {
                    maxConcurrentShutdowns = activeShutdowns
                }
            }
            if let shutdownOverride { await shutdownOverride() }
            lock.withLock {
                activeShutdowns -= 1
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
            MeshPeerRuntimeStatus(node: MeshNodeInfo(id: nodeID, name: "Peer", online: true), route: AirTTYRoute(kind: .meshDirect, engine: .netd, rttMs: 5, peerService: .peer, observedAt: .now))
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
    func testDaemonRefreshesOncePerLinkUpAndStatusRevision() async throws {
        let ipc = SequencedUpgradeIPCClient(statuses: (1...7).map {
            MeshDaemonStatus(running: true, pid: $0)
        })
        let suiteName = "com.airtty.tests.daemon-link.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let controller = MeshDaemonController(isDemo: false, autoLaunchDaemon: false, ipcClient: ipc, defaults: defaults)
        addTeardownBlock { @MainActor in await controller.shutdown() }
        let (states, continuation) = AsyncStream<ConnectionEventState>.makeStream()
        controller.startObservingDaemonLink { states }
        let observer = try XCTUnwrap(controller.daemonLinkTask)

        let first = AirTTYDaemonLink.up(epoch: "first")
        let second = AirTTYDaemonLink.up(epoch: "second")
        func sendRepeated(_ link: AirTTYDaemonLink, revision: UInt64? = nil) {
            let state = ConnectionEventState(link: link, daemonStatusRevision: revision)
            continuation.yield(state)
            continuation.yield(state)
        }
        sendRepeated(.down)
        sendRepeated(first)
        try await waitForAirTTYTerminalState("first link-up status") { controller.status.pid == 2 }
        sendRepeated(first, revision: 2)
        try await waitForAirTTYTerminalState("first revision status") { controller.status.pid == 3 }
        sendRepeated(.down, revision: 2)
        sendRepeated(first, revision: 2)
        try await waitForAirTTYTerminalState("same-epoch reconnect status") { controller.status.pid == 5 }
        sendRepeated(second, revision: 1)
        try await waitForAirTTYTerminalState("new-epoch link-up status") { controller.status.pid == 6 }
        sendRepeated(second, revision: 2)
        continuation.finish()
        await observer.value
        try await waitForAirTTYTerminalState("new-epoch revision status") { controller.status.pid == 7 }

        // 1.2 seconds identifies an ensure probe, and 3 seconds identifies a status refresh.
        XCTAssertEqual(ipc.recordedStatusTimeouts, [1.2, 3, 3, 1.2, 3, 3, 3])
        XCTAssertNil(controller.daemonLinkTask)
    }

    #if !SSHMON_MAS
    @MainActor
    func testDaemonLinkReportsEnsureFailureThenRecoversOnLinkUp() async throws {
        let running = MeshDaemonStatus(running: true, pid: 101)
        let restarted = MeshDaemonStatus(running: true, pid: 102)
        let ipc = SequencedUpgradeIPCClient(statuses: [running, restarted])
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("at-missing-\(UUID().uuidString.prefix(8))", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: tempDir) }
        let missingNetd = tempDir.appendingPathComponent("sshmon-netd")
        let suiteName = "com.airtty.tests.daemon-link-ensure-failure.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let pauses = AirTTYRecoveryPauses(holding: true)
        let controller = MeshDaemonController(
            isDemo: false,
            customSocketPath: tempDir.appendingPathComponent("c.sock").path,
            customStateDirectory: tempDir,
            ipcClient: ipc,
            defaults: defaults,
            netdURLProvider: { missingNetd },
            recoveryDelay: pauses.wait
        )
        addTeardownBlock { @MainActor in await controller.shutdown() }
        let (states, continuation) = AsyncStream<ConnectionEventState>.makeStream()
        controller.startObservingDaemonLink { states }
        let observer = try XCTUnwrap(controller.daemonLinkTask)

        continuation.yield(ConnectionEventState(link: .up(epoch: "initial")))
        try await waitForAirTTYTerminalState("initial daemon status") { controller.status.pid == running.pid }
        // The down's probe fails, so the missing netd is launched.
        ipc.failNextStatus(with: .daemonUnavailable)
        continuation.yield(ConnectionEventState(link: .down))
        try await waitForAirTTYTerminalState("daemon ensure failure banner") { controller.bannerIsError }
        let missingBinary = cleanLabel(POSIXError(.ENOENT).localizedDescription)
        XCTAssertEqual(controller.bannerMessage, "无法启动本地组网守护进程：\(missingBinary)")
        XCTAssertEqual(controller.bannerSource, .daemonLifecycle)
        XCTAssertEqual(controller.status, running)
        try await waitForAirTTYTerminalState("one recovery waits") { controller.daemonRecoveryTask != nil }

        continuation.yield(ConnectionEventState(link: .up(epoch: "restarted")))
        try await waitForAirTTYTerminalState("successful restart status refresh") {
            controller.status == restarted && !controller.bannerIsError
        }
        continuation.finish()
        await observer.value

        XCTAssertNil(controller.daemonRecoveryTask, "link up ended the recovery")
        XCTAssertEqual(pauses.pauses, [.seconds(1)])
        XCTAssertEqual(ipc.recordedStatusTimeouts, [3, 1.2, 3])
        XCTAssertTrue(controller.bannerMessage.isEmpty)
        XCTAssertNil(controller.bannerSource)
    }
    #endif

    @MainActor
    func testDaemonLinkPreservesAnOperationErrorAcrossEpochs() async throws {
        let ipc = SequencedUpgradeIPCClient(statuses: (1...3).map {
            MeshDaemonStatus(running: true, pid: $0)
        })
        let suiteName = "com.airtty.tests.daemon-link-operation-error.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let controller = MeshDaemonController(isDemo: false, autoLaunchDaemon: false, ipcClient: ipc, defaults: defaults)
        addTeardownBlock { @MainActor in await controller.shutdown() }
        let message = MeshIPCError.daemonUnavailable.localizedDescription
        controller.setBanner(message, isError: true, source: .operation)
        let (states, continuation) = AsyncStream<ConnectionEventState>.makeStream()
        controller.startObservingDaemonLink { states }
        let observer = try XCTUnwrap(controller.daemonLinkTask)

        continuation.yield(ConnectionEventState(link: .up(epoch: "initial")))
        try await waitForAirTTYTerminalState("initial daemon status") { controller.status.pid == 1 }
        continuation.yield(ConnectionEventState(link: .down))
        continuation.yield(ConnectionEventState(link: .up(epoch: "restarted")))
        continuation.finish()
        await observer.value
        try await waitForAirTTYTerminalState("restarted daemon status") { controller.status.pid == 3 }

        XCTAssertEqual(ipc.recordedStatusTimeouts, [3, 1.2, 3])
        XCTAssertEqual(controller.bannerMessage, message)
        XCTAssertTrue(controller.bannerIsError)
        XCTAssertEqual(controller.bannerSource, .operation)
    }

    @MainActor
    func testDaemonLinkObservationStopsBeforeShutdownCanTriggerANewEnsure() async throws {
        let ipc = SequencedUpgradeIPCClient(statuses: [MeshDaemonStatus(running: true)])
        let suiteName = "com.airtty.tests.daemon-link-shutdown.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let controller = MeshDaemonController(isDemo: false, autoLaunchDaemon: false, ipcClient: ipc, defaults: defaults)
        addTeardownBlock { @MainActor in await controller.shutdown() }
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

        await controller.shutdown()
        continuation.yield(ConnectionEventState(link: .down))
        continuation.finish()
        await observer.value

        XCTAssertTrue(controller.isShuttingDown)
        XCTAssertNil(controller.daemonLinkTask)
        XCTAssertTrue(ipc.recordedStatusTimeouts.isEmpty)
    }
}
