import SSHMonShared
#if !SSHMON_MAS
import Foundation
import os
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

/// `SMAppService` reports `.notFound` for an agent that was never registered.
/// That status still has to register; only an enabled agent, or one waiting
/// for the user's approval, is left alone.
extension MacDaemonLifecycleTests {
    @MainActor
    func testBundledNotFoundAgentRegistersOnceAndReusesStatus() async throws {
        let enabled = AirTTYMockLaunchAgentService(bundled: true, status: .notFound, statusAfterRegister: .enabled)
        let registered = DaemonLaunchAgentController(service: enabled)
        let initialStatus = await registered.currentStatus()
        XCTAssertEqual(initialStatus, .notFound)
        try await registered.register()
        let afterRegister = await registered.currentStatus()
        XCTAssertEqual(afterRegister, .enabled)
        XCTAssertEqual(enabled.registerCalls, 1)

        let denied = AirTTYMockLaunchAgentService(
            bundled: true, status: .notFound,
            registerError: NSError(domain: "SMAppService", code: 1, userInfo: [NSLocalizedDescriptionKey: "Operation not permitted"])
        )
        let failing = DaemonLaunchAgentController(service: denied)
        do {
            try await failing.register()
            XCTFail("Expected register() to throw")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Operation not permitted")
        }
        XCTAssertEqual(denied.registerCalls, 1)
        let stillNotFound = await failing.currentStatus()
        XCTAssertEqual(stillNotFound, .notFound)
    }

    /// A never-registered bundled agent becomes launchd's netd.
    @MainActor
    func testNotFoundAgentRegistersAndRunsManaged() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let agent = AirTTYMockLaunchAgentService(
            bundled: true,
            status: .notFound,
            statusAfterRegister: .enabled,
            initialJobState: .stopped
        )
        let controller = netd.controller(
            client: netd.client(launchdStartsNetdFor: agent),
            launchAgent: agent
        )
        addTeardownBlock { @MainActor in await controller.shutdown() }

        let ready = await controller.requireDaemon()
        XCTAssertTrue(ready, controller.daemonLifecycleFeedback?.message ?? "")
        XCTAssertEqual(agent.registerCalls, 1)
        let currentStatus = await controller.launchAgentController.currentStatus()
        XCTAssertEqual(currentStatus, .enabled)
        XCTAssertEqual(controller.runMode, .managed)
        XCTAssertEqual(controller.status.pid, AirTTYFakeNetd.launchdStatusPID)
        XCTAssertEqual(controller.netdNotices, [])
        XCTAssertEqual(agent.kickstarts, [false])
        XCTAssertNil(controller.spawnedDaemon)
        XCTAssertEqual(try netd.launchArguments(), [])

        let again = await controller.requireDaemon()
        XCTAssertTrue(again, controller.daemonLifecycleFeedback?.message ?? "")
        XCTAssertEqual(agent.registerCalls, 1, "an enabled agent is not registered again")
        XCTAssertEqual(agent.kickstarts, [false], "an already answering launchd netd is not kickstarted again")
        XCTAssertEqual(controller.runMode, .managed)
    }

    /// Registration that lands on approval runs with the App and shows the approval notice.
    /// The next requireDaemon sees `.requiresApproval` and does not register again.
    @MainActor
    func testNotFoundAgentRegistersIntoApprovalAndDoesNotRegisterAgain() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let agent = AirTTYMockLaunchAgentService(bundled: true, status: .notFound, statusAfterRegister: .requiresApproval)
        let controller = netd.controller(launchAgent: agent)
        addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }

        let ready = await controller.requireDaemon()
        XCTAssertTrue(ready, controller.daemonLifecycleFeedback?.message ?? "")
        XCTAssertEqual(agent.registerCalls, 1)
        let currentStatus = await controller.launchAgentController.currentStatus()
        XCTAssertEqual(currentStatus, .requiresApproval)
        XCTAssertEqual(controller.runMode, .withApp)
        XCTAssertNotNil(controller.spawnedDaemon)
        XCTAssertEqual(agent.kickstarts, [])
        XCTAssertEqual(controller.netdNotices, [.needsBackgroundApproval])
        XCTAssertEqual(controller.netdNotices.first?.message, "允许 AirTTY 在后台运行，退出 App 后也能保留本机会话。")

        let again = await controller.requireDaemon()
        XCTAssertTrue(again, controller.daemonLifecycleFeedback?.message ?? "")
        XCTAssertEqual(agent.registerCalls, 1, "approval already pending is not registered again")
        XCTAssertEqual(controller.runMode, .withApp)
        XCTAssertEqual(controller.netdNotices, [.needsBackgroundApproval])
    }

    /// An agent already waiting for approval is not registered on the first requireDaemon, or the next.
    @MainActor
    func testRequiresApprovalDoesNotRegisterAgain() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let agent = AirTTYMockLaunchAgentService(bundled: true, status: .requiresApproval)
        let controller = netd.controller(launchAgent: agent)
        addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }

        let ready = await controller.requireDaemon()
        XCTAssertTrue(ready, controller.daemonLifecycleFeedback?.message ?? "")
        XCTAssertEqual(agent.registerCalls, 0)
        XCTAssertEqual(controller.runMode, .withApp)
        XCTAssertEqual(controller.netdNotices, [.needsBackgroundApproval])
        XCTAssertNotNil(controller.spawnedDaemon)

        let again = await controller.requireDaemon()
        XCTAssertTrue(again, controller.daemonLifecycleFeedback?.message ?? "")
        XCTAssertEqual(agent.registerCalls, 0)
        XCTAssertEqual(controller.runMode, .withApp)
    }

    /// A `.notFound` registration that throws shows the system's text, and Retry registers again.
    @MainActor
    func testNotFoundRegistrationFailureShowsTheSystemErrorAndRetryRegistersAgain() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let agent = AirTTYMockLaunchAgentService(
            bundled: true, status: .notFound, statusAfterRegister: .enabled,
            registerError: NSError(domain: "SMAppService", code: 1, userInfo: [NSLocalizedDescriptionKey: "Operation not permitted"])
        )
        let controller = netd.controller(client: netd.client(launchdStartsNetdFor: agent), launchAgent: agent)
        addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }

        let ready = await controller.requireDaemon()
        XCTAssertTrue(ready, controller.daemonLifecycleFeedback?.message ?? "")
        XCTAssertEqual(controller.runMode, .withApp)
        XCTAssertEqual(agent.registerCalls, 1)
        XCTAssertEqual(controller.netdNotices, [.backgroundUnavailable(reason: .external("Operation not permitted"))])
        XCTAssertEqual(controller.netdNotices.first?.message, "无法启用后台运行：Operation not permitted")
        let notice = try XCTUnwrap(controller.netdNotices.first)
        XCTAssertEqual(controller.action(for: notice), .retryBackgroundRegistration)
        XCTAssertEqual(controller.action(for: notice)?.title, "重试")

        agent.setRegisterError(nil)
        let retried = await controller.retryBackgroundRegistration()
        XCTAssertTrue(retried, controller.daemonLifecycleFeedback?.message ?? "")
        XCTAssertEqual(agent.registerCalls, 2)
        let currentStatus = await controller.launchAgentController.currentStatus()
        XCTAssertEqual(currentStatus, .enabled)
        XCTAssertEqual(controller.runMode, .managed, "the idle child made way for launchd's netd")
        XCTAssertNil(controller.spawnedDaemon)
        XCTAssertEqual(controller.netdNotices, [])
    }

    /// Missing job (or kickstart exit 113) while BTM still reports `.enabled`:
    /// re-submits via `register()` once without ever unregistering, then starts
    /// non-destructively and verifies launchd ownership.
    @MainActor
    func testKickstartExit113ResubmitsViaRegisterAndRecoversManagedMode() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let registered = OSAllocatedUnfairLock(initialState: false)
        let agent = AirTTYMockLaunchAgentService(
            bundled: true,
            status: .enabled,
            statusAfterRegister: .enabled,
            initialJobState: .stopped,
            registerHandler: { _ in
                registered.withLock { $0 = true }
                return .enabled
            },
            jobStateHandler: { _ in
                registered.withLock { $0 }
                    ? .running(.init(pid: Int32(AirTTYFakeNetd.launchdStatusPID), startSeconds: 1, startMicroseconds: 0))
                    : .stopped
            },
            kickstartHandler: { _, attempt in
                if attempt == 1 {
                    throw AirTTYLaunchAgentStartError.exitCode(AirTTYLaunchAgentStartError.serviceNotFoundExitCode)
                }
            }
        )
        let controller = netd.controller(
            client: SequencedUpgradeIPCClient(statuses: []) {
                guard registered.withLock({ $0 }) else { throw MeshIPCError.daemonUnavailable }
                return MeshDaemonStatus(running: true, pid: AirTTYFakeNetd.launchdStatusPID)
            },
            launchAgent: agent
        )
        addTeardownBlock { @MainActor in await controller.shutdown() }

        let ready = await controller.requireDaemon()
        XCTAssertTrue(ready, controller.daemonLifecycleFeedback?.message ?? "")
        XCTAssertEqual(controller.runMode, .managed)
        XCTAssertEqual(controller.status.pid, AirTTYFakeNetd.launchdStatusPID)
        XCTAssertEqual(agent.events, [.kickstart(restarting: false), .register])
        XCTAssertEqual(controller.netdNotices, [])
        XCTAssertNil(controller.daemonLifecycleFeedback)
    }

    /// Exit 113 / missing job where direct `register()` throws (stale BTM record):
    /// registration repair has zero `unregister` capability, so the App falls back
    /// to `.withApp` once and keeps the user working with the background notice.
    @MainActor
    func testKickstartExit113NeverUnregistersAndFallsBackToWithAppWhenReregisterFails() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let agent = AirTTYMockLaunchAgentService(
            bundled: true,
            status: .enabled,
            initialJobState: .missing,
            autoAdvanceJobOnKickstart: false,
            registerHandler: { _ in
                throw NSError(domain: "SMAppService", code: 1, userInfo: [NSLocalizedDescriptionKey: "Service already registered"])
            },
            kickstartError: AirTTYLaunchAgentStartError.exitCode(AirTTYLaunchAgentStartError.serviceNotFoundExitCode)
        )
        let controller = netd.controller(launchAgent: agent)
        addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }

        let ready = await controller.requireDaemon()
        XCTAssertTrue(ready, controller.daemonLifecycleFeedback?.message ?? "")
        XCTAssertEqual(controller.runMode, .withApp)
        XCTAssertNotNil(controller.spawnedDaemon)
        XCTAssertEqual(agent.registerCalls, 1)
        XCTAssertFalse(agent.kickstarts.contains(true), "no destructive -k kickstart")
        XCTAssertEqual(try netd.launchArguments().count, 1)
        XCTAssertFalse(controller.netdNotices.isEmpty, "managed limitation stays visible")
    }

    /// If another process restored the job concurrently and it answers readiness,
    /// the App adopts the running launchd netd without launching a child.
    @MainActor
    func testMissingJobRestoredConcurrentlyAdoptsManagedNetdWithoutSpawningChild() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let restored = OSAllocatedUnfairLock(initialState: false)
        let launchdPID = Int32(AirTTYFakeNetd.launchdStatusPID)
        let agent = AirTTYMockLaunchAgentService(
            bundled: true,
            status: .enabled,
            initialJobState: .missing,
            registerHandler: { _ in
                restored.withLock { $0 = true }
                throw NSError(domain: "SMAppService", code: 1, userInfo: [NSLocalizedDescriptionKey: "Service already registered"])
            },
            jobStateHandler: { _ in
                if restored.withLock({ $0 }) {
                    return .running(DaemonLaunchAgentJobIdentity(pid: launchdPID, startSeconds: 5, startMicroseconds: 0))
                }
                return .missing
            }
        )
        let ipc = SequencedUpgradeIPCClient(
            readinessOverride: {
                guard restored.withLock({ $0 }) else { throw MeshIPCError.daemonUnavailable }
                return MeshDaemonReadiness(
                    status: MeshDaemonStatus(running: true, pid: Int(launchdPID)),
                    instanceID: "launchd-\(launchdPID)"
                )
            }
        )
        let controller = netd.controller(client: ipc, launchAgent: agent)
        addTeardownBlock { @MainActor in await controller.shutdown() }

        let ready = await controller.requireDaemon()
        XCTAssertTrue(ready, controller.daemonLifecycleFeedback?.message ?? "")
        XCTAssertEqual(controller.runMode, .managed)
        XCTAssertEqual(controller.status.pid, Int(launchdPID))
        XCTAssertNil(controller.spawnedDaemon)
        XCTAssertEqual(try netd.launchArguments(), [])
    }

    /// Missing job where re-submission moves the agent into `.requiresApproval`:
    /// immediately falls back to `.withApp`, spawns the bundled child netd once,
    /// and exposes `.needsBackgroundApproval` without looping on 113.
    @MainActor
    func testKickstartExit113FallingBackToRequiresApprovalSwitchesToWithAppAndShowsNotice() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let agent = AirTTYMockLaunchAgentService(
            bundled: true,
            status: .enabled,
            initialJobState: .missing,
            registerHandler: { _ in .requiresApproval },
            kickstartError: AirTTYLaunchAgentStartError.exitCode(AirTTYLaunchAgentStartError.serviceNotFoundExitCode)
        )
        let controller = netd.controller(launchAgent: agent)
        addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }

        let ready = await controller.requireDaemon()
        XCTAssertTrue(ready, controller.daemonLifecycleFeedback?.message ?? "")
        XCTAssertEqual(controller.runMode, .withApp)
        XCTAssertNotNil(controller.spawnedDaemon)
        XCTAssertEqual(agent.registerCalls, 1)
        XCTAssertEqual(controller.netdNotices, [.needsBackgroundApproval])
        XCTAssertNil(controller.daemonLifecycleFeedback)
    }

    /// Exit 113 where approval was revoked during the initial kickstart falls
    /// back directly to `.withApp` without calling `register()`.
    @MainActor
    func testKickstartExit113WhenApprovalRevokedSkipsRegistrationAndFallsBack() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let revokedService = RevokingLaunchAgentService()
        let controller = MeshDaemonController(
            isDemo: false,
            dataRoot: netd.dataRoot,
            ipcClient: netd.client,
            defaults: .init(),
            netdURLProvider: { netd.executable },
            launchAgentController: DaemonLaunchAgentController(service: revokedService),
            startupTimeout: .seconds(5),
            recoveryDelay: AirTTYRecoveryPauses(holding: true).wait
        )
        addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }

        let ready = await controller.requireDaemon()
        XCTAssertTrue(ready, controller.daemonLifecycleFeedback?.message ?? "")
        XCTAssertEqual(controller.runMode, .withApp)
        XCTAssertNotNil(controller.spawnedDaemon)
        XCTAssertEqual(revokedService.registerCalls, 0)
        XCTAssertEqual(controller.netdNotices, [.needsBackgroundApproval])
    }

    /// Confirmed `restart` refuses destructive `-k` when launchd reports `.missing`,
    /// and `DaemonLaunchAgentController.kickstart(restarting: true)` surfaces exit 113 directly.
    @MainActor
    func testRestartRefusesMissingJobAndKickstartSurfacesExit113Directly() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let agent = AirTTYMockLaunchAgentService(
            bundled: true,
            status: .enabled,
            initialJobState: .missing,
            kickstartError: AirTTYLaunchAgentStartError.exitCode(AirTTYLaunchAgentStartError.serviceNotFoundExitCode)
        )
        let launchAgent = DaemonLaunchAgentController(service: agent)
        do {
            try await launchAgent.kickstart(restarting: true)
            XCTFail("Expected exit 113")
        } catch let error as AirTTYLaunchAgentStartError {
            XCTAssertTrue(error.isServiceNotFound)
        }
        XCTAssertEqual(agent.events, [.kickstart(restarting: true)], "controller does not embed retry or unregister policy")
    }

    /// Exit 113 where the bounded re-submission still fails 113 stays strictly
    /// bounded (no loop) and falls back to `.withApp` when a bundled helper exists,
    /// or surfaces a clear non-empty error when no helper can run.
    @MainActor
    func testKickstartExit113RetryBoundPreventsLoopAndSurfacesBannerWhenHelperUnavailable() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let missingHelper = netd.root.appendingPathComponent("missing-sshmon-netd")
        let agent = AirTTYMockLaunchAgentService(
            bundled: true,
            status: .enabled,
            statusAfterRegister: .enabled,
            initialJobState: .stopped,
            autoAdvanceJobOnKickstart: false,
            kickstartError: AirTTYLaunchAgentStartError.exitCode(AirTTYLaunchAgentStartError.serviceNotFoundExitCode)
        )
        let controller = MeshDaemonController(
            isDemo: false,
            dataRoot: netd.dataRoot,
            ipcClient: SequencedUpgradeIPCClient(statuses: []) { throw MeshIPCError.daemonUnavailable },
            defaults: .init(),
            netdURLProvider: { missingHelper },
            launchAgentController: DaemonLaunchAgentController(service: agent),
            startupTimeout: .milliseconds(500),
            recoveryDelay: AirTTYRecoveryPauses(holding: true).wait
        )
        addTeardownBlock { @MainActor in await controller.shutdown() }

        let ready = await controller.requireDaemon()
        XCTAssertFalse(ready)
        XCTAssertLessThanOrEqual(agent.registerCalls, 1)
        XCTAssertLessThanOrEqual(agent.kickstarts.count, 1)
        XCTAssertFalse(agent.kickstarts.contains(true))
        XCTAssertEqual(controller.daemonLifecycleFeedback?.kind, .daemonError)
        XCTAssertTrue(controller.daemonLifecycleFeedback?.isError == true)
        let message = controller.daemonLifecycleFeedback?.message ?? ""
        XCTAssertFalse(message.isEmpty)
        XCTAssertFalse(message.contains("无法启动后台服务：无法启动后台服务"), message)
    }

    /// Non-113 kickstart errors never trigger speculative `register()`.
    @MainActor
    func testNon113KickstartFailureDoesNotReregister() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let agent = AirTTYMockLaunchAgentService(
            bundled: true,
            status: .enabled,
            initialJobState: .stopped,
            autoAdvanceJobOnKickstart: false,
            kickstartError: AirTTYLaunchAgentStartError.exitCode(1)
        )
        let controller = netd.controller(launchAgent: agent, startupTimeout: .milliseconds(500))
        addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }

        let ready = await controller.requireDaemon()
        XCTAssertEqual(agent.registerCalls, 0, "non-113 kickstart failure must not speculatively register")
        XCTAssertEqual(agent.kickstarts, [false])
        if ready {
            XCTAssertEqual(controller.runMode, .withApp)
        } else {
            XCTAssertTrue(controller.daemonLifecycleFeedback?.isError == true)
        }
    }
}

private final class RevokingLaunchAgentService: DaemonLaunchAgentServicing, @unchecked Sendable {
    let plistName = DaemonLaunchAgentController.defaultPlistName
    let isPlistBundled = true
    private let state = OSAllocatedUnfairLock(initialState: (status: DaemonLaunchAgentStatus.enabled, reg: 0))

    var registerCalls: Int { state.withLock { $0.reg } }

    func currentStatus() -> DaemonLaunchAgentStatus { state.withLock { $0.status } }
    func matchesPeer(_ pid: Int32, expected: DaemonLaunchAgentJobIdentity) -> Bool {
        false
    }
    func currentJobState() async -> DaemonLaunchAgentJobState { .stopped }
    func register() throws { state.withLock { $0.reg += 1 } }
    func openLoginItemsSettings() {}

    func kickstart(restarting: Bool) async throws {
        state.withLock { $0.status = .requiresApproval }
        throw AirTTYLaunchAgentStartError.exitCode(AirTTYLaunchAgentStartError.serviceNotFoundExitCode)
    }
}
#endif
