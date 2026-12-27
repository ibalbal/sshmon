#if !SSHMON_MAS
import Foundation
import os
import SSHMonCore
import SSHMonShared
import SSHMonSSHMac
import SSHMonTestSupport
import XCTest
@testable import SSHMonApp

@MainActor
final class NetdAvailabilityTransitionTests: XCTestCase {
    func testManagedPeerMustStillBeTheSameProcessAtWriteTime() {
        let expected = DaemonLaunchAgentJobIdentity(pid: 708, startSeconds: 123, startMicroseconds: 456)
        let original = SystemDaemonLaunchAgentService(processStartTime: { _ in (123, 456) })
        let replacement = SystemDaemonLaunchAgentService(processStartTime: { _ in (123, 457) })
        let unknown = SystemDaemonLaunchAgentService(processStartTime: { _ in nil })
        XCTAssertTrue(original.matchesPeer(708, expected: expected))
        XCTAssertFalse(original.matchesPeer(709, expected: expected))
        XCTAssertFalse(replacement.matchesPeer(708, expected: expected))
        XCTAssertFalse(unknown.matchesPeer(708, expected: expected))
    }

    func testBusinessResponseCannotDropAnAwaitingTerminalOrRestoreStaleStatus() async throws {
        let gate = NetdStatusRequestGate(maxExpectedRequests: 1)
        let probes = OSAllocatedUnfairLock(initialState: 0)
        let fresh = MeshDaemonStatus(running: true, pid: 7601, activePTYCount: 1, loggedIn: true)
        let client = ControlledAuthIPCClient(statusOverride: {
            let index = probes.withLock { $0 += 1; return $0 }
            if index == 1 { return try await gate.nextStatus() }
            return fresh
        })
        let controller = MeshDaemonController(isDemo: false, autoLaunchDaemon: false,
            dataRoot: AirTTYDataRoot.process.paths, ipcClient: client, defaults: .init())
        addTeardownBlock { @MainActor in await controller.shutdown() }
        let terminal = Task { await controller.requireDaemon() }
        let prior = try await gate.nextRequest("terminal is waiting for readiness")
        controller.adoptDaemon(fresh)
        prior.respond(.success(MeshDaemonStatus(running: true, pid: 7601, loggedIn: false)))
        let admitted = await terminal.value
        XCTAssertTrue(admitted)
        XCTAssertTrue(controller.status.loggedIn)
        XCTAssertEqual(controller.status.activePTYCount, 1)
        XCTAssertEqual(probes.withLock { $0 }, 2, "Only a fresh hello and status may prove availability")
        XCTAssertEqual(client.loginCalls, 0)
    }

    func testScheduledOrAcceptedStartCanFailDuringTheOriginalRound() async throws {
        for first in [DaemonLaunchAgentJobState.starting, .stopped] {
            let fake = try AirTTYFakeNetd()
            addTeardownBlock { try fake.remove() }
            let agent = AirTTYMockLaunchAgentService(
                bundled: true, status: .enabled, initialJobState: first,
                jobStateHandler: { read in
                    read == 1 ? first : .spawnFailed(runs: 3400 + read, lastExitCode: 78)
                }
            )
            let controller = fake.controller(launchAgent: agent)
            addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }
            let ready = await controller.requireDaemon()
            XCTAssertTrue(ready, controller.daemonLifecycleFeedback?.message ?? "")
            XCTAssertEqual(controller.runMode, .withApp)
            XCTAssertNotNil(controller.backgroundNotice)
            XCTAssertGreaterThanOrEqual(agent.jobStateCalls, 3)
            XCTAssertEqual(agent.kickstarts, first == .stopped ? [false] : [])
            XCTAssertEqual(agent.registerCalls, 0)
            XCTAssertEqual(try fake.launchArguments().count, 1)
        }
    }

    func testNewerLinkRefreshCanSatisfyAwaitingLoginWithoutReplayingCredentials() async throws {
        let requests = NetdStatusRequestGate(maxExpectedRequests: 2)
        let ipc = ControlledAuthIPCClient(statusOverride: requests.nextStatus)
        let controller = MeshDaemonController(isDemo: false, autoLaunchDaemon: false,
            dataRoot: AirTTYDataRoot.process.paths, ipcClient: ipc, defaults: .init())
        addTeardownBlock { @MainActor in await controller.shutdown() }
        let login = Task {
            await controller.authenticate(isRegister: false, username: "ops", password: "fixture", deviceName: "test")
        }
        let old = try await requests.nextRequest("hold the login readiness probe")
        let refresh = Task { await controller.refreshStatusSilently() }
        let newer = try await requests.nextRequest("allow the link probe to win")
        newer.respond(.success(MeshDaemonStatus(running: true, pid: 7601)))
        let refreshed = await refresh.value
        XCTAssertTrue(refreshed)
        old.respond(.success(MeshDaemonStatus(running: true, pid: 7601)))
        await login.value
        XCTAssertEqual(ipc.loginCalls, 1)
        XCTAssertTrue(controller.status.loggedIn)
    }

    func testServedChildExitingDuringRecoveryKeepsTheOriginalWaiter() async throws {
        for code: Int32 in [76, 23] {
            let fake = try AirTTYFakeNetd()
            addTeardownBlock { try fake.remove() }
            let recovering = OSAllocatedUnfairLock(initialState: 0)
            let firstPID = OSAllocatedUnfairLock<Int32?>(initialState: nil)
            let base = fake.client
            let ipc = MacDaemonLifecycleTests.SequencedUpgradeIPCClient(readinessOverride: {
                if let original = firstPID.withLock({ $0 }), fake.liveChildPID() == original {
                    let count = recovering.withLock { $0 += 1; return $0 }
                    if count == 2 { try fake.exit(with: code) }
                    throw MeshIPCError.daemonUnavailable
                }
                return try await base.readiness(timeout: 1)
            })
            let delays = AirTTYRecoveryPauses()
            let controller = fake.controller(client: ipc, recovery: delays)
            addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }
            let started = await controller.requireDaemon()
            XCTAssertTrue(started)
            let child = try XCTUnwrap(controller.spawnedDaemon)
            firstPID.withLock { $0 = child.pid }
            let ready = await controller.requireDaemon()
            XCTAssertTrue(ready, controller.daemonLifecycleFeedback?.message ?? "")
            XCTAssertFalse(child.isRunning)
            XCTAssertEqual(controller.status.pid, controller.spawnedDaemon.map { Int($0.pid) })
            XCTAssertEqual(try fake.launchArguments().count, 2)
            XCTAssertEqual(delays.pauses, code == 76 ? [] : [.seconds(1)])
        }
    }

    func testSessionConflictRequiresBusyToIdleBeforeRetryingHandoff() async throws {
        let fake = try AirTTYFakeNetd()
        addTeardownBlock { try fake.remove() }
        let agent = AirTTYMockLaunchAgentService(bundled: true, status: .requiresApproval)
        let ipc = fake.client(launchdStartsNetdFor: agent)
        let controller = fake.controller(client: ipc, launchAgent: agent)
        addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }
        let started = await controller.requireDaemon()
        XCTAssertTrue(started)
        ipc.answerRestart { _ in throw MeshIPCError.sessionsChanged }
        agent.setStatus(.enabled)
        controller.applicationDidBecomeActive()
        _ = await controller.requireDaemon()
        XCTAssertEqual(ipc.peerVerifiedRestarts, [[]])
        // A temporarily unreadable authorization cannot rearm the refused handoff.
        for status in [DaemonLaunchAgentStatus.unknown, .enabled, .enabled] {
            agent.setStatus(status)
            controller.applicationDidBecomeActive()
            _ = await controller.refreshStatusSilently()
            _ = await controller.requireDaemon()
        }
        XCTAssertEqual(ipc.peerVerifiedRestarts, [[]])
        fake.report(MeshDaemonStatus(running: true, activePTYCount: 1))
        _ = await controller.refreshStatusSilently()
        fake.report(MeshDaemonStatus(running: true, activePTYCount: 0))
        _ = await controller.refreshStatusSilently()
        _ = await controller.requireDaemon()
        XCTAssertEqual(ipc.peerVerifiedRestarts, [[], []])
        XCTAssertTrue(controller.spawnedDaemon?.isRunning == true)
    }
}
#endif
