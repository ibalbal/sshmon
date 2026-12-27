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

/// Deterministic Direct-track tests for exit-113 recovery transitions (including
/// successful-probe/final-retry approval revocation), confirmed child handoff to
/// launchd after approval, managed readiness publication ordering, and typed
/// lifecycle feedback lifetime semantics.
final class NetdNoticeRecoveryAndFeedbackTests: XCTestCase {
    /// P1-2: Missing-job / exit-113 transition safety across approval revocation
    /// and task cancellation without any unregister capability.
    @MainActor
    func testExit113ApprovalRevocationAndCancellationTransitions() async throws {
        // 1. Approval revoked when missing-job register throws -> fallback to withApp with approval notice.
        let netd1 = try AirTTYFakeNetd()
        addTeardownBlock { try netd1.remove() }
        let revokeOnFail = ScriptedExit113TransitionService(mode: .revokeOnRegisterFailure)
        let controller1 = MeshDaemonController(
            isDemo: false,
            dataRoot: netd1.dataRoot,
            ipcClient: netd1.client,
            defaults: .init(),
            netdURLProvider: { netd1.executable },
            launchAgentController: DaemonLaunchAgentController(service: revokeOnFail),
            startupTimeout: .seconds(5),
            recoveryDelay: AirTTYRecoveryPauses(holding: true).wait
        )
        addTeardownBlock { @MainActor in await controller1.shutdown(stopBackgroundDaemon: true) }
        let ready1 = await controller1.requireDaemon()
        XCTAssertTrue(ready1, controller1.daemonLifecycleFeedback?.message ?? "")
        XCTAssertEqual(controller1.runMode, .withApp)
        XCTAssertEqual(controller1.netdNotices, [.needsBackgroundApproval])
        XCTAssertEqual(revokeOnFail.events, [.register])

        // 2. Approval revoked while missing-job register succeeds -> resolve against authoritative status, fallback without kickstart.
        let netd2 = try AirTTYFakeNetd()
        addTeardownBlock { try netd2.remove() }
        let revokeOnSuccess = ScriptedExit113TransitionService(mode: .revokeOnRegisterSuccess)
        let controller2 = MeshDaemonController(
            isDemo: false,
            dataRoot: netd2.dataRoot,
            ipcClient: netd2.client,
            defaults: .init(),
            netdURLProvider: { netd2.executable },
            launchAgentController: DaemonLaunchAgentController(service: revokeOnSuccess),
            startupTimeout: .seconds(5),
            recoveryDelay: AirTTYRecoveryPauses(holding: true).wait
        )
        addTeardownBlock { @MainActor in await controller2.shutdown(stopBackgroundDaemon: true) }
        let ready2 = await controller2.requireDaemon()
        XCTAssertTrue(ready2, controller2.daemonLifecycleFeedback?.message ?? "")
        XCTAssertEqual(controller2.runMode, .withApp)
        XCTAssertEqual(controller2.netdNotices, [.needsBackgroundApproval])
        XCTAssertEqual(revokeOnSuccess.events, [.register])

    }

    @MainActor
    func testSuspendedLaunchCommandIsCancellable() async throws {
        let cancelService = ScriptedExit113TransitionService(mode: .holdKickstartForCancel)
        let launchAgent = DaemonLaunchAgentController(service: cancelService)
        let task = Task { try await launchAgent.kickstart(restarting: false) }
        try await cancelService.waitForKickstartEntry()
        task.cancel()
        cancelService.releaseKickstart(with: CancellationError())
        let result = await task.result
        guard case .failure(let error) = result else { return XCTFail("Expected cancellation") }
        XCTAssertTrue(error is CancellationError, "Got \(error)")
        XCTAssertEqual(cancelService.events, [.kickstart(restarting: false)])
    }

    @MainActor
    func testConfirmedManagedRestartThroughExit113IsBoundedAndNeverRepeatsDestructiveKickstart() async throws {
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
                if restarting && !jobLoaded.withLock({ $0 }) {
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

        await controller.authenticate(
            isRegister: false,
            username: "ops",
            password: "ValidPassword123",
            totpCode: "",
            deviceName: "MacBook Pro"
        )
        let notice = try XCTUnwrap(controller.lifecycleNotice)
        guard case .ready(let target) = await controller.prepareRestartConfirmation(for: notice) else {
            return XCTFail("Expected ready target for managed incompatible netd")
        }

        jobLoaded.withLock { $0 = false }
        let restarted = await controller.restartNetd(confirmed: target)
        XCTAssertFalse(restarted)
        XCTAssertEqual(agent.kickstarts, [true], "one confirmed attempt, no replay on exit 113")
        XCTAssertEqual(agent.registerCalls, 0)
        XCTAssertTrue(controller.daemonLifecycleFeedback?.isError == true)
    }

    /// P1-3: Confirmed restart of an unresponsive App-owned child after the user
    /// approves background running must hand off to `.managed`, clearing
    /// `.needsBackgroundApproval` and launching NO second App child.
    @MainActor
    func testConfirmedChildRestartHandsOffToManagedAfterBackgroundApprovalGranted() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let agent = AirTTYMockLaunchAgentService(bundled: true, status: .requiresApproval)
        let unresponsivePID = OSAllocatedUnfairLock<Int32?>(initialState: nil)
        let baseClient = netd.client(launchdStartsNetdFor: agent)
        let ipc = MacDaemonLifecycleTests.SequencedUpgradeIPCClient(
            readinessOverride: {
                if let blocked = unresponsivePID.withLock({ $0 }), netd.liveChildPID() == blocked {
                    throw MeshIPCError.daemonUnavailable
                }
                return try await baseClient.readiness(timeout: 1)
            }
        )
        let controller = netd.controller(client: ipc, launchAgent: agent, startupTimeout: .seconds(2))
        addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }

        let initialReady = await controller.requireDaemon()
        XCTAssertTrue(initialReady, controller.daemonLifecycleFeedback?.message ?? "")
        XCTAssertEqual(controller.runMode, .withApp)
        XCTAssertEqual(controller.backgroundNotice, .needsBackgroundApproval)
        let childA = try XCTUnwrap(controller.spawnedDaemon)
        XCTAssertEqual(try netd.launchArguments().count, 1)

        // Child A becomes unresponsive; user opens restart confirmation for A, then approves Login Items.
        unresponsivePID.withLock { $0 = childA.pid }
        let stillResponsive = await controller.requireDaemon()
        XCTAssertFalse(stillResponsive)
        XCTAssertEqual(controller.lifecycleNotice, .unresponsive)
        guard case .ready(let targetForA) = await controller.prepareRestartConfirmation(for: .unresponsive) else {
            return XCTFail("Expected ready target for unresponsive child A")
        }
        agent.setStatus(.enabled)

        // Confirming restart closes child A's pipe; once A exits, runMode hands off to `.managed`.
        let restarted = await controller.restartNetd(confirmed: targetForA)
        XCTAssertTrue(restarted, controller.daemonLifecycleFeedback?.message ?? "")
        XCTAssertEqual(controller.runMode, .managed)
        XCTAssertNil(controller.backgroundNotice, "approval guidance must clear once launchd takes over")
        XCTAssertNil(controller.spawnedDaemon, "must not launch a second App-owned child after approval")
        XCTAssertEqual(try netd.launchArguments().count, 1, "no second child process should be spawned")
        XCTAssertEqual(agent.events, [.kickstart(restarting: false)], "launchd must start managed netd non-destructively")
    }

    /// P1-4: A replacement socket published while the initial status probe is
    /// still suspended must be recognized immediately on the readiness wait
    /// instead of waiting for a third socket and timing out as `.unresponsive`.
    @MainActor
    func testManagedReadinessRecognizesSocketPublishedDuringSuspendedInitialProbe() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let agent = AirTTYMockLaunchAgentService(bundled: true, status: .enabled)
        let gate = NetdStatusRequestGate(maxExpectedRequests: 2)
        let ipc = ControlledAuthIPCClient(statusOverride: gate.nextStatus)
        let controller = netd.controller(client: ipc, launchAgent: agent, startupTimeout: .seconds(3))
        addTeardownBlock { @MainActor in await controller.shutdown() }

        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: controller.controlSocketPath).deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let ensureTask = Task { await controller.requireDaemon() }
        let probe1 = try await gate.nextRequest("initial failing status probe")

        // Replacement publishes its ready socket BEFORE probe1 resumes with failure!
        let publishedSocketFD = try NetdNoticeTestFixtures.bindUnixSocket(at: controller.controlSocketPath)
        addTeardownBlock { Darwin.close(publishedSocketFD) }
        probe1.respond(.failure(MeshIPCError.daemonUnavailable))

        // Readiness watcher MUST fire immediately on the already-published socket and send probe2!
        let probe2 = try await gate.nextRequest("readiness probe against published socket")
        probe2.respond(.success(MeshDaemonStatus(running: true, pid: AirTTYFakeNetd.launchdStatusPID)))

        let ready = try await withAirTTYTestDeadline("managed readiness adopts replacement") {
            await ensureTask.value
        }
        XCTAssertTrue(ready)
        XCTAssertEqual(controller.status.pid, AirTTYFakeNetd.launchdStatusPID)
        XCTAssertNil(controller.lifecycleNotice)
        XCTAssertEqual(gate.requestCount, 2)
    }

    /// P1-3 Failure A + orthogonal operationBanner + controller-level stale-bundle recovery.
    @MainActor
    func testStaleBundleGuidanceSurvivesRepeatedIncompatibleEnsuresAndOperationBannersUntilRecovery() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let agent = AirTTYMockLaunchAgentService(bundled: true, status: .enabled)
        let ipc = ControlledAuthIPCClient()
        let upgradeLocal = NetdNoticeTestFixtures.upgradeRequired(.localNetd)
        ipc.setCachedUpgradeError(upgradeLocal)
        ipc.setRenegotiationResult(.failure(upgradeLocal))
        let controller = netd.controller(client: ipc, launchAgent: agent)
        addTeardownBlock { @MainActor in await controller.shutdown() }

        await controller.authenticate(
            isRegister: false,
            username: "ops",
            password: "ValidPassword123",
            totpCode: "",
            deviceName: "MacBook Pro"
        )
        let notice = NetdNotice.restartPending(sessions: nil, featuresLimited: true)
        guard case .ready(let target) = await controller.prepareRestartConfirmation(for: notice) else {
            return XCTFail("Expected ready target for stale managed daemon")
        }
        let outcome4 = await controller.restartNetd(confirmed: target)
        XCTAssertFalse(outcome4)
        XCTAssertEqual(controller.lifecycleNotice, notice)
        XCTAssertEqual(controller.daemonLifecycleFeedback?.kind, .staleBundleGuidance)
        XCTAssertTrue(controller.daemonLifecycleFeedback?.message.contains("旧版本") == true)
        XCTAssertEqual(agent.kickstarts.filter { $0 }.count, 1)

        let outcome5 = await controller.requireDaemon(silent: true)
        XCTAssertFalse(outcome5)
        XCTAssertEqual(controller.daemonLifecycleFeedback?.kind, .staleBundleGuidance)

        controller.setOperationBanner("请输入登录密码。", isError: true)
        XCTAssertEqual(controller.operationBannerMessage, "请输入登录密码。")
        XCTAssertEqual(controller.daemonLifecycleFeedback?.kind, .staleBundleGuidance)
        controller.clearOperationBanner()
        XCTAssertEqual(controller.operationBannerMessage, "")
        XCTAssertEqual(controller.daemonLifecycleFeedback?.kind, .staleBundleGuidance)

        let recoveredPID = Int(agent.currentRunningPID ?? Int32(AirTTYFakeNetd.launchdStatusPID))
        ipc.setStatusResult(.success(MeshDaemonStatus(running: true, pid: recoveredPID)))
        ipc.setRenegotiationResult(.success(()))
        let outcome6 = await controller.refreshStatusSilently()
        XCTAssertTrue(outcome6)
        XCTAssertNil(controller.lifecycleNotice)
        XCTAssertNil(controller.daemonLifecycleFeedback)
    }

    /// P1-3 Failure B: refusal feedback (`sessionsChanged`) clears immediately
    /// on a subsequent successful restart.
    @MainActor
    func testRestartRefusedFeedbackClearsOnSubsequentSuccessfulRestart() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let agent = AirTTYMockLaunchAgentService(bundled: true, status: .enabled)
        let ipc = ControlledAuthIPCClient()
        let liveSessions = OSAllocatedUnfairLock(initialState: ["s1"])
        ipc.setStatusResult(.success(MeshDaemonStatus(
            running: true,
            pid: AirTTYFakeNetd.launchdStatusPID,
            activePTYCount: 1,
            pendingRestart: MeshPendingRestart(sessions: ["s1"])
        )))
        ipc.setRestartHandler { [weak ipc] confirmed in
            guard confirmed == liveSessions.withLock({ $0 }) else { throw MeshIPCError.sessionsChanged }
            let replacement = agent.replaceRunningJob()
            ipc?.setInstanceID("after-confirmed-restart")
            ipc?.setStatusResult(.success(MeshDaemonStatus(running: true, pid: Int(replacement.pid))))
        }
        let controller = netd.controller(client: ipc, launchAgent: agent)
        addTeardownBlock { @MainActor in await controller.shutdown() }

        let outcome7 = await controller.requireDaemon()
        XCTAssertTrue(outcome7)
        let notice = try XCTUnwrap(controller.netdNotices.first)
        guard case .ready(let target) = await controller.prepareRestartConfirmation(for: notice) else {
            return XCTFail("Expected ready target for session-list restart")
        }

        liveSessions.withLock { $0 = ["s2"] }
        let outcome8 = await controller.restartNetd(confirmed: target)
        XCTAssertFalse(outcome8)
        XCTAssertEqual(controller.daemonLifecycleFeedback?.kind, .restartRefused)

        liveSessions.withLock { $0 = ["s1"] }
        let outcome9 = await controller.restartNetd(confirmed: target)
        XCTAssertTrue(outcome9)
        XCTAssertNil(controller.daemonLifecycleFeedback, "successful restart must clear obsolete refusal feedback")
    }
}
#endif
