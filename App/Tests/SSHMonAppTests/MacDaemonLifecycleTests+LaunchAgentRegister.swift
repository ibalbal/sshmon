import SSHMonShared
#if !SSHMON_MAS
import Foundation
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
        XCTAssertNil(registered.lastError)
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
        XCTAssertEqual(failing.lastError, "Operation not permitted")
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
        XCTAssertTrue(ready, controller.bannerMessage)
        XCTAssertEqual(agent.registerCalls, 1)
        XCTAssertEqual(controller.launchAgentController.status, .enabled)
        XCTAssertEqual(controller.runMode, .managed)
        XCTAssertEqual(controller.netdNotices, [])
        XCTAssertEqual(agent.kickstarts, [false])
        XCTAssertNil(controller.spawnedDaemon)
        XCTAssertEqual(try netd.launchArguments(), [])

        let again = await controller.ensureDaemonRunningIfNeeded()
        XCTAssertTrue(again, controller.bannerMessage)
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
        XCTAssertTrue(ready, controller.bannerMessage)
        XCTAssertEqual(agent.registerCalls, 1)
        XCTAssertEqual(controller.launchAgentController.status, .requiresApproval)
        XCTAssertEqual(controller.runMode, .withApp)
        XCTAssertNotNil(controller.spawnedDaemon)
        XCTAssertEqual(agent.kickstarts, [])
        XCTAssertEqual(controller.netdNotices, [.needsBackgroundApproval])
        XCTAssertEqual(controller.netdNotices.first?.message, "允许 AirTTY 在后台运行，关闭窗口后会话才能保留。")

        let again = await controller.ensureDaemonRunningIfNeeded()
        XCTAssertTrue(again, controller.bannerMessage)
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
        XCTAssertTrue(ready, controller.bannerMessage)
        XCTAssertEqual(agent.registerCalls, 0)
        XCTAssertEqual(controller.runMode, .withApp)
        XCTAssertEqual(controller.netdNotices, [.needsBackgroundApproval])
        XCTAssertNotNil(controller.spawnedDaemon)

        let again = await controller.ensureDaemonRunningIfNeeded()
        XCTAssertTrue(again, controller.bannerMessage)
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
        XCTAssertTrue(ready, controller.bannerMessage)
        XCTAssertEqual(controller.runMode, .withApp)
        XCTAssertEqual(agent.registerCalls, 1)
        XCTAssertEqual(controller.netdNotices, [.backgroundUnavailable(reason: "Operation not permitted")])
        XCTAssertEqual(controller.netdNotices.first?.message, "无法启用后台运行：Operation not permitted")
        let notice = try XCTUnwrap(controller.netdNotices.first)
        XCTAssertEqual(controller.action(for: notice), .retryBackgroundRegistration)
        XCTAssertEqual(controller.action(for: notice)?.title, "重试")

        agent.setRegisterError(nil)
        let retried = await controller.retryBackgroundRegistration()
        XCTAssertTrue(retried, controller.bannerMessage)
        XCTAssertEqual(agent.registerCalls, 2)
        XCTAssertEqual(controller.launchAgentController.status, .enabled)
        XCTAssertEqual(controller.runMode, .managed, "the idle child made way for launchd's netd")
        XCTAssertNil(controller.spawnedDaemon)
        XCTAssertEqual(controller.netdNotices, [])
    }
}
#endif
