#if !SSHMON_MAS
import Darwin
import Dispatch
import Foundation
import os
import SSHMonCore
import SSHMonShared
import SSHMonSSHMac
import SSHMonTestSupport
import XCTest
@testable import SSHMonApp

/// Deterministic Direct-track regression tests for NETD-login (§7 cases 03, 04, 05, 06, 07):
/// real `AF_UNIX` Unix socket with real `MeshIPCClient` (same-inode recovery,
/// HTTP 403, schema decoding error), auth-submission handoff deferral,
/// `verifyingPeer` rejection, system self-recovery preserving live PTY,
/// confirmation refusal on missing/spawnFailed/indeterminate states, and
/// stale-instance status isolation.
final class NetdLoginRealSocketAndHandoffTests: XCTestCase {
    // MARK: - 1. Real AF_UNIX Socket + Real MeshIPCClient (Same-Inode Recovery, 403, Schema Error)

    @MainActor
    func testRealUnixSocketSameInodeRecoverySucceedsWithinBudgetAndLoginArrivesOnce() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let launchdPID = AirTTYFakeNetd.launchdStatusPID
        let agent = AirTTYMockLaunchAgentService(bundled: true, status: .enabled)
        let instanceHeaders = ["AirTTY-Instance": NetdNoticeTestFixtures.controlHelloInstanceID]
        let helloReply = NetdNoticeTestFixtures.httpReply(
            status: "200 OK",
            headers: instanceHeaders,
            body: NetdNoticeTestFixtures.validControlHelloBody
        )
        let statusReply = NetdNoticeTestFixtures.httpReply(
            status: "200 OK",
            headers: instanceHeaders,
            body: Data(#"{"running":true,"pid":\#(launchdPID)}"#.utf8)
        )
        let loginReply = NetdNoticeTestFixtures.httpReply(
            status: "200 OK",
            headers: instanceHeaders,
            body: Data(#"{"running":true,"pid":\#(launchdPID),"loggedIn":true,"user":{"id":"u1","username":"ops"}}"#.utf8)
        )

        let counts = OSAllocatedUnfairLock(initialState: (status: 0, login: 0))
        let server = try RealUnixControlSocketServer(socketPath: netd.socket.path) { method, path in
            switch "\(method) \(path)" {
            case "GET /v1/conn/hello":
                return .respond(helloReply)
            case "GET /v1/status":
                let attempt = counts.withLock { s -> Int in
                    s.status += 1
                    return s.status
                }
                // First probe stalls past its per-probe timeout; second probe on the SAME socket inode answers immediately.
                return attempt == 1 ? .stall : .respond(statusReply)
            case "POST /v1/auth/login":
                counts.withLock { $0.login += 1 }
                return .respond(loginReply)
            default:
                return .respond(NetdNoticeTestFixtures.httpReply(status: "404 Not Found", headers: instanceHeaders, body: Data()))
            }
        }
        addTeardownBlock { server.stop() }
        let inodeBefore = try XCTUnwrap(AirTTYControlSocketIdentity(path: netd.socket.path))

        let realClient = MeshIPCClient(socketPath: netd.socket.path, stateDirectory: netd.stateDirectory.path)
        let controller = netd.controller(client: realClient, launchAgent: agent, startupTimeout: .seconds(5))
        addTeardownBlock { @MainActor in await controller.shutdown() }

        let clock = ContinuousClock()
        let startedAt = clock.now
        await controller.authenticate(
            isRegister: false,
            username: "ops",
            password: "ValidPassword123",
            totpCode: "",
            deviceName: "Mac Studio",
            origin: .sidebarAccountSheet
        )
        let elapsed = startedAt.duration(to: clock.now)

        let inodeAfter = try XCTUnwrap(AirTTYControlSocketIdentity(path: netd.socket.path))
        XCTAssertEqual(inodeAfter, inodeBefore, "recovery must succeed on the same Unix socket inode without replacement")
        XCTAssertTrue(controller.status.loggedIn, controller.daemonLifecycleFeedback?.message ?? "")
        XCTAssertNil(controller.lifecycleNotice, "recovered same-inode socket must not show .unresponsive")
        XCTAssertEqual(controller.runMode, .managed)
        let finalCounts = counts.withLock { $0 }
        XCTAssertGreaterThanOrEqual(finalCounts.status, 2, "first status timed out, follow-up on same inode succeeded")
        XCTAssertEqual(finalCounts.login, 1, "login must arrive exactly once")
        XCTAssertLessThan(elapsed, .seconds(5), "same-socket recovery must complete within one startup budget")
        XCTAssertEqual(agent.kickstarts, [])
        XCTAssertEqual(try netd.launchArguments(), [])
    }

    @MainActor
    func testRealUnixSocketHTTP403AndSchemaErrorPreserveCauseWithoutUnresponsiveDegradation() async throws {
        let instanceHeaders = ["AirTTY-Instance": NetdNoticeTestFixtures.controlHelloInstanceID]
        let helloReply = NetdNoticeTestFixtures.httpReply(
            status: "200 OK",
            headers: instanceHeaders,
            body: NetdNoticeTestFixtures.validControlHelloBody
        )
        let scenarios: [(name: String, statusReply: Data, expectedSubstring: String?)] = [
            (
                name: "HTTP 403",
                statusReply: NetdNoticeTestFixtures.httpReply(
                    status: "403 Forbidden",
                    headers: instanceHeaders,
                    body: Data(#"{"error":"control access denied (403)"}"#.utf8)
                ),
                expectedSubstring: "control access denied (403)"
            ),
            (
                name: "Schema decoding error",
                statusReply: NetdNoticeTestFixtures.httpReply(
                    status: "200 OK",
                    headers: instanceHeaders,
                    body: Data(#"{"running":true,"activePTYCount":"invalid-type"}"#.utf8)
                ),
                expectedSubstring: nil
            ),
        ]

        for scenario in scenarios {
            let netd = try AirTTYFakeNetd()
            addTeardownBlock { try netd.remove() }
            let agent = AirTTYMockLaunchAgentService(bundled: true, status: .enabled)
            let loginCalls = OSAllocatedUnfairLock(initialState: 0)
            let server = try RealUnixControlSocketServer(socketPath: netd.socket.path) { method, path in
                switch "\(method) \(path)" {
                case "GET /v1/conn/hello":
                    return .respond(helloReply)
                case "GET /v1/status":
                    return .respond(scenario.statusReply)
                case "POST /v1/auth/login":
                    loginCalls.withLock { $0 += 1 }
                    return .respond(NetdNoticeTestFixtures.httpReply(status: "200 OK", headers: instanceHeaders, body: Data(#"{"running":true,"loggedIn":true}"#.utf8)))
                default:
                    return .respond(NetdNoticeTestFixtures.httpReply(status: "404 Not Found", headers: instanceHeaders, body: Data()))
                }
            }
            addTeardownBlock { server.stop() }

            let realClient = MeshIPCClient(socketPath: netd.socket.path, stateDirectory: netd.stateDirectory.path)
            let controller = netd.controller(client: realClient, launchAgent: agent, startupTimeout: .seconds(2))
            addTeardownBlock { @MainActor in await controller.shutdown() }

            await controller.authenticate(
                isRegister: false,
                username: "ops",
                password: "ValidPassword123",
                totpCode: "",
                deviceName: "Mac Studio",
                origin: .sidebarAccountSheet
            )

            XCTAssertNotEqual(controller.lifecycleNotice, .unresponsive, "\(scenario.name) must not degrade to .unresponsive")
            XCTAssertEqual(loginCalls.withLock { $0 }, 0, "\(scenario.name) must not call login")
            XCTAssertEqual(agent.kickstarts, [], "\(scenario.name) must not kickstart launchd")
            XCTAssertEqual(try netd.launchArguments(), [], "\(scenario.name) must not spawn a child")
            XCTAssertEqual(controller.daemonLifecycleFeedback?.kind, .daemonError, scenario.name)
            XCTAssertTrue(controller.daemonLifecycleFeedback?.isError == true, scenario.name)
            if let expectedSubstring = scenario.expectedSubstring {
                XCTAssertTrue(
                    controller.daemonLifecycleFeedback?.message.contains(expectedSubstring) == true,
                    "\(scenario.name): \(controller.daemonLifecycleFeedback?.message ?? "nil")"
                )
            } else if case .daemonFailure(.ipcError(.decodingFailed)) = controller.daemonLifecycleFeedback?.content {
                // Preserved structured decodingFailed error.
            } else {
                XCTFail("\(scenario.name) must preserve decodingFailed, got \(String(describing: controller.daemonLifecycleFeedback?.content))")
            }
        }
    }

    // MARK: - 2. Auth Submission Deferral & Peer-Verified Handoff (§5.2)

    @MainActor
    func testAuthenticationSubmissionDeferralDelaysIdleHandoffUntilPairedEnd() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let agent = AirTTYMockLaunchAgentService(bundled: true, status: .requiresApproval)
        let ipc = netd.client(launchdStartsNetdFor: agent)
        let controller = netd.controller(client: ipc, launchAgent: agent)
        addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }

        let initialReady = await controller.requireDaemon()
        XCTAssertTrue(initialReady, controller.daemonLifecycleFeedback?.message ?? "")
        let child = try XCTUnwrap(controller.spawnedDaemon)
        XCTAssertEqual(controller.runMode, .withApp)

        // Hold an in-flight authentication submission while approval is granted.
        controller.beginAuthenticationSubmission()
        agent.setStatus(.enabled)
        controller.applicationDidBecomeActive()
        _ = await controller.refreshStatusSilently()

        XCTAssertEqual(controller.runMode, .withApp, "idle handoff must defer while auth submission count > 0")
        XCTAssertTrue(controller.spawnedDaemon === child)
        XCTAssertTrue(child.isRunning)
        XCTAssertTrue(ipc.peerVerifiedRestarts.isEmpty, "handoff restart must not fire during auth submission")

        // Ending the submission allows idle handoff to complete cleanly.
        controller.endAuthenticationSubmission()
        controller.applicationDidBecomeActive()
        let handedOff = await controller.requireDaemon()
        XCTAssertTrue(handedOff, controller.daemonLifecycleFeedback?.message ?? "")
        try await waitForAirTTYTerminalState("launchd took over after auth submission ended", timeout: airTTYRealProcessTestHangLimit) {
            controller.runMode == .managed && controller.spawnedDaemon == nil && controller.status.pid == AirTTYFakeNetd.launchdStatusPID
        }
        XCTAssertEqual(controller.netdNotices, [])
        XCTAssertEqual(try netd.launchArguments().count, 1)
    }

    @MainActor
    func testHandoffVerifyingPeerRejectionPreservesRunningChild() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let agent = AirTTYMockLaunchAgentService(bundled: true, status: .requiresApproval)
        let ipc = netd.client(launchdStartsNetdFor: agent)
        let controller = netd.controller(client: ipc, launchAgent: agent)
        addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }

        let initialReady = await controller.requireDaemon()
        XCTAssertTrue(initialReady, controller.daemonLifecycleFeedback?.message ?? "")
        let child = try XCTUnwrap(controller.spawnedDaemon)
        XCTAssertEqual(controller.runMode, .withApp)

        // Simulate peer PID mismatch during handoff: verifyingPeer must reject the restart and keep child alive.
        ipc.setPeerPIDProvider { child.pid + 777 }
        agent.setStatus(.enabled)
        controller.applicationDidBecomeActive()
        // Join the next serialized availability round after the activation.
        let stillReady = await controller.requireDaemon()
        XCTAssertTrue(stillReady)

        XCTAssertGreaterThanOrEqual(ipc.peerRejectedRestarts, 1, "verifyingPeer mismatch must reject handoff restart")
        XCTAssertTrue(child.isRunning, "rejected handoff must preserve the live child")
        XCTAssertTrue(controller.spawnedDaemon === child)
        XCTAssertEqual(controller.runMode, .withApp, "rejected handoff must not claim managed ownership")
        XCTAssertFalse(agent.kickstarts.contains(true))
    }

    // MARK: - 3. System Self-Recovery After Fault, Confirmation Refusal & Stale Instance Isolation

    @MainActor
    func testSystemSelfRecoveryAfterFaultPreservesLivePTYWithZeroDestructiveActions() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let launchdPID = Int32(AirTTYFakeNetd.launchdStatusPID)
        let agent = AirTTYMockLaunchAgentService(
            bundled: true,
            status: .enabled,
            initialJobState: .spawnFailed(runs: 3435, lastExitCode: 78),
            autoAdvanceJobOnKickstart: false
        )
        let systemRecovered = OSAllocatedUnfairLock(initialState: false)
        let baseClient = netd.client
        let ipc = MacDaemonLifecycleTests.SequencedUpgradeIPCClient(
            readinessOverride: {
                if systemRecovered.withLock({ $0 }) {
                    return MeshDaemonReadiness(
                        status: MeshDaemonStatus(running: true, pid: Int(launchdPID), activePTYCount: 1),
                        instanceID: "launchd-\(launchdPID)"
                    )
                }
                return try await baseClient.readiness(timeout: 1)
            }
        )
        let controller = netd.controller(client: ipc, launchAgent: agent)
        addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }

        let fallbackReady = await controller.requireDaemon()
        XCTAssertTrue(fallbackReady, controller.daemonLifecycleFeedback?.message ?? "")
        XCTAssertEqual(controller.runMode, .withApp)

        // System recovers on its own and hosts a live PTY.
        agent.setJobState(.running(DaemonLaunchAgentJobIdentity(pid: launchdPID, startSeconds: 99, startMicroseconds: 0)))
        systemRecovered.withLock { $0 = true }
        controller.applicationDidBecomeActive()
        let recoveredReady = await controller.requireDaemon()

        XCTAssertTrue(recoveredReady, controller.daemonLifecycleFeedback?.message ?? "")
        XCTAssertEqual(controller.status.pid, Int(launchdPID))
        XCTAssertEqual(controller.status.activePTYCount, 1, "live PTY on self-recovered system job must be preserved")
        XCTAssertEqual(controller.runMode, .managed)
        XCTAssertFalse(agent.kickstarts.contains(true), "self-recovery must never issue destructive -k")
    }

    @MainActor
    func testRestartConfirmationRefusesDestructiveActionForMissingSpawnFailedAndIndeterminateJobs() async throws {
        let nonDestructiveStates: [(String, DaemonLaunchAgentJobState)] = [
            ("missing", .missing),
            ("spawnFailed", .spawnFailed(runs: 12, lastExitCode: 78)),
            ("indeterminate", .indeterminate),
        ]

        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let agent = AirTTYMockLaunchAgentService(bundled: true, status: .enabled)
        let ipc = ControlledAuthIPCClient()
        ipc.setStatusResult(.failure(MeshIPCError.daemonUnavailable))
        let controller = netd.controller(client: ipc, launchAgent: agent, startupTimeout: .milliseconds(150))
        addTeardownBlock { @MainActor in await controller.shutdown() }

        let initialReady = await controller.requireDaemon()
        XCTAssertFalse(initialReady)
        XCTAssertEqual(controller.lifecycleNotice, .unresponsive)

        for (label, state) in nonDestructiveStates {
            agent.setJobState(state)
            let prep = await controller.prepareRestartConfirmation(for: .unresponsive)
            if case .ready(let target) = prep {
                XCTAssertFalse(target.isDestructive, "\(label) must never authorize destructive kickstart -k")
            }
            XCTAssertFalse(agent.kickstarts.contains(true), "\(label) must issue zero -k kickstarts")
        }
    }

    @MainActor
    func testLateUpgradeCannotDisplaceNewerBusinessStatusOrStartAnotherHello() async throws {
        for target in [AirTTYUpgrade.Target.localNetd, .app] {
            let gate = NetdStatusRequestGate(maxExpectedRequests: 1)
            let ipc = ControlledAuthIPCClient(statusOverride: gate.nextStatus)
            let failure = NetdNoticeTestFixtures.upgradeRequired(target)
            ipc.setRenegotiationResult(.failure(failure))
            let controller = MeshDaemonController(
                isDemo: false, autoLaunchDaemon: false, dataRoot: AirTTYDataRoot.process.paths,
                ipcClient: ipc, defaults: .init()
            )
            let refresh = Task { await controller.refreshStatusSilently() }
            let old = try await gate.nextRequest("hold the old instance until the business response arrives")
            controller.adoptDaemon(MeshDaemonStatus(running: true, pid: 8802, activePTYCount: 1))
            old.respond(.failure(failure))
            let refreshed = await refresh.value
            XCTAssertFalse(refreshed)
            XCTAssertTrue(controller.status.running)
            XCTAssertEqual(controller.status.pid, 8802)
            XCTAssertEqual(controller.status.activePTYCount, 1)
            XCTAssertTrue(controller.netdNotices.isEmpty)
            XCTAssertEqual(ipc.renegotiateCalls, 0)
            await controller.shutdown()
        }
    }

    @MainActor
    func testLateStatusFromPreviousInstanceDoesNotOverwriteNewlyAdoptedInstance() async throws {
        let gate = NetdStatusRequestGate(maxExpectedRequests: 1)
        let callIndex = OSAllocatedUnfairLock(initialState: 0)
        let freshStatus = MeshDaemonStatus(running: true, pid: 8802, activePTYCount: 1)
        let staleStatus = MeshDaemonStatus(running: true, pid: 8801, activePTYCount: 99)

        let ipc = ControlledAuthIPCClient(
            statusOverride: {
                let n = callIndex.withLock { c -> Int in
                    c += 1
                    return c
                }
                if n == 1 { return try await gate.nextStatus() }
                return freshStatus
            },
            readinessOverride: { _ in
                let n = callIndex.withLock { c -> Int in
                    c += 1
                    return c
                }
                if n == 1 {
                    let st = try await gate.nextStatus()
                    return MeshDaemonReadiness(status: st, instanceID: "inst-A")
                }
                return MeshDaemonReadiness(status: freshStatus, instanceID: "inst-B")
            }
        )
        let scratch = URL(fileURLWithPath: "/tmp/at-stale-\(UUID().uuidString.prefix(8))", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: scratch) }
        let controller = MeshDaemonController(
            isDemo: false,
            autoLaunchDaemon: false,
            dataRoot: AirTTYDataRoot.process.paths,
            customSocketPath: scratch.appendingPathComponent("c.sock").path,
            customStateDirectory: scratch.appendingPathComponent("state", isDirectory: true),
            ipcClient: ipc,
            defaults: .init()
        )
        addTeardownBlock { @MainActor in await controller.shutdown() }

        let staleRefresh = Task { await controller.refreshStatusSilently() }
        let staleRequest = try await gate.nextRequest("held stale status read from instance A")

        let adopted = await controller.requireDaemon()
        XCTAssertTrue(adopted)
        XCTAssertEqual(controller.status.pid, 8802)
        XCTAssertEqual(controller.status.activePTYCount, 1)

        staleRequest.respond(.success(staleStatus))
        _ = try await withAirTTYTestDeadline("stale status finishes") { await staleRefresh.value }

        XCTAssertEqual(controller.status.pid, 8802, "late stale response from instance A must not overwrite instance B")
        XCTAssertEqual(controller.status.activePTYCount, 1)
    }
}

// MARK: - Real AF_UNIX Control Socket Server (Same Inode)

private final class RealUnixControlSocketServer: @unchecked Sendable {
    enum Action: Sendable {
        case respond(Data)
        case stall
    }

    private let socketPath: String
    private let listenFD: Int32
    private let queue = DispatchQueue(label: "com.airtty.tests.real-unix-control", attributes: .concurrent)
    private let state = OSAllocatedUnfairLock(initialState: (stopped: false, heldFDs: [Int32]()))
    private let handler: @Sendable (String, String) -> Action

    init(socketPath: String, handler: @escaping @Sendable (String, String) -> Action) throws {
        self.socketPath = socketPath
        self.handler = handler
        let parent = URL(fileURLWithPath: socketPath).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = try NetdNoticeTestFixtures.bindUnixSocket(at: socketPath)
        guard Darwin.listen(fd, 16) == 0 else {
            let code = errno
            _ = Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        self.listenFD = fd
        startAcceptLoop()
    }

    deinit {
        stop()
    }

    func stop() {
        let (shouldClose, held) = state.withLock { s -> (Bool, [Int32]) in
            guard !s.stopped else { return (false, []) }
            s.stopped = true
            let current = s.heldFDs
            s.heldFDs.removeAll()
            return (true, current)
        }
        guard shouldClose else { return }
        _ = Darwin.shutdown(listenFD, SHUT_RDWR)
        _ = Darwin.close(listenFD)
        for fd in held {
            _ = Darwin.shutdown(fd, SHUT_RDWR)
            _ = Darwin.close(fd)
        }
        _ = Darwin.unlink(socketPath)
    }

    private func startAcceptLoop() {
        let listenFD = self.listenFD
        queue.async { [weak self] in
            while let self, !self.state.withLock({ $0.stopped }) {
                let clientFD = Darwin.accept(listenFD, nil, nil)
                if clientFD < 0 {
                    if errno == EINTR { continue }
                    break
                }
                var yes: Int32 = 1
                _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
                self.queue.async { self.handleClient(clientFD) }
            }
        }
    }

    private func handleClient(_ clientFD: Int32) {
        var raw = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        let separator = Data("\r\n\r\n".utf8)
        var expectedTotal: Int?
        while true {
            let n = buffer.withUnsafeMutableBytes { Darwin.recv(clientFD, $0.baseAddress!, $0.count, 0) }
            if n <= 0 {
                _ = Darwin.close(clientFD)
                return
            }
            raw.append(contentsOf: buffer[0..<n])
            if expectedTotal == nil, let range = raw.range(of: separator) {
                let headerText = String(decoding: raw[..<range.lowerBound], as: UTF8.self)
                let contentLength = headerText.components(separatedBy: "\r\n")
                    .first { $0.lowercased().hasPrefix("content-length:") }
                    .flatMap { Int($0.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) } ?? 0
                expectedTotal = range.upperBound + contentLength
            }
            if let expectedTotal, raw.count >= expectedTotal { break }
        }
        guard let range = raw.range(of: separator) else {
            _ = Darwin.close(clientFD)
            return
        }
        let firstLine = String(decoding: raw[..<range.lowerBound], as: UTF8.self)
            .components(separatedBy: "\r\n").first ?? ""
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2 else {
            _ = Darwin.close(clientFD)
            return
        }
        switch handler(String(parts[0]), String(parts[1])) {
        case .stall:
            let shouldClose = state.withLock { s -> Bool in
                if s.stopped { return true }
                s.heldFDs.append(clientFD)
                return false
            }
            if shouldClose { _ = Darwin.close(clientFD) }
        case .respond(let reply):
            defer { _ = Darwin.close(clientFD) }
            let bytes = Array(reply)
            bytes.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                var offset = 0
                while offset < bytes.count {
                    let written = Darwin.send(clientFD, base.advanced(by: offset), bytes.count - offset, 0)
                    if written <= 0 { break }
                    offset += written
                }
            }
        }
    }
}
#endif
