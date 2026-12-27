import Darwin
import Foundation
import os
import SSHMonCore
import SSHMonShared
import SSHMonSSHMac
import SSHMonTestSupport
import XCTest
@testable import SSHMonApp

/// Deterministic controller tests for non-silent auth (including timeout and
/// lock contention), 2FA daemon/protocol-error provenance across BOTH real
/// adapters (`InProcessMeshIPCClient` + Direct `MeshIPCClient`) & cancellation
/// races, cached-upgrade renegotiation, logout recovery, and epoch bootstrap.
final class NetdNoticeAuthLifecycleTests: XCTestCase {
    // MARK: - 1. Non-Silent Auth, Cached Upgrade Renegotiation, Logout Cleanup (Direct + MAS)

    @MainActor
    func testAuthenticateBlockedByIncompatibleNetdRecoversViaRenegotiationAndLogout() async throws {
        let ipc = ControlledAuthIPCClient()
        let upgradeLocal = NetdNoticeTestFixtures.upgradeRequired(.localNetd)
        ipc.setCachedUpgradeError(upgradeLocal)
        ipc.setRenegotiationResult(.failure(upgradeLocal))

        let controller = makeAttachOnlyController(ipc: ipc)
        addTeardownBlock { @MainActor in await controller.shutdown() }

        await controller.authenticate(
            isRegister: false,
            username: "ops",
            password: "ValidPassword123",
            totpCode: "",
            deviceName: "Mac Studio",
            origin: .sidebarAccountSheet
        )
        XCTAssertFalse(controller.isBusy)
        XCTAssertFalse(controller.status.loggedIn)
        XCTAssertEqual(controller.lifecycleNotice, .restartPending(sessions: nil, featuresLimited: true))
        XCTAssertEqual(ipc.loginCalls, 0)
        XCTAssertEqual(ipc.renegotiateCalls, 1)

        ipc.setCachedUpgradeError(NetdNoticeTestFixtures.upgradeRequired(.app))
        await controller.authenticate(
            isRegister: false,
            username: "ops",
            password: "ValidPassword123",
            totpCode: "",
            deviceName: "Mac Studio",
            origin: .sidebarAccountSheet
        )
        XCTAssertEqual(controller.lifecycleNotice, .appUpdateRequired)

        ipc.setCachedUpgradeError(upgradeLocal)
        ipc.setStatusResult(.success(MeshDaemonStatus(running: true, pid: 501)))
        ipc.setRenegotiationResult(.success(()))
        let renegotiatesBeforeRefresh = ipc.renegotiateCalls
        let recovered = await controller.refreshStatusSilently()
        XCTAssertTrue(recovered)
        XCTAssertEqual(ipc.renegotiateCalls, renegotiatesBeforeRefresh + 1)
        XCTAssertNil(controller.lifecycleNotice)
        XCTAssertEqual(controller.status.pid, 501)

        ipc.setStatusResult(.failure(MeshIPCError.daemonUnavailable))
        _ = await controller.requireDaemon(silent: false)
        XCTAssertNotNil(controller.daemonLifecycleFeedback)
        ipc.setStatusResult(.success(MeshDaemonStatus(running: true, pid: 501)))
        ipc.setLogoutResult(.success(MeshDaemonStatus(running: true, loggedIn: false)))
        await controller.logout()
        XCTAssertNil(controller.lifecycleNotice)
        XCTAssertNil(controller.daemonLifecycleFeedback)
        XCTAssertFalse(controller.operationBannerMessage.isEmpty)
    }

    @MainActor
    func testCoalescedSilentEnsureDoesNotSwallowErrorForConcurrentLogin() async throws {
        let gate = NetdStatusRequestGate(maxExpectedRequests: 1)
        let ipc = ControlledAuthIPCClient(statusOverride: gate.nextStatus)
        let controller = makeAttachOnlyController(ipc: ipc)
        addTeardownBlock { @MainActor in await controller.shutdown() }

        let silentEnsure = Task { await controller.requireDaemon(silent: true) }
        let request = try await gate.nextRequest("silent ensure status probe")

        let loginTask = Task {
            await controller.authenticate(
                isRegister: false,
                username: "ops",
                password: "ValidPassword123",
                totpCode: "",
                deviceName: "MacBook Pro",
                origin: .sidebarAccountSheet
            )
        }
        try await waitForAirTTYTerminalState("login coalesced onto in-flight silent ensure") {
            controller.isBusy
        }
        request.respond(.failure(MeshIPCError.daemonUnavailable))

        let silentResult = try await withAirTTYTestDeadline("coalesced silent ensure finishes") {
            await silentEnsure.value
        }
        try await withAirTTYTestDeadline("coalesced login finishes") {
            await loginTask.value
        }

        XCTAssertFalse(silentResult)
        XCTAssertEqual(gate.requestCount, 1, "login must coalesce onto the in-flight silent ensure probe")
        XCTAssertFalse(controller.isBusy)
        XCTAssertEqual(controller.daemonLifecycleFeedback?.kind, .daemonError)
        #if SSHMON_MAS
        XCTAssertEqual(controller.daemonLifecycleFeedback?.content, .daemonFailure(.connectionServiceUnavailable))
        #else
        XCTAssertEqual(controller.daemonLifecycleFeedback?.content, .daemonFailure(.ipcError(.daemonUnavailable)))
        #endif
    }

    // MARK: - 2. 2FA Error Provenance Across Controlled, MAS InProcess, and Direct Adapters

    @MainActor
    func testTwoFactorPreservesErrorProvenanceAcrossMASInProcessAndDirectAdapters() async throws {
        // Part A: Real MAS InProcessMeshIPCClient initialized through production `inProcessClient:`
        // with proper JSON envelope decoding (immune to escaped `\/v1\/status`).
        struct BridgeRequestEnvelope: Decodable {
            let method: String
            let path: String
        }
        enum MASScenario: CaseIterable, Sendable {
            case statuslessGoErrorEnvelope
            case emptyEnvelope
            case malformed200Body
            case invalidBridgeEnvelope
            case bridgeThrows
            case genuineHTTP500Rejection
        }

        let scenarioState = OSAllocatedUnfairLock(initialState: (mode: MASScenario.statuslessGoErrorEnvelope, statusCalls: 0, loginCalls: 0))
        let inProcessClient = InProcessMeshIPCClient { reqJSON in
            let envelope = try JSONDecoder().decode(BridgeRequestEnvelope.self, from: Data(reqJSON.utf8))
            if envelope.method == "GET" && envelope.path == "/v1/status" {
                scenarioState.withLock { $0.statusCalls += 1 }
                return #"{"ok":true,"statusCode":200,"body":"{\"running\":true,\"pid\":777}"}"#
            }
            guard envelope.method == "POST" && envelope.path == "/v1/auth/login" else {
                XCTFail("Unexpected in-process route \(envelope.method) \(envelope.path)")
                return #"{"ok":false,"error":"unexpected route"}"#
            }
            let current = scenarioState.withLock { s -> MASScenario in
                s.loginCalls += 1
                return s.mode
            }
            switch current {
            case .statuslessGoErrorEnvelope:
                return #"{"ok":false,"error":"mobile runtime is closed"}"#
            case .emptyEnvelope:
                return "{}"
            case .malformed200Body:
                return #"{"ok":true,"statusCode":200,"body":"{not-valid-status-json"}"#
            case .invalidBridgeEnvelope:
                return "not-a-bridge-envelope"
            case .bridgeThrows:
                throw NSError(domain: "InProcessBridge", code: 9, userInfo: [NSLocalizedDescriptionKey: "bridge disconnected"])
            case .genuineHTTP500Rejection:
                return #"{"ok":false,"statusCode":500,"body":"{\"error\":\"Coordinator overloaded\"}"}"#
            }
        }
        let masController = MeshDaemonController(
            isDemo: false,
            autoLaunchDaemon: false,
            dataRoot: AirTTYDataRoot.process.paths,
            inProcessClient: inProcessClient,
            defaults: .init()
        )
        addTeardownBlock { @MainActor in await masController.shutdown() }
        armPendingTOTP(masController)

        for scenario in MASScenario.allCases {
            scenarioState.withLock {
                $0.mode = scenario
                $0.statusCalls = 0
                $0.loginCalls = 0
            }
            masController.totpModalError = ""
            masController.clearDaemonLifecycleFeedback()

            await masController.submitTOTPChallenge(code: "123456")
            let counts = scenarioState.withLock { ($0.statusCalls, $0.loginCalls) }
            XCTAssertEqual(counts.0, scenario == .genuineHTTP500Rejection ? 1 : 2,
                           "Only an uncertain send requires an authoritative status check")
            XCTAssertEqual(counts.1, 1, "Scenario \(scenario) must dispatch 1 login request")
            XCTAssertTrue(masController.isTOTPModalPresented)

            if scenario == .genuineHTTP500Rejection {
                XCTAssertEqual(masController.totpModalError, "Coordinator overloaded")
                XCTAssertNil(masController.daemonLifecycleFeedback)
            } else {
                XCTAssertEqual(masController.totpModalError, "", "Local MAS failure \(scenario) must NEVER invalidate OTP input")
                XCTAssertEqual(masController.daemonLifecycleFeedback?.kind, .daemonError)
                let recovered = await masController.refreshStatusSilently()
                XCTAssertTrue(recovered)
                XCTAssertNil(masController.daemonLifecycleFeedback)
            }
        }

        // Part B: Direct real `MeshIPCClient` control-channel failures (encoded Codable
        // 401 `/hello` policy denial & malformed `/hello`) plus login-stage decoding,
        // control-protocol (`stage == .channel`), and genuine HTTP 500 rejection.
        #if !SSHMON_MAS
        let deniedBody = try JSONEncoder().encode(AirTTYConnError(code: .policyDenied, message: "invalid control key"))
        let deniedReply = NetdNoticeTestFixtures.httpReply(status: "401 Unauthorized", body: deniedBody)
        let badHelloReply = NetdNoticeTestFixtures.httpReply(status: "200 OK", body: Data("{malformed-hello!!".utf8))
        for (rawReply, expectDecodingFailure) in [(deniedReply, false), (badHelloReply, true)] {
            let seen = OSAllocatedUnfairLock(initialState: [String]())
            let directClient = MeshIPCClient(connectionProvider: { _ in
                try NetdNoticeTestFixtures.makeOneShotHTTPPair { method, path in
                    seen.withLock { $0.append("\(method) \(path)") }
                    return rawReply
                }
            })
            let directController = makeAttachOnlyController(ipc: directClient)
            addTeardownBlock { @MainActor in await directController.shutdown() }
            armPendingTOTP(directController)

            await directController.submitTOTPChallenge(code: "123456")
            XCTAssertEqual(seen.withLock { $0 }, ["GET /v1/conn/hello"])
            XCTAssertTrue(directController.isTOTPModalPresented)
            XCTAssertEqual(directController.totpModalError, "")
            XCTAssertEqual(directController.daemonLifecycleFeedback?.kind, .daemonError)
            if expectDecodingFailure {
                if case .daemonFailure(.ipcError(.decodingFailed)) = directController.daemonLifecycleFeedback?.content {} else {
                    XCTFail("Expected decodingFailed feedback, got \(String(describing: directController.daemonLifecycleFeedback?.content))")
                }
            } else {
                XCTAssertEqual(directController.daemonLifecycleFeedback?.content, .daemonFailure(.external("invalid control key")))
            }
        }

        enum DirectLoginScenario: Sendable { case corruptJSON, missingInstanceHeader, genuineHTTP500 }
        let instanceHeaders = ["AirTTY-Instance": NetdNoticeTestFixtures.controlHelloInstanceID]
        let helloOK = NetdNoticeTestFixtures.httpReply(status: "200 OK", headers: instanceHeaders, body: NetdNoticeTestFixtures.validControlHelloBody)
        let statusOK = NetdNoticeTestFixtures.httpReply(status: "200 OK", headers: instanceHeaders, body: Data(#"{"running":true,"pid":778}"#.utf8))
        for scenario in [DirectLoginScenario.corruptJSON, .missingInstanceHeader, .genuineHTTP500] {
            let seen = OSAllocatedUnfairLock(initialState: [String]())
            let loginReply: Data = switch scenario {
            case .corruptJSON:
                NetdNoticeTestFixtures.httpReply(status: "200 OK", headers: instanceHeaders, body: Data("{corrupt-login".utf8))
            case .missingInstanceHeader:
                NetdNoticeTestFixtures.httpReply(status: "200 OK", headers: [:], body: Data(#"{"running":true,"loggedIn":true}"#.utf8))
            case .genuineHTTP500:
                NetdNoticeTestFixtures.httpReply(status: "500 Internal Server Error", headers: instanceHeaders, body: Data(#"{"error":"Coordinator overloaded"}"#.utf8))
            }
            let directClient = MeshIPCClient(connectionProvider: { _ in
                try NetdNoticeTestFixtures.makeOneShotHTTPPair { method, path in
                    seen.withLock { $0.append("\(method) \(path)") }
                    switch "\(method) \(path)" {
                    case "GET /v1/conn/hello": return helloOK
                    case "GET /v1/status": return statusOK
                    case "POST /v1/auth/login": return loginReply
                    default:
                        XCTFail("Unexpected Direct request \(method) \(path)")
                        return NetdNoticeTestFixtures.httpReply(status: "500 Internal Server Error", body: Data())
                    }
                }
            })
            let directController = makeAttachOnlyController(ipc: directClient)
            addTeardownBlock { @MainActor in await directController.shutdown() }
            armPendingTOTP(directController)

            await directController.submitTOTPChallenge(code: "123456")
            let verification: [String] = switch scenario {
            case .corruptJSON: ["GET /v1/status"]
            case .missingInstanceHeader: ["GET /v1/conn/hello", "GET /v1/status"]
            case .genuineHTTP500: []
            }
            XCTAssertEqual(seen.withLock { $0 }, ["GET /v1/conn/hello", "GET /v1/status", "POST /v1/auth/login"] + verification)
            XCTAssertTrue(directController.isTOTPModalPresented)
            switch scenario {
            case .corruptJSON:
                XCTAssertEqual(directController.totpModalError, "")
                XCTAssertEqual(directController.daemonLifecycleFeedback?.kind, .daemonError)
                if case .daemonFailure(.ipcError(.decodingFailed)) = directController.daemonLifecycleFeedback?.content {} else {
                    XCTFail("Expected decodingFailed feedback, got \(String(describing: directController.daemonLifecycleFeedback?.content))")
                }
            case .missingInstanceHeader:
                XCTAssertEqual(directController.totpModalError, "")
                XCTAssertEqual(directController.daemonLifecycleFeedback?.kind, .daemonError)
                XCTAssertEqual(directController.daemonLifecycleFeedback?.content, .daemonFailure(.external("Missing AirTTY-Instance")))
            case .genuineHTTP500:
                XCTAssertEqual(directController.totpModalError, "Coordinator overloaded")
                XCTAssertNil(directController.daemonLifecycleFeedback)
            }
        }
        #endif
    }

    @MainActor
    func testCancelingTwoFactorDuringHeldEnsurePreventsStaleSubmissionAndPreservesVisibleDaemonError() async throws {
        let gate = NetdStatusRequestGate(maxExpectedRequests: 1)
        let ipc = ControlledAuthIPCClient(statusOverride: gate.nextStatus)
        let controller = makeAttachOnlyController(ipc: ipc)
        addTeardownBlock { @MainActor in await controller.shutdown() }
        armPendingTOTP(controller)
        let loginCallsBefore = ipc.loginCalls

        let submitTask = Task { await controller.submitTOTPChallenge(code: "654321") }
        let request = try await gate.nextRequest("2FA ensure probe")

        controller.cancelTOTPChallenge()
        XCTAssertFalse(controller.isTOTPModalPresented)

        request.respond(.failure(MeshIPCError.daemonUnavailable))
        try await withAirTTYTestDeadline("canceled 2FA failure finishes") {
            await submitTask.value
        }

        XCTAssertFalse(controller.isTOTPModalPresented)
        XCTAssertEqual(controller.totpModalError, "")
        XCTAssertEqual(controller.daemonLifecycleFeedback?.kind, .daemonError)
        XCTAssertEqual(ipc.loginCalls, loginCallsBefore)
    }

    @MainActor
    func testCancelingTwoFactorDuringHeldEnsureAbortsBeforeCallingLoginWhenDaemonRecovers() async throws {
        let gate = NetdStatusRequestGate(maxExpectedRequests: 1)
        let ipc = ControlledAuthIPCClient(statusOverride: gate.nextStatus)
        let controller = makeAttachOnlyController(ipc: ipc)
        addTeardownBlock { @MainActor in await controller.shutdown() }
        armPendingTOTP(controller)

        let submitTask = Task { await controller.submitTOTPChallenge(code: "654321") }
        let request = try await gate.nextRequest("2FA ensure probe")

        controller.cancelTOTPChallenge()
        request.respond(.success(MeshDaemonStatus(running: true, pid: 702)))
        try await withAirTTYTestDeadline("canceled 2FA abort finishes") {
            await submitTask.value
        }

        XCTAssertEqual(ipc.loginCalls, 0, "canceled 2FA attempt must not invoke loginWithTOTP")
        XCTAssertFalse(controller.isTOTPModalPresented)
    }

    // MARK: - 3. Epoch Bootstrap Resilience (Deterministic Request/Completion Barriers, Direct + MAS)

    @MainActor
    func testLinkUpBootstrapRetriesWhenInitialStatusReadFailsAndRunsOnceOnLaterRevision() async throws {
        let loggedInStatus = MeshDaemonStatus(
            running: true,
            pid: 900,
            loggedIn: true,
            user: MeshUserInfo(id: "u1", username: "ops")
        )
        let gate = NetdStatusRequestGate(maxExpectedRequests: 3)
        let ipc = ControlledAuthIPCClient(statusOverride: gate.nextStatus)
        ipc.setStatusResult(.success(loggedInStatus))
        let peerRefreshStream = ipc.refreshPeersEvents()

        let controller = makeAttachOnlyController(ipc: ipc)
        addTeardownBlock { @MainActor in await controller.shutdown() }
        let syncCounter = OSAllocatedUnfairLock(initialState: 0)
        controller.onPeersUpdatedForSync = { syncCounter.withLock { $0 += 1 } }

        let (states, continuation) = AsyncStream<ConnectionEventState>.makeStream()
        controller.startObservingDaemonLink { states }

        continuation.yield(ConnectionEventState(link: .up(epoch: "E1"), daemonStatusRevision: 1))
        let req1 = try await gate.nextRequest("epoch E1 initial status read")
        req1.respond(.failure(MeshIPCError.daemonUnavailable))
        XCTAssertEqual(ipc.refreshPeersCalls, 0, "failed first read must not run bootstrap")

        continuation.yield(ConnectionEventState(link: .up(epoch: "E1"), daemonStatusRevision: 2))
        let req2 = try await gate.nextRequest("epoch E1 retry status read")
        req2.respond(.success(loggedInStatus))
        let peerCount = try await nextAirTTYTestEvent(peerRefreshStream, "epoch E1 bootstrap refreshPeers", timeout: airTTYRealProcessTestHangLimit)
        XCTAssertEqual(peerCount, 1)
        try await waitForAirTTYTerminalState("epoch E1 status applied") {
            controller.status.loggedIn && controller.status.pid == 900
        }

        let updatedStatus = MeshDaemonStatus(
            running: true,
            pid: 901,
            loggedIn: true,
            user: MeshUserInfo(id: "u1", username: "ops")
        )
        continuation.yield(ConnectionEventState(link: .up(epoch: "E1"), daemonStatusRevision: 3))
        let req3 = try await gate.nextRequest("epoch E1 third status read")
        req3.respond(.success(updatedStatus))
        try await waitForAirTTYTerminalState("epoch E1 third status applied") {
            controller.status.pid == 901
        }
        continuation.finish()

        XCTAssertEqual(gate.requestCount, 3)
        XCTAssertEqual(ipc.refreshPeersCalls, 1, "bootstrap must run once per epoch once an authoritative read succeeds")
        XCTAssertGreaterThan(syncCounter.withLock { $0 }, 0)
    }

    // MARK: - 4. Authentication Blocked by Managed Timeout & Child State-Directory Lock (Direct)

    #if !SSHMON_MAS
    @MainActor
    func testAuthenticateBlockedByManagedStartupTimeoutExposesUnresponsiveNotice() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let agent = AirTTYMockLaunchAgentService(bundled: true, status: .enabled)
        let ipc = ControlledAuthIPCClient()
        ipc.setStatusResult(.failure(MeshIPCError.daemonUnavailable))
        let controller = netd.controller(client: ipc, launchAgent: agent, startupTimeout: .milliseconds(250))
        addTeardownBlock { @MainActor in await controller.shutdown() }

        await controller.authenticate(
            isRegister: false,
            username: "ops",
            password: "ValidPassword123",
            totpCode: "",
            deviceName: "MacBook Pro",
            origin: .sidebarAccountSheet
        )
        XCTAssertFalse(controller.isBusy)
        XCTAssertEqual(ipc.loginCalls, 0)
        XCTAssertEqual(controller.lifecycleNotice, .unresponsive)
        XCTAssertEqual(controller.netdNotices, [.unresponsive])
        XCTAssertEqual(controller.action(for: .unresponsive), .restartNetd(title: "重启后台服务…"))
    }

    @MainActor
    func testAuthenticateBlockedByChildStateDirectoryLockExposesLockedNotice() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        try FileManager.default.createDirectory(
            at: netd.stateDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let outsider = Process()
        outsider.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        outsider.arguments = [
            "-e", "use Fcntl qw(:flock); open(my $l, '>>', $ARGV[0]) or exit 70; flock($l, LOCK_EX) or exit 71; $| = 1; print \"held\\n\"; <STDIN>;",
            netd.stateDirectory.appendingPathComponent("netd.lock").path,
        ]
        let (outsiderInput, outsiderOutput) = (Pipe(), Pipe())
        outsider.standardInput = outsiderInput
        outsider.standardOutput = outsiderOutput
        try outsider.run()
        addTeardownBlock {
            try outsiderInput.fileHandleForWriting.close()
            outsider.waitUntilExit()
        }
        XCTAssertEqual(String(decoding: outsiderOutput.fileHandleForReading.availableData, as: UTF8.self), "held\n")

        let ipc = ControlledAuthIPCClient()
        ipc.setStatusResult(.failure(MeshIPCError.daemonUnavailable))
        // This tests the lock holder and exit 75, not a short startup budget.
        // The real child must have time to reach flock even on a loaded host.
        let controller = netd.controller(client: ipc)
        addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }

        await controller.authenticate(
            isRegister: false,
            username: "ops",
            password: "ValidPassword123",
            totpCode: "",
            deviceName: "MacBook Pro",
            origin: .sidebarAccountSheet
        )
        XCTAssertFalse(controller.isBusy)
        XCTAssertEqual(ipc.loginCalls, 0)
        XCTAssertEqual(controller.lifecycleNotice, .lockedByAnotherProcess)
        XCTAssertEqual(controller.netdNotices, [.lockedByAnotherProcess])
        XCTAssertNil(controller.action(for: .lockedByAnotherProcess))
        XCTAssertTrue(outsider.isRunning)
    }
    #endif

    // MARK: - Helpers

    @MainActor
    private func armPendingTOTP(_ controller: MeshDaemonController) {
        controller.isTOTPModalPresented = true
        controller.totpRequiredForLogin = true
        controller.pendingTOTPUsername = "ops"
        controller.pendingTOTPContext = .init(serverURL: controller.serverURLInput, username: "ops", password: "ValidPassword123", deviceName: "Mac mini")
    }

    @MainActor
    private func makeAttachOnlyController(ipc: any MeshIPCClientProtocol) -> MeshDaemonController {
        let scratch = URL(fileURLWithPath: "/tmp/at-notice-\(UUID().uuidString.prefix(8))", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: scratch) }
        return MeshDaemonController(
            isDemo: false,
            autoLaunchDaemon: false,
            dataRoot: AirTTYDataRoot.process.paths,
            customSocketPath: scratch.appendingPathComponent("c.sock").path,
            customStateDirectory: scratch.appendingPathComponent("state", isDirectory: true),
            ipcClient: ipc,
            defaults: .init()
        )
    }
}
