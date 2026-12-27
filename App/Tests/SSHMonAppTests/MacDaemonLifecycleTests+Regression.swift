import SSHMonShared
import Darwin
import Foundation
import SSHMonTestSupport
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

extension MacDaemonLifecycleTests {
    final class SequencedUpgradeIPCClient: MeshIPCClientProtocol, MeshIPCPeerVerifying, @unchecked Sendable {
        private let lock = NSLock()
        private var queuedStatuses: [MeshDaemonStatus]
        private var fallbackStatus: MeshDaemonStatus
        private var statusFailures: [any Error] = []
        private var statusTimeouts: [TimeInterval] = []
        private var defaultInstanceID: String
        private let statusOverride: (@Sendable () async throws -> MeshDaemonStatus)?
        private let readinessOverride: (@Sendable () async throws -> MeshDaemonReadiness)?
        private var peerPIDProvider: (@Sendable () -> Int32?)?
        var shutdownOverride: (@Sendable () async -> Void)?
        private(set) var shutdownCalls = 0
        private(set) var maxConcurrentShutdowns = 0
        private var activeShutdowns = 0

        init(
            statuses: [MeshDaemonStatus],
            instanceID: String = "seq-instance-1",
            statusOverride: (@Sendable () async throws -> MeshDaemonStatus)? = nil,
            readinessOverride: (@Sendable () async throws -> MeshDaemonReadiness)? = nil
        ) {
            self.queuedStatuses = statuses
            self.fallbackStatus = statuses.last ?? MeshDaemonStatus()
            self.defaultInstanceID = instanceID
            self.statusOverride = statusOverride
            self.readinessOverride = readinessOverride
        }

        convenience init(readinessOverride: @escaping @Sendable () async throws -> MeshDaemonReadiness) {
            self.init(statuses: [], readinessOverride: readinessOverride)
        }

        func failNextStatus(with error: any Error) {
            lock.withLock { statusFailures.append(error) }
        }

        func setInstanceID(_ id: String) {
            lock.withLock { defaultInstanceID = id }
        }

        func setPeerPIDProvider(_ provider: (@Sendable () -> Int32?)?) {
            lock.withLock { peerPIDProvider = provider }
        }

        func setFallback(_ next: MeshDaemonStatus) {
            lock.withLock {
                queuedStatuses.removeAll()
                fallbackStatus = next
            }
        }

        func readiness(timeout: TimeInterval) async throws -> MeshDaemonReadiness {
            if let readinessOverride {
                lock.withLock { statusTimeouts.append(timeout) }
                return try await readinessOverride()
            }
            if let statusOverride {
                lock.withLock { statusTimeouts.append(timeout) }
                let st = try await statusOverride()
                let id = lock.withLock { st.pid > 0 ? "seq-\(st.pid)" : defaultInstanceID }
                return MeshDaemonReadiness(status: st, instanceID: id)
            }
            return try lock.withLock {
                statusTimeouts.append(timeout)
                if !statusFailures.isEmpty { throw statusFailures.removeFirst() }
                let next: MeshDaemonStatus
                if !queuedStatuses.isEmpty {
                    next = queuedStatuses.removeFirst()
                    fallbackStatus = next
                } else {
                    next = fallbackStatus
                }
                let id = next.pid > 0 ? "seq-\(next.pid)" : defaultInstanceID
                return MeshDaemonReadiness(status: next, instanceID: id)
            }
        }

        func status(timeout: TimeInterval) async throws -> MeshDaemonStatus {
            if let readinessOverride {
                lock.withLock { statusTimeouts.append(timeout) }
                return try await readinessOverride().status
            }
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

        func verifyIncompatiblePeer(pid: Int32, timeout: TimeInterval) async throws -> Bool {
            let (provider, error) = lock.withLock { (peerPIDProvider, renegotiationError) }
            if let provider, provider() != pid { throw MeshIPCFailure.peerRejected }
            guard let failure = error as? AirTTYConnError else { throw error }
            return failure.code == .upgradeRequired && failure.upgrade?.target == .localNetd
        }

        func renegotiateControl(timeout: TimeInterval) async throws {
            throw lock.withLock {
                renegotiations += 1
                return renegotiationError
            }
        }

        private var restartRequests: [[String]] = []
        private var peerVerifiedRestartRequests: [[String]] = []
        private var peerRejectedRestartCount = 0
        private var restartOutcome: (@Sendable ([String]) throws -> Void)?
        /// The `confirmedSessions` of every `restart`.
        var restarts: [[String]] { lock.withLock { restartRequests } }
        var peerVerifiedRestarts: [[String]] { lock.withLock { peerVerifiedRestartRequests } }
        var peerRejectedRestarts: Int { lock.withLock { peerRejectedRestartCount } }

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

        func restart(
            confirmedSessions: [String],
            verifyingPeer: @escaping @Sendable (Int32) -> Bool,
            timeout: TimeInterval
        ) async throws {
            let (provider, fallbackPID, outcome) = lock.withLock {
                () -> ((@Sendable () -> Int32?)?, Int32?, (@Sendable ([String]) throws -> Void)?) in
                let pid: Int32? = fallbackStatus.pid > 0 ? Int32(fallbackStatus.pid) : nil
                return (peerPIDProvider, pid, restartOutcome)
            }
            if let provider {
                guard let pid = provider(), verifyingPeer(pid) else {
                    lock.withLock { peerRejectedRestartCount += 1 }
                    throw MeshIPCError.peerUIDMismatch
                }
            } else if let fallbackPID, !verifyingPeer(fallbackPID) {
                lock.withLock { peerRejectedRestartCount += 1 }
                throw MeshIPCError.peerUIDMismatch
            }
            lock.withLock {
                restartRequests.append(confirmedSessions)
                peerVerifiedRestartRequests.append(confirmedSessions)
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
        let ipc = SequencedUpgradeIPCClient(statuses: (1...5).map {
            MeshDaemonStatus(running: true, pid: $0)
        })
        let defaults = AirTTYPreferences()
        let controller = MeshDaemonController(isDemo: false, autoLaunchDaemon: false, dataRoot: AirTTYDataRoot.process.paths, ipcClient: ipc, defaults: defaults)
        addTeardownBlock { @MainActor in await controller.shutdown() }
        let (states, continuation) = AsyncStream<ConnectionEventState>.makeStream()
        controller.startObservingDaemonLink { states }

        let first = AirTTYDaemonLink.up(epoch: "first")
        let second = AirTTYDaemonLink.up(epoch: "second")
        func sendRepeated(_ link: AirTTYDaemonLink, revision: UInt64? = nil) {
            let state = ConnectionEventState(link: link, daemonStatusRevision: revision)
            continuation.yield(state)
            continuation.yield(state)
        }
        // The up edge cancels the delayed down probe. Only up and revisions read status.
        sendRepeated(.down)
        sendRepeated(first)
        try await waitForAirTTYTerminalState("first link-up status") { controller.status.pid == 1 }
        sendRepeated(first, revision: 2)
        try await waitForAirTTYTerminalState("first revision status") { controller.status.pid == 2 }
        sendRepeated(.down, revision: 2)
        sendRepeated(first, revision: 2)
        try await waitForAirTTYTerminalState("same-epoch reconnect status") { controller.status.pid == 3 }
        sendRepeated(second, revision: 1)
        try await waitForAirTTYTerminalState("new-epoch link-up status") { controller.status.pid == 4 }
        sendRepeated(second, revision: 2)
        continuation.finish()
        try await waitForAirTTYTerminalState("new-epoch revision status") { controller.status.pid == 5 }

        XCTAssertEqual(ipc.recordedStatusTimeouts.count, 5)
        XCTAssertTrue(ipc.recordedStatusTimeouts.allSatisfy { $0 > 0 && $0 <= 3.0 })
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
        let defaults = AirTTYPreferences()
        let pauses = AirTTYRecoveryPauses()
        let pauseEvents = pauses.pauseEvents()
        let controller = MeshDaemonController(
            isDemo: false,
            dataRoot: AirTTYDataRoot.process.paths,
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

        continuation.yield(ConnectionEventState(link: .up(epoch: "initial")))
        try await waitForAirTTYTerminalState("initial daemon status") { controller.status.pid == running.pid }
        // The down's probe fails, so the missing netd is launched.
        ipc.failNextStatus(with: MeshIPCError.daemonUnavailable)
        continuation.yield(ConnectionEventState(link: .down))
        try await waitForAirTTYTerminalState("daemon ensure failure banner") { controller.daemonLifecycleFeedback?.isError == true }
        let missingBinary = cleanLabel(POSIXError(.ENOENT).localizedDescription)
        XCTAssertEqual(controller.daemonLifecycleFeedback?.message, "无法启动本地组网守护进程：\(missingBinary)")
        XCTAssertEqual(controller.daemonLifecycleFeedback?.kind, .daemonError)
        XCTAssertEqual(controller.status, running)
        let firstPause = try await nextAirTTYTestEvent(pauseEvents, "one recovery waits")
        XCTAssertEqual(firstPause, .seconds(1))

        continuation.yield(ConnectionEventState(link: .up(epoch: "restarted")))
        try await waitForAirTTYTerminalState("successful restart status refresh") {
            controller.status == restarted && controller.daemonLifecycleFeedback == nil
        }
        // A missing executable is an installation error and must not trigger another launch.
        continuation.finish()

        XCTAssertEqual(pauses.pauses, [.seconds(1)])
        XCTAssertEqual(ipc.recordedStatusTimeouts.count, 3)
        XCTAssertNil(controller.daemonLifecycleFeedback)
        XCTAssertTrue(controller.operationBannerMessage.isEmpty)
    }
    #endif

    @MainActor
    func testDaemonLinkPreservesAnOperationErrorAcrossEpochs() async throws {
        let ipc = SequencedUpgradeIPCClient(statuses: (1...2).map {
            MeshDaemonStatus(running: true, pid: $0)
        })
        let defaults = AirTTYPreferences()
        let controller = MeshDaemonController(isDemo: false, autoLaunchDaemon: false, dataRoot: AirTTYDataRoot.process.paths, ipcClient: ipc, defaults: defaults)
        addTeardownBlock { @MainActor in await controller.shutdown() }
        let message = MeshIPCError.daemonUnavailable.localizedDescription
        controller.setOperationBanner(message, isError: true)
        let (states, continuation) = AsyncStream<ConnectionEventState>.makeStream()
        controller.startObservingDaemonLink { states }

        continuation.yield(ConnectionEventState(link: .up(epoch: "initial")))
        try await waitForAirTTYTerminalState("initial daemon status") { controller.status.pid == 1 }
        continuation.yield(ConnectionEventState(link: .down))
        continuation.yield(ConnectionEventState(link: .up(epoch: "restarted")))
        continuation.finish()
        try await waitForAirTTYTerminalState("restarted daemon status") { controller.status.pid == 2 }

        XCTAssertEqual(ipc.recordedStatusTimeouts.count, 2)
        XCTAssertEqual(controller.operationBannerMessage, message)
        XCTAssertTrue(controller.operationBannerIsError)
        XCTAssertNil(controller.daemonLifecycleFeedback)
    }

    @MainActor
    func testDaemonLinkObservationStopsBeforeShutdownCanTriggerANewEnsure() async throws {
        let ipc = SequencedUpgradeIPCClient(statuses: [MeshDaemonStatus(running: true)])
        let defaults = AirTTYPreferences()
        let controller = MeshDaemonController(isDemo: false, autoLaunchDaemon: false, dataRoot: AirTTYDataRoot.process.paths, ipcClient: ipc, defaults: defaults)
        addTeardownBlock { @MainActor in await controller.shutdown() }
        let (states, continuation) = AsyncStream<ConnectionEventState>.makeStream()
        let (subscriptions, subscribed) = AsyncStream<Void>.makeStream()
        controller.startObservingDaemonLink {
            subscribed.yield(())
            subscribed.finish()
            return states
        }
        var subscriptionsIterator = subscriptions.makeAsyncIterator()
        _ = await subscriptionsIterator.next()

        await controller.shutdown()
        continuation.yield(ConnectionEventState(link: .down))
        continuation.finish()

        XCTAssertTrue(controller.isShuttingDown)
        XCTAssertTrue(ipc.recordedStatusTimeouts.isEmpty)
    }
}
