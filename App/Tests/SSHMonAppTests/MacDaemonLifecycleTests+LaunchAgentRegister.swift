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
    func testEnsureRegisteredTreatsBundledNotFoundAsNeedingRegistration() throws {
        let enabled = AirTTYMockLaunchAgentService(bundled: true, status: .notFound, statusAfterRegister: .enabled)
        let registered = DaemonLaunchAgentController(service: enabled)
        XCTAssertEqual(try registered.ensureRegistered(), .enabled)
        XCTAssertEqual(enabled.registerCalls, 1)
        XCTAssertNil(registered.lastFailure)
        XCTAssertEqual(try registered.ensureRegistered(), .enabled)
        XCTAssertEqual(enabled.registerCalls, 1, "an enabled agent is not registered again")

        let approval = AirTTYMockLaunchAgentService(bundled: true, status: .notFound, statusAfterRegister: .requiresApproval)
        let pending = DaemonLaunchAgentController(service: approval)
        XCTAssertEqual(try pending.ensureRegistered(), .requiresApproval)
        XCTAssertEqual(approval.registerCalls, 1)
        XCTAssertEqual(try pending.ensureRegistered(), .requiresApproval)
        XCTAssertEqual(approval.registerCalls, 1, "approval already pending is not registered again")

        let waiting = AirTTYMockLaunchAgentService(bundled: true, status: .requiresApproval)
        let alreadyWaiting = DaemonLaunchAgentController(service: waiting)
        XCTAssertEqual(try alreadyWaiting.ensureRegistered(), .requiresApproval)
        XCTAssertEqual(try alreadyWaiting.ensureRegistered(), .requiresApproval)
        XCTAssertEqual(waiting.registerCalls, 0)

        let denied = AirTTYMockLaunchAgentService(
            bundled: true, status: .notFound,
            registerError: NSError(domain: "SMAppService", code: 1, userInfo: [NSLocalizedDescriptionKey: "Operation not permitted"])
        )
        let failing = DaemonLaunchAgentController(service: denied)
        XCTAssertThrowsError(try failing.ensureRegistered()) { error in
            XCTAssertEqual(error.localizedDescription, "Operation not permitted")
        }
        XCTAssertEqual(failing.lastFailure, .external("Operation not permitted"))
        XCTAssertEqual(denied.registerCalls, 1)
        XCTAssertEqual(failing.status, .notFound)
    }

    /// A never-registered bundled agent becomes launchd's netd.
    @MainActor
    func testNotFoundAgentRegistersAndRunsManaged() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let agent = AirTTYMockLaunchAgentService(bundled: true, status: .notFound, statusAfterRegister: .enabled)
        let controller = netd.controller(
            client: SequencedUpgradeIPCClient(statuses: [MeshDaemonStatus(running: true, pid: 7)]),
            launchAgent: agent
        )
        addTeardownBlock { @MainActor in await controller.shutdown() }

        let ready = await controller.ensureDaemonRunningIfNeeded()
        XCTAssertTrue(ready, controller.daemonLifecycleFeedback?.message ?? "")
        XCTAssertEqual(agent.registerCalls, 1)
        XCTAssertEqual(controller.launchAgentController.status, .enabled)
        XCTAssertEqual(controller.runMode, .managed)
        XCTAssertEqual(controller.netdNotices, [])
        XCTAssertEqual(agent.kickstarts, [false])
        XCTAssertNil(controller.spawnedDaemon)
        XCTAssertEqual(try netd.launchArguments(), [])

        let again = await controller.ensureDaemonRunningIfNeeded()
        XCTAssertTrue(again, controller.daemonLifecycleFeedback?.message ?? "")
        XCTAssertEqual(agent.registerCalls, 1, "an enabled agent is not registered again")
        XCTAssertEqual(controller.runMode, .managed)
    }

    /// Registration that lands on approval runs with the App and shows the approval notice.
    /// The next ensure sees `.requiresApproval` and does not register again.
    @MainActor
    func testNotFoundAgentRegistersIntoApprovalAndDoesNotRegisterAgain() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let agent = AirTTYMockLaunchAgentService(bundled: true, status: .notFound, statusAfterRegister: .requiresApproval)
        let controller = netd.controller(launchAgent: agent)
        addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }

        let ready = await controller.ensureDaemonRunningIfNeeded()
        XCTAssertTrue(ready, controller.daemonLifecycleFeedback?.message ?? "")
        XCTAssertEqual(agent.registerCalls, 1)
        XCTAssertEqual(controller.launchAgentController.status, .requiresApproval)
        XCTAssertEqual(controller.runMode, .withApp)
        XCTAssertNotNil(controller.spawnedDaemon)
        XCTAssertEqual(agent.kickstarts, [])
        XCTAssertEqual(controller.netdNotices, [.needsBackgroundApproval])
        XCTAssertEqual(controller.netdNotices.first?.message, "允许 AirTTY 在后台运行，退出 App 后也能保留本机会话。")

        let again = await controller.ensureDaemonRunningIfNeeded()
        XCTAssertTrue(again, controller.daemonLifecycleFeedback?.message ?? "")
        XCTAssertEqual(agent.registerCalls, 1, "approval already pending is not registered again")
        XCTAssertEqual(controller.runMode, .withApp)
        XCTAssertEqual(controller.netdNotices, [.needsBackgroundApproval])
    }

    /// An agent already waiting for approval is not registered on the first ensure, or the next.
    @MainActor
    func testRequiresApprovalDoesNotRegisterAgain() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let agent = AirTTYMockLaunchAgentService(bundled: true, status: .requiresApproval)
        let controller = netd.controller(launchAgent: agent)
        addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }

        let ready = await controller.ensureDaemonRunningIfNeeded()
        XCTAssertTrue(ready, controller.daemonLifecycleFeedback?.message ?? "")
        XCTAssertEqual(agent.registerCalls, 0)
        XCTAssertEqual(controller.runMode, .withApp)
        XCTAssertEqual(controller.netdNotices, [.needsBackgroundApproval])
        XCTAssertNotNil(controller.spawnedDaemon)

        let again = await controller.ensureDaemonRunningIfNeeded()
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

        let ready = await controller.ensureDaemonRunningIfNeeded()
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
        XCTAssertEqual(controller.launchAgentController.status, .enabled)
        XCTAssertEqual(controller.runMode, .managed, "the idle child made way for launchd's netd")
        XCTAssertNil(controller.spawnedDaemon)
        XCTAssertEqual(controller.netdNotices, [])
    }

    /// Exit 113 (`service not found`) while BTM still reports `.enabled`:
    /// re-submits via `register()` once and retries `kickstart` cleanly.
    @MainActor
    func testKickstartExit113ResubmitsViaRegisterAndRecoversManagedMode() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let agent = AirTTYMockLaunchAgentService(
            bundled: true,
            status: .enabled,
            statusAfterRegister: .enabled,
            kickstartHandler: { _, attempt in
                if attempt == 1 {
                    throw AirTTYLaunchAgentStartError.exitCode(AirTTYLaunchAgentStartError.serviceNotFoundExitCode)
                }
            }
        )
        let controller = netd.controller(
            client: SequencedUpgradeIPCClient(statuses: [MeshDaemonStatus(running: true, pid: 1131)]),
            launchAgent: agent
        )
        addTeardownBlock { @MainActor in await controller.shutdown() }

        let ready = await controller.ensureDaemonRunningIfNeeded()
        XCTAssertTrue(ready, controller.daemonLifecycleFeedback?.message ?? "")
        XCTAssertEqual(controller.runMode, .managed)
        XCTAssertEqual(controller.status.pid, 1131)
        XCTAssertEqual(agent.events, [.kickstart(restarting: false), .register, .kickstart(restarting: false)])
        XCTAssertEqual(controller.netdNotices, [])
        XCTAssertNil(controller.daemonLifecycleFeedback)
    }

    /// Exit 113 where direct `register()` throws (stale BTM record) and the
    /// non-destructive re-probe confirms the job is still missing (113):
    /// falls back to `unregister()` + `register()`, then starts non-destructively.
    @MainActor
    func testKickstartExit113FallsBackToUnregisterThenRegisterWhenAlreadyRegistered() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let jobLoaded = OSAllocatedUnfairLock(initialState: false)
        let agent = AirTTYMockLaunchAgentService(
            bundled: true,
            status: .enabled,
            registerHandler: { attempt in
                if attempt == 1 {
                    throw NSError(domain: "SMAppService", code: 1, userInfo: [NSLocalizedDescriptionKey: "Service already registered"])
                }
                jobLoaded.withLock { $0 = true }
                return .enabled
            },
            kickstartHandler: { _, _ in
                if !jobLoaded.withLock({ $0 }) {
                    throw AirTTYLaunchAgentStartError.exitCode(AirTTYLaunchAgentStartError.serviceNotFoundExitCode)
                }
            }
        )
        let controller = netd.controller(
            client: SequencedUpgradeIPCClient(statuses: [MeshDaemonStatus(running: true, pid: 1132)]),
            launchAgent: agent
        )
        addTeardownBlock { @MainActor in await controller.shutdown() }

        let ready = await controller.ensureDaemonRunningIfNeeded()
        XCTAssertTrue(ready, controller.daemonLifecycleFeedback?.message ?? "")
        XCTAssertEqual(controller.runMode, .managed)
        XCTAssertEqual(controller.status.pid, 1132)
        XCTAssertEqual(
            agent.events,
            [
                .kickstart(restarting: false),
                .register,
                .kickstart(restarting: false),
                .unregister,
                .register,
                .kickstart(restarting: false),
            ]
        )
        XCTAssertEqual(controller.netdNotices, [])
    }

    /// If another process restored the job before `register()` threw, the
    /// non-destructive probe succeeds without ever calling `unregister()`.
    @MainActor
    func testKickstartExit113SkipsUnregisterWhenConcurrentRegistrationRestoresJob() async throws {
        let agent = AirTTYMockLaunchAgentService(
            bundled: true,
            status: .enabled,
            registerHandler: { _ in
                throw NSError(domain: "SMAppService", code: 1, userInfo: [NSLocalizedDescriptionKey: "Service already registered"])
            },
            kickstartHandler: { _, attempt in
                if attempt == 1 {
                    throw AirTTYLaunchAgentStartError.exitCode(AirTTYLaunchAgentStartError.serviceNotFoundExitCode)
                }
            }
        )
        let launchAgent = DaemonLaunchAgentController(service: agent)

        let result = await launchAgent.startDetailed()
        XCTAssertEqual(result, .started)
        XCTAssertEqual(agent.unregisterCalls, 0)
        XCTAssertEqual(agent.events, [.kickstart(restarting: false), .register, .kickstart(restarting: false)])
    }

    /// Exit 113 where re-submission moves the agent into `.requiresApproval`:
    /// immediately falls back to `.withApp`, spawns the bundled child netd,
    /// and exposes `.needsBackgroundApproval` without looping on 113.
    @MainActor
    func testKickstartExit113FallingBackToRequiresApprovalSwitchesToWithAppAndShowsNotice() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let agent = AirTTYMockLaunchAgentService(
            bundled: true,
            status: .enabled,
            registerHandler: { attempt in
                if attempt == 1 {
                    throw NSError(domain: "SMAppService", code: 1, userInfo: [NSLocalizedDescriptionKey: "Service already registered"])
                }
                return .requiresApproval
            },
            kickstartHandler: { _, _ in
                throw AirTTYLaunchAgentStartError.exitCode(AirTTYLaunchAgentStartError.serviceNotFoundExitCode)
            }
        )
        let controller = netd.controller(launchAgent: agent)
        addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }

        let ready = await controller.ensureDaemonRunningIfNeeded()
        XCTAssertTrue(ready, controller.daemonLifecycleFeedback?.message ?? "")
        XCTAssertEqual(controller.runMode, .withApp)
        XCTAssertNotNil(controller.spawnedDaemon)
        XCTAssertEqual(
            agent.events,
            [.kickstart(restarting: false), .register, .kickstart(restarting: false), .unregister, .register]
        )
        XCTAssertEqual(controller.netdNotices, [.needsBackgroundApproval])
        XCTAssertNil(controller.daemonLifecycleFeedback)
    }

    /// Exit 113 where approval was revoked during the initial kickstart falls
    /// back directly to `.withApp` without calling `register()` or `unregister()`.
    @MainActor
    func testKickstartExit113WhenApprovalRevokedSkipsRegistrationAndFallsBack() async throws {
        let revokedService = RevokingLaunchAgentService()
        let launchAgent = DaemonLaunchAgentController(service: revokedService)

        let result = await launchAgent.startDetailed()
        XCTAssertEqual(result, .fallbackToApp(status: .requiresApproval, reason: nil))
        XCTAssertEqual(revokedService.registerCalls, 0)
        XCTAssertEqual(revokedService.unregisterCalls, 0)
    }

    /// Exit 113 during a confirmed `restart()` (`kickstart -k`) re-submits and
    /// retries with non-destructive `restarting: false`, never terminating a
    /// freshly `RunAtLoad`-started replacement daemon.
    @MainActor
    func testRestartExit113UsesNonDestructiveStartAfterResubmission() async throws {
        let agent = AirTTYMockLaunchAgentService(
            bundled: true,
            status: .enabled,
            statusAfterRegister: .enabled,
            kickstartHandler: { _, attempt in
                if attempt == 1 {
                    throw AirTTYLaunchAgentStartError.exitCode(AirTTYLaunchAgentStartError.serviceNotFoundExitCode)
                }
            }
        )
        let launchAgent = DaemonLaunchAgentController(service: agent)

        let result = await launchAgent.restartDetailed()
        XCTAssertEqual(result, .started)
        XCTAssertEqual(agent.events, [.kickstart(restarting: true), .register, .kickstart(restarting: false)])
    }

    /// Exit 113 where `unregister()` throws fails cleanly without looping.
    @MainActor
    func testKickstartExit113FailedUnregisterReturnsBoundedFailure() async throws {
        let agent = AirTTYMockLaunchAgentService(
            bundled: true,
            status: .enabled,
            registerHandler: { _ in
                throw NSError(domain: "SMAppService", code: 1, userInfo: [NSLocalizedDescriptionKey: "Service already registered"])
            },
            unregisterHandler: { _ in
                throw NSError(domain: "SMAppService", code: 2, userInfo: [NSLocalizedDescriptionKey: "Unregister denied"])
            },
            kickstartError: AirTTYLaunchAgentStartError.exitCode(AirTTYLaunchAgentStartError.serviceNotFoundExitCode)
        )
        let launchAgent = DaemonLaunchAgentController(service: agent)

        let result = await launchAgent.startDetailed()
        XCTAssertEqual(result, .failed(.external("Unregister denied")))
        XCTAssertEqual(agent.events, [.kickstart(restarting: false), .register, .kickstart(restarting: false), .unregister])
    }

    /// Exit 113 where the single retry `kickstart` still returns 113 stays
    /// strictly bounded (no loop) and surfaces a clear non-empty error banner.
    @MainActor
    func testKickstartExit113RetryBoundPreventsLoopAndSurfacesBanner() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let agent = AirTTYMockLaunchAgentService(
            bundled: true,
            status: .enabled,
            statusAfterRegister: .enabled,
            kickstartError: AirTTYLaunchAgentStartError.exitCode(AirTTYLaunchAgentStartError.serviceNotFoundExitCode)
        )
        let controller = netd.controller(
            client: SequencedUpgradeIPCClient(statuses: [MeshDaemonStatus(running: true, pid: 1133)]),
            launchAgent: agent
        )
        addTeardownBlock { @MainActor in await controller.shutdown() }

        let ready = await controller.ensureDaemonRunningIfNeeded()
        XCTAssertFalse(ready)
        XCTAssertEqual(agent.events, [.kickstart(restarting: false), .register, .kickstart(restarting: false)])
        XCTAssertEqual(controller.daemonLifecycleFeedback?.kind, .daemonError)
        XCTAssertTrue(controller.daemonLifecycleFeedback?.isError == true)
        let message = controller.daemonLifecycleFeedback?.message ?? ""
        XCTAssertTrue(message.contains("113"), message)
        XCTAssertFalse(message.contains("无法启动后台服务：无法启动后台服务"), message)
    }

    /// Non-113 kickstart errors never trigger speculative `register()` or `unregister()`.
    @MainActor
    func testNon113KickstartFailureDoesNotReregisterOrUnregister() async throws {
        let agent = AirTTYMockLaunchAgentService(
            bundled: true,
            status: .enabled,
            kickstartError: AirTTYLaunchAgentStartError.exitCode(1)
        )
        let controller = DaemonLaunchAgentController(service: agent)

        let result = await controller.startDetailed()
        XCTAssertEqual(result, .failed(.launchctlExitCode(1)))
        XCTAssertEqual(agent.events, [.kickstart(restarting: false)])
        XCTAssertEqual(controller.lastFailure, .launchctlExitCode(1))
    }
}

private final class RevokingLaunchAgentService: DaemonLaunchAgentServicing, @unchecked Sendable {
    let plistName = DaemonLaunchAgentController.defaultPlistName
    let isPlistBundled = true
    private let state = OSAllocatedUnfairLock(initialState: (status: DaemonLaunchAgentStatus.enabled, reg: 0, unreg: 0))

    var registerCalls: Int { state.withLock { $0.reg } }
    var unregisterCalls: Int { state.withLock { $0.unreg } }

    func currentStatus() -> DaemonLaunchAgentStatus { state.withLock { $0.status } }
    func currentJobState() async -> DaemonLaunchAgentJobState { .stopped }
    func register() throws { state.withLock { $0.reg += 1 } }
    func openLoginItemsSettings() {}
    func unregister() async throws { state.withLock { $0.unreg += 1; $0.status = .notRegistered } }

    func kickstart(restarting: Bool) async throws {
        state.withLock { $0.status = .requiresApproval }
        throw AirTTYLaunchAgentStartError.exitCode(AirTTYLaunchAgentStartError.serviceNotFoundExitCode)
    }
}
#endif
