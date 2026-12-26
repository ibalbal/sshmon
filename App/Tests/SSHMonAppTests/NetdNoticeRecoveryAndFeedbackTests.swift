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
    /// P1-2: Exit-113 transition safety across failed AND successful probes/final retries.
    @MainActor
    func testExit113ProbeAndFinalRetryApprovalRevocationAndCancellation() async throws {
        // 1. Approval revoked when non-destructive probe throws 113 -> skip unregister, fallback.
        let revokeOnProbeFail = ScriptedExit113TransitionService(mode: .revokeOnProbeFailure)
        let probeFailResult = await DaemonLaunchAgentController(service: revokeOnProbeFail).startDetailed()
        XCTAssertEqual(probeFailResult, .fallbackToApp(status: .requiresApproval, reason: nil))
        XCTAssertEqual(revokeOnProbeFail.events, [.kickstart(restarting: false), .register, .kickstart(restarting: false)])

        // 2. Approval revoked while non-destructive probe SUCCEEDS -> resolve against authoritative status, fallback.
        let revokeOnProbeSuccess = ScriptedExit113TransitionService(mode: .revokeOnProbeSuccess)
        let probeSuccessResult = await DaemonLaunchAgentController(service: revokeOnProbeSuccess).startDetailed()
        XCTAssertEqual(probeSuccessResult, .fallbackToApp(status: .requiresApproval, reason: nil))
        XCTAssertEqual(revokeOnProbeSuccess.events, [.kickstart(restarting: false), .register, .kickstart(restarting: false)])

        // 3. Task cancelled while non-destructive probe is suspended -> skip unregister, return .cancelled.
        let cancelOnProbe = ScriptedExit113TransitionService(mode: .holdProbeForCancel)
        let cancelController = DaemonLaunchAgentController(service: cancelOnProbe)
        let task = Task { await cancelController.startDetailed() }
        try await cancelOnProbe.waitForProbeEntry()
        task.cancel()
        cancelOnProbe.releaseProbe(with: AirTTYLaunchAgentStartError.exitCode(113))
        let cancelResult = try await withAirTTYTestDeadline("cancelled probe completes") { await task.value }
        XCTAssertEqual(cancelResult, .cancelled)
        XCTAssertEqual(cancelOnProbe.events, [.kickstart(restarting: false), .register, .kickstart(restarting: false)])

        // 4. Approval revoked during failing final retry -> fallback.
        let revokeOnFinalFail = ScriptedExit113TransitionService(mode: .revokeOnFinalRetryFailure)
        let finalFailResult = await DaemonLaunchAgentController(service: revokeOnFinalFail).startDetailed()
        XCTAssertEqual(finalFailResult, .fallbackToApp(status: .requiresApproval, reason: nil))
        XCTAssertEqual(revokeOnFinalFail.events, [.kickstart(restarting: false), .register, .kickstart(restarting: false)])

        // 5. Approval revoked while final retry SUCCEEDS -> fallback instead of reporting `.started`.
        let revokeOnFinalSuccess = ScriptedExit113TransitionService(mode: .revokeOnFinalRetrySuccess)
        let finalSuccessResult = await DaemonLaunchAgentController(service: revokeOnFinalSuccess).startDetailed()
        XCTAssertEqual(finalSuccessResult, .fallbackToApp(status: .requiresApproval, reason: nil))
        XCTAssertEqual(revokeOnFinalSuccess.events, [.kickstart(restarting: false), .register, .kickstart(restarting: false)])
    }

    @MainActor
    func testConfirmedManagedRestartThroughExit113UsesNonDestructiveStart() async throws {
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
        ipc.setStatusResult(.success(MeshDaemonStatus(running: true, pid: 1139)))
        ipc.setRenegotiationResult(.success(()))
        let restarted = await controller.restartNetd(confirmed: target)
        XCTAssertTrue(restarted, controller.daemonLifecycleFeedback?.message ?? "")
        XCTAssertEqual(
            agent.events,
            [.kickstart(restarting: false), .kickstart(restarting: true), .register, .kickstart(restarting: false)]
        )
        XCTAssertNil(controller.lifecycleNotice)
        XCTAssertNil(controller.daemonLifecycleFeedback)
        XCTAssertEqual(controller.status.pid, 1139)
    }

    /// P1-3: Confirmed restart of an unresponsive App-owned child after the user
    /// approves background running must hand off to `.managed` via `resolveRunMode()`,
    /// clearing `.needsBackgroundApproval` and launching NO second App child.
    @MainActor
    func testConfirmedChildRestartHandsOffToManagedAfterBackgroundApprovalGranted() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let agent = AirTTYMockLaunchAgentService(bundled: true, status: .requiresApproval)
        let ipc = netd.client(launchdStartsNetdFor: agent)
        let controller = netd.controller(client: ipc, launchAgent: agent)
        addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }

        let initialReady = await controller.ensureDaemonRunningIfNeeded()
        XCTAssertTrue(initialReady, controller.daemonLifecycleFeedback?.message ?? "")
        XCTAssertEqual(controller.runMode, .withApp)
        XCTAssertEqual(controller.backgroundNotice, .needsBackgroundApproval)
        XCTAssertNotNil(controller.spawnedDaemon)
        XCTAssertEqual(try netd.launchArguments().count, 1)

        // Child A becomes unresponsive; user opens restart confirmation for A, then approves Login Items.
        controller.recordLifecycleNotice(.unresponsive)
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
        let ensureTask = Task { await controller.ensureDaemonRunningIfNeeded() }
        let probe1 = try await gate.nextRequest("initial failing status probe")

        // Replacement publishes its ready socket BEFORE probe1 resumes with failure!
        let publishedSocketFD = try NetdNoticeTestFixtures.bindUnixSocket(at: controller.controlSocketPath)
        addTeardownBlock { Darwin.close(publishedSocketFD) }
        probe1.respond(.failure(MeshIPCError.daemonUnavailable))

        // Readiness watcher MUST fire immediately on the already-published socket and send probe2!
        let probe2 = try await gate.nextRequest("readiness probe against published socket")
        probe2.respond(.success(MeshDaemonStatus(running: true, pid: 2201)))

        let ready = try await withAirTTYTestDeadline("managed readiness adopts replacement") {
            await ensureTask.value
        }
        XCTAssertTrue(ready)
        XCTAssertEqual(controller.status.pid, 2201)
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
        XCTAssertEqual(agent.events, [.kickstart(restarting: false), .kickstart(restarting: true)])

        let outcome5 = await controller.ensureDaemonRunningIfNeeded(silent: true)
        XCTAssertFalse(outcome5)
        XCTAssertEqual(controller.daemonLifecycleFeedback?.kind, .staleBundleGuidance)

        controller.setOperationBanner("请输入登录密码。", isError: true)
        XCTAssertEqual(controller.operationBannerMessage, "请输入登录密码。")
        XCTAssertEqual(controller.daemonLifecycleFeedback?.kind, .staleBundleGuidance)
        controller.clearOperationBanner()
        XCTAssertEqual(controller.operationBannerMessage, "")
        XCTAssertEqual(controller.daemonLifecycleFeedback?.kind, .staleBundleGuidance)

        ipc.setStatusResult(.success(MeshDaemonStatus(running: true, pid: 1200)))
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
        ipc.setStatusResult(.success(MeshDaemonStatus(running: true, activePTYCount: 1, pendingRestart: MeshPendingRestart(sessions: ["s1"]))))
        ipc.setRestartHandler { confirmed in
            guard confirmed == liveSessions.withLock({ $0 }) else { throw MeshIPCError.sessionsChanged }
        }
        let controller = netd.controller(client: ipc, launchAgent: agent)
        addTeardownBlock { @MainActor in await controller.shutdown() }

        let outcome7 = await controller.ensureDaemonRunningIfNeeded()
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
