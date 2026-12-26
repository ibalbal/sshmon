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
/// identity refusal, stopped-job non-destructive start, and `launchctl print`
/// parser verification).
final class NetdNoticeRestartAndFeedbackTests: XCTestCase {
    @MainActor
    func testPendingChildRestartConfirmationRefusesAfterChildReplacedByRecovery() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let controller = netd.controller()
        addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }

        let started = await controller.ensureDaemonRunningIfNeeded()
        XCTAssertTrue(started, controller.daemonLifecycleFeedback?.message ?? "")
        let childA = try XCTUnwrap(controller.spawnedDaemon)

        controller.recordLifecycleNotice(.unresponsive)
        guard case .ready(let targetForA) = await controller.prepareRestartConfirmation(for: .unresponsive) else {
            return XCTFail("Expected ready confirmation target for child A")
        }

        try netd.exit(with: AirTTYDaemonExit.binaryReplaced.code)
        try await waitForAirTTYTerminalState("child B replaced child A") {
            controller.spawnedDaemon.map { $0 !== childA && controller.daemonRecoveryTask == nil } ?? false
        }
        let childB = try XCTUnwrap(controller.spawnedDaemon)

        controller.recordLifecycleNotice(.unresponsive)
        let restarted = await controller.restartNetd(confirmed: targetForA)
        XCTAssertFalse(restarted)
        XCTAssertTrue(controller.spawnedDaemon === childB, "stale confirmation for child A must NEVER terminate child B")
        XCTAssertTrue(childB.isRunning)
        XCTAssertEqual(controller.daemonLifecycleFeedback?.kind, .restartRefused)
    }

    /// P0-1: Managed daemon A -> exit 113 recovery starts incompatible replacement B ->
    /// confirming A's target MUST refuse with ZERO destructive `kickstart -k` against B.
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

        let outcome10 = await controller.ensureDaemonRunningIfNeeded()
        XCTAssertFalse(outcome10)
        let notice = NetdNotice.restartPending(sessions: nil, featuresLimited: true)
        guard case .ready(let targetForA) = await controller.prepareRestartConfirmation(for: notice) else {
            return XCTFail("Expected ready target for running managed daemon A")
        }

        jobLoaded.withLock { $0 = false }
        agent.replaceRunningJob()
        let outcome11 = await controller.ensureDaemonRunningIfNeeded(silent: true)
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

        let outcome12 = await controller.ensureDaemonRunningIfNeeded()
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

        // Case 3: Job confirmed `.stopped` (no running process) -> non-destructive start only (no `-k`).
        agent.setJobState(.stopped)
        guard case .ready(let stoppedTarget) = await controller.prepareRestartConfirmation(for: .unresponsive) else {
            return XCTFail("Expected non-destructive start target for confirmed stopped job")
        }
        XCTAssertFalse(stoppedTarget.isDestructive, "confirmed stopped job confirmation must be non-destructive")
        XCTAssertEqual(stoppedTarget.dialogTitle, "立即启动 AirTTY 后台服务？")
        XCTAssertEqual(stoppedTarget.confirmButtonTitle, "立即启动")
        XCTAssertEqual(stoppedTarget.confirmation, "将启动 AirTTY 后台服务，不会中断现有本机会话。")
        ipc.setStatusResult(.success(MeshDaemonStatus(running: true, pid: 1400)))
        let outcome14 = await controller.restartNetd(confirmed: stoppedTarget)
        XCTAssertTrue(outcome14)
        XCTAssertFalse(agent.kickstarts.contains(true), "confirmed stopped job must NEVER send destructive kickstart -k")
        XCTAssertEqual(agent.events, [.kickstart(restarting: false), .kickstart(restarting: false)])
    }

    /// P0-1: Even without any intervening App ensure or PID change, external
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

        _ = await controller.ensureDaemonRunningIfNeeded()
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

    func testLaunchctlPrintParserDistinguishesRunningStoppedAndIndeterminateStates() {
        let runningOutput = """
        gui/501/com.airtty.netd = {
            active count = 1
            state = running
            pid = 4242
        }
        """
        XCTAssertEqual(
            SystemDaemonLaunchAgentService.parseLaunchctlPrintJobState(stdout: runningOutput) { pid in
                pid == 4242 ? (1_700_000_000, 123_456) : nil
            },
            .running(DaemonLaunchAgentJobIdentity(pid: 4242, startSeconds: 1_700_000_000, startMicroseconds: 123_456))
        )
        XCTAssertEqual(
            SystemDaemonLaunchAgentService.parseLaunchctlPrintJobState(stdout: runningOutput) { _ in nil },
            .indeterminate,
            "missing proc_pidinfo start time must never fabricate an identity"
        )
        let stoppedOutput = """
        gui/501/com.airtty.netd = {
            active count = 0
            state = not running
        }
        """
        XCTAssertEqual(
            SystemDaemonLaunchAgentService.parseLaunchctlPrintJobState(stdout: stoppedOutput) { _ in nil },
            .stopped
        )
        XCTAssertEqual(
            SystemDaemonLaunchAgentService.parseLaunchctlPrintJobState(stdout: "unexpected error output") { _ in nil },
            .indeterminate
        )
    }
}
#endif
