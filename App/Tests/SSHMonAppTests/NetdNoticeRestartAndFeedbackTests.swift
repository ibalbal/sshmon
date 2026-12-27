#if !SSHMON_MAS
import Darwin
import Foundation
import os
import SSHMonCore
import SSHMonShared
import SSHMonSSHMac
import SSHMonTestSupport
import XCTest
@testable import SSHMonApp

/// Deterministic Direct-track tests for positive managed & child restart
/// target binding (including missing-socket external replacement, indeterminate
/// identity refusal, and stopped-job non-destructive start).
final class NetdNoticeRestartAndFeedbackTests: XCTestCase {
    @MainActor
    func testPendingChildRestartConfirmationRefusesAfterChildReplacedByRecovery() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let unresponsivePID = OSAllocatedUnfairLock<Int32?>(initialState: nil)
        let baseClient = netd.client
        let ipc = MacDaemonLifecycleTests.SequencedUpgradeIPCClient(
            readinessOverride: {
                if let blocked = unresponsivePID.withLock({ $0 }), netd.liveChildPID() == blocked {
                    throw MeshIPCError.daemonUnavailable
                }
                return try await baseClient.readiness(timeout: 1)
            }
        )
        let controller = netd.controller(client: ipc, startupTimeout: .seconds(2))
        addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }

        let started = await controller.requireDaemon()
        XCTAssertTrue(started, controller.daemonLifecycleFeedback?.message ?? "")
        let childA = try XCTUnwrap(controller.spawnedDaemon)

        unresponsivePID.withLock { $0 = childA.pid }
        let stillResponsiveA = await controller.requireDaemon()
        XCTAssertFalse(stillResponsiveA)
        XCTAssertEqual(controller.lifecycleNotice, .unresponsive)
        guard case .ready(let targetForA) = await controller.prepareRestartConfirmation(for: .unresponsive) else {
            return XCTFail("Expected ready confirmation target for child A")
        }

        try netd.exit(with: AirTTYDaemonExit.binaryReplaced.code)
        try await waitForAirTTYTerminalState("child B replaced child A", timeout: airTTYRealProcessTestHangLimit) {
            guard let replacement = controller.spawnedDaemon, replacement !== childA else { return false }
            return controller.status.running && controller.status.pid == Int(replacement.pid)
        }
        let childB = try XCTUnwrap(controller.spawnedDaemon)

        unresponsivePID.withLock { $0 = childB.pid }
        let stillResponsiveB = await controller.requireDaemon()
        XCTAssertFalse(stillResponsiveB)
        XCTAssertEqual(controller.lifecycleNotice, .unresponsive)
        let restarted = await controller.restartNetd(confirmed: targetForA)
        XCTAssertFalse(restarted)
        XCTAssertTrue(controller.spawnedDaemon === childB, "stale confirmation for child A must NEVER terminate child B")
        XCTAssertTrue(childB.isRunning)
        XCTAssertEqual(controller.daemonLifecycleFeedback?.kind, .restartRefused)
    }

    /// P0-1: Managed daemon A -> replacement B -> confirming A's target MUST
    /// refuse with ZERO destructive `kickstart -k` against B.
    @MainActor
    func testPendingManagedConfirmationRefusesAfterExit113RecoveryStartsIncompatibleReplacement() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let jobLoaded = OSAllocatedUnfairLock(initialState: true)
        let agent = AirTTYMockLaunchAgentService(
            bundled: true,
            status: .enabled,
            registerHandler: { _ in
                jobLoaded.withLock { $0 = true }
                return .enabled
            },
            kickstartHandler: { restarting, _ in
                if !restarting && !jobLoaded.withLock({ $0 }) {
                    throw AirTTYLaunchAgentStartError.exitCode(AirTTYLaunchAgentStartError.serviceNotFoundExitCode)
                }
            }
        )
        let ipc = ControlledAuthIPCClient()
        let upgradeLocal = NetdNoticeTestFixtures.upgradeRequired(.localNetd)
        ipc.setCachedUpgradeError(upgradeLocal)
        ipc.setRenegotiationResult(.failure(upgradeLocal))
        let controller = netd.controller(client: ipc, launchAgent: agent)
        addTeardownBlock { @MainActor in await controller.shutdown() }

        let outcome10 = await controller.requireDaemon()
        XCTAssertFalse(outcome10)
        let notice = NetdNotice.restartPending(sessions: nil, featuresLimited: true)
        guard case .ready(let targetForA) = await controller.prepareRestartConfirmation(for: notice) else {
            return XCTFail("Expected ready target for running managed daemon A")
        }

        jobLoaded.withLock { $0 = false }
        agent.replaceRunningJob()
        let outcome11 = await controller.requireDaemon(silent: true)
        XCTAssertFalse(outcome11)
        let eventsBeforeConfirm = agent.events
        XCTAssertFalse(agent.kickstarts.contains(true))

        let confirmed = await controller.restartNetd(confirmed: targetForA)
        XCTAssertFalse(confirmed)
        XCTAssertEqual(agent.events, eventsBeforeConfirm, "stale confirmation for A must issue ZERO kickstarts against B")
        XCTAssertEqual(controller.daemonLifecycleFeedback?.kind, .restartRefused)
    }

    /// P0-1: Even when BOTH control sockets are `nil` (missing/inaccessible),
    /// an external launchd replacement (distinct PID/startTime) OR failed
    /// identity lookup (`.indeterminate`) MUST refuse destructive `kickstart -k`!
    @MainActor
    func testManagedConfirmationWithMissingSocketsRefusesExternalReplacementAndIndeterminateIdentity() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let agent = AirTTYMockLaunchAgentService(bundled: true, status: .enabled)
        let ipc = ControlledAuthIPCClient()
        ipc.setStatusResult(.failure(MeshIPCError.daemonUnavailable))
        let controller = netd.controller(client: ipc, launchAgent: agent, startupTimeout: .milliseconds(150))
        addTeardownBlock { @MainActor in await controller.shutdown() }

        let outcome12 = await controller.requireDaemon()
        XCTAssertFalse(outcome12)
        XCTAssertEqual(controller.lifecycleNotice, .unresponsive)
        XCTAssertNil(AirTTYControlSocketIdentity(path: controller.controlSocketPath), "both observations have nil socket")

        // Case 1: Positive job A captured while socket is nil -> external replacement swaps to job B (socket still nil) -> REFUSED.
        guard case .ready(let targetForA) = await controller.prepareRestartConfirmation(for: .unresponsive) else {
            return XCTFail("Expected ready target for positive running managed job A")
        }
        agent.replaceRunningJob()
        let eventsBeforeConfirm = agent.events
        let outcome13 = await controller.restartNetd(confirmed: targetForA)
        XCTAssertFalse(outcome13)
        XCTAssertEqual(agent.events, eventsBeforeConfirm, "external job replacement with nil sockets must refuse kickstart -k")
        XCTAssertEqual(controller.daemonLifecycleFeedback?.kind, .restartRefused)

        // Case 2: Identity lookup fails (`.indeterminate`) -> preparation itself refuses destructive authorization!
        agent.setJobState(.indeterminate)
        let indeterminatePrep = await controller.prepareRestartConfirmation(for: .unresponsive)
        XCTAssertEqual(indeterminatePrep, .refused(.restartRefusedUnverifiedInstance))
        XCTAssertFalse(agent.kickstarts.contains(true), "indeterminate identity must NEVER authorize kickstart -k")

        // A stopped job is never a valid restart target. Ordinary retry
        // owns non-destructive startup.
        agent.setJobState(.stopped)
        let stopped = await controller.prepareRestartConfirmation(for: .unresponsive)
        XCTAssertEqual(stopped, .refused(.restartRefusedStateChanged))
        XCTAssertEqual(agent.events, eventsBeforeConfirm)
    }

    /// P0-1: Even without any intervening App requireDaemon or PID change, external
    /// replacement of the control socket on disk invalidates an open managed confirmation.
    @MainActor
    func testPendingManagedConfirmationRefusesWhenControlSocketReplacedExternally() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let agent = AirTTYMockLaunchAgentService(bundled: true, status: .enabled)
        let ipc = ControlledAuthIPCClient()
        let upgradeLocal = NetdNoticeTestFixtures.upgradeRequired(.localNetd)
        ipc.setCachedUpgradeError(upgradeLocal)
        ipc.setRenegotiationResult(.failure(upgradeLocal))
        let controller = netd.controller(client: ipc, launchAgent: agent)
        addTeardownBlock { @MainActor in await controller.shutdown() }

        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: controller.controlSocketPath).deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let sockA = try NetdNoticeTestFixtures.bindUnixSocket(at: controller.controlSocketPath)
        addTeardownBlock { Darwin.close(sockA) }

        _ = await controller.requireDaemon()
        let notice = NetdNotice.restartPending(sessions: nil, featuresLimited: true)
        guard case .ready(let targetForA) = await controller.prepareRestartConfirmation(for: notice) else {
            return XCTFail("Expected ready target for running managed daemon on socket A")
        }

        let stalePath = controller.controlSocketPath + ".old"
        XCTAssertEqual(Darwin.rename(controller.controlSocketPath, stalePath), 0)
        addTeardownBlock { _ = Darwin.unlink(stalePath) }
        let sockB = try NetdNoticeTestFixtures.bindUnixSocket(at: controller.controlSocketPath)
        addTeardownBlock { Darwin.close(sockB) }

        let eventsBeforeConfirm = agent.events
        let outcome15 = await controller.restartNetd(confirmed: targetForA)
        XCTAssertFalse(outcome15)
        XCTAssertEqual(agent.events, eventsBeforeConfirm, "external socket replacement must block kickstart -k")
        XCTAssertEqual(controller.daemonLifecycleFeedback?.kind, .restartRefused)
    }
}
#endif
