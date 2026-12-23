#if !SSHMON_MAS
import Foundation
import SSHMonTestSupport
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

/// Run modes, notices and recovery (P2-11 patches F.1 and F.2), with launchd
/// replaced by `AirTTYMockLaunchAgentService` and netd by `AirTTYFakeNetd`.
extension MacDaemonLifecycleTests {
    private static func upgradeRequired(_ target: AirTTYUpgrade.Target) -> AirTTYConnError {
        AirTTYConnError(
            code: .upgradeRequired, message: "connection.upgrade.\(target.rawValue)", stage: .channel,
            upgrade: AirTTYUpgrade(target: target, requiredVersion: "2.0")
        )
    }

    private func failingClient(_ error: any Error) -> SequencedUpgradeIPCClient {
        SequencedUpgradeIPCClient(statuses: []) { throw error }
    }

    /// Attach-only on scratch paths with no netd executable, so even a
    /// regression that launched something could not reach the user's netd.
    @MainActor
    private func isolatedAttachOnlyController(
        _ ipc: SequencedUpgradeIPCClient, recovery: AirTTYRecoveryPauses
    ) throws -> MeshDaemonController {
        let scratch = URL(fileURLWithPath: "/tmp/at-attach-\(UUID().uuidString.prefix(8))", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: scratch) }
        return MeshDaemonController(
            isDemo: false, autoLaunchDaemon: false,
            customSocketPath: scratch.appendingPathComponent("c.sock").path,
            customStateDirectory: scratch.appendingPathComponent("state", isDirectory: true),
            ipcClient: ipc, netdURLProvider: { scratch.appendingPathComponent("missing-netd") },
            launchAgentController: DaemonLaunchAgentController(service: AirTTYMockLaunchAgentService(bundled: false, status: .notFound)),
            recoveryDelay: recovery.wait
        )
    }

    /// F.1 #1: an enabled agent is started with `kickstart` (no `-k`) and its
    /// netd is used; nothing is launched by the App.
    @MainActor
    func testManagedModeKickstartsTheEnabledAgentAndUsesItsNetd() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let agent = AirTTYMockLaunchAgentService(bundled: true, status: .enabled)
        let controller = netd.controller(client: SequencedUpgradeIPCClient(statuses: [MeshDaemonStatus(running: true, pid: 7)]), launchAgent: agent)
        addTeardownBlock { @MainActor in await controller.shutdown() }

        let first = await controller.ensureDaemonRunningIfNeeded()
        let second = await controller.ensureDaemonRunningIfNeeded()
        XCTAssertTrue(first && second, controller.bannerMessage)
        XCTAssertEqual(controller.runMode, .managed)
        XCTAssertEqual(agent.kickstarts, [false, false], "a running agent is never restarted by an ensure")
        XCTAssertEqual(agent.registerCalls, 0)
        XCTAssertEqual(controller.status.pid, 7)
        XCTAssertNil(controller.spawnedDaemon)
        XCTAssertEqual(try netd.launchArguments(), [])
        XCTAssertNil(controller.netdNotice)
    }

    /// F.1 #2: an agent waiting for approval shows the notice with a working
    /// Login Items action, and this ensure runs netd with the App.
    @MainActor
    func testManagedModeAwaitingApprovalShowsTheNoticeAndRunsWithTheApp() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let agent = AirTTYMockLaunchAgentService(bundled: true, status: .notRegistered, statusAfterRegister: .requiresApproval)
        let controller = netd.controller(launchAgent: agent)
        addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }

        let ready = await controller.ensureDaemonRunningIfNeeded()
        XCTAssertTrue(ready, controller.bannerMessage)
        XCTAssertEqual(controller.runMode, .withApp)
        XCTAssertEqual(agent.registerCalls, 1)
        XCTAssertEqual(agent.kickstarts, [])
        XCTAssertNotNil(controller.spawnedDaemon)
        XCTAssertEqual(controller.netdNotice, .needsBackgroundApproval)
        XCTAssertEqual(controller.netdNotice?.message, "允许 AirTTY 在后台运行，关闭窗口后会话才能保留。")
        XCTAssertEqual(controller.netdNoticeAction, .openLoginItemsSettings)
        XCTAssertEqual(controller.netdNoticeAction?.title, "打开登录项设置")
        controller.openLoginItemsSettings()
        XCTAssertEqual(agent.loginItemSettingsOpens, 1)
    }

    /// F.1 #9: a managed netd that never answers shows a notice; only the
    /// user's confirmation asks launchd to restart it.
    @MainActor
    func testUnresponsiveManagedNetdRestartsOnlyAfterConfirmation() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let agent = AirTTYMockLaunchAgentService(bundled: true, status: .enabled)
        let controller = netd.controller(
            client: failingClient(MeshIPCError.daemonUnavailable), launchAgent: agent, startupTimeout: .milliseconds(300)
        )
        addTeardownBlock { @MainActor in await controller.shutdown() }

        let ready = await controller.ensureDaemonRunningIfNeeded()
        XCTAssertFalse(ready)
        XCTAssertEqual(controller.netdNotice, .unresponsive)
        XCTAssertEqual(controller.netdNotice?.message, "后台服务无响应。")
        guard case .restartNetd(let title, let confirmation) = controller.netdNoticeAction else {
            return XCTFail("no restart action: \(String(describing: controller.netdNoticeAction))")
        }
        XCTAssertEqual(title, "重启后台服务…")
        XCTAssertFalse(confirmation.isEmpty)
        XCTAssertEqual(agent.kickstarts, [false], "nothing was restarted before the confirmation")

        let stale = await controller.restartNetd(confirmed: .appUpdateRequired)
        XCTAssertFalse(stale)
        XCTAssertEqual(agent.kickstarts, [false], "a confirmation for another notice does nothing")

        _ = await controller.restartNetd(confirmed: .unresponsive)
        XCTAssertEqual(agent.kickstarts, [false, true, false])
        XCTAssertEqual(try netd.launchArguments(), [])
    }

    /// F.2: netd waits for its sessions to end. The notice shows the count,
    /// and only the confirmation restarts it through launchd.
    @MainActor
    func testPendingRestartShowsTheSessionCountAndRestartsOnlyAfterConfirmation() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let agent = AirTTYMockLaunchAgentService(bundled: true, status: .enabled)
        let ipc = SequencedUpgradeIPCClient(statuses: [
            MeshDaemonStatus(running: true, activePTYCount: 3, pendingRestart: MeshPendingRestart(liveSessions: 3)),
        ])
        let controller = netd.controller(client: ipc, launchAgent: agent)
        addTeardownBlock { @MainActor in await controller.shutdown() }

        let ready = await controller.ensureDaemonRunningIfNeeded()
        XCTAssertTrue(ready, controller.bannerMessage)
        let notice = try XCTUnwrap(controller.netdNotice)
        XCTAssertEqual(notice, .restartPending(liveSessions: 3, featuresLimited: false))
        XCTAssertEqual(notice.message, "AirTTY 后台服务已更新，将在 3 个本机会话结束后自动重启。")
        XCTAssertEqual(controller.netdNoticeAction, .restartNetd(title: "立即重启…", confirmation: "将结束 3 个本机会话。"))
        XCTAssertEqual(agent.kickstarts, [false], "nothing was restarted before the confirmation")

        // One session ended while the dialog was open: the confirmation named 3.
        ipc.setFallback(MeshDaemonStatus(running: true, activePTYCount: 2, pendingRestart: MeshPendingRestart(liveSessions: 2)))
        await controller.refreshStatusSilently()
        let stale = await controller.restartNetd(confirmed: notice)
        XCTAssertFalse(stale)
        XCTAssertTrue(controller.bannerMessage.contains("已变化，未执行"), controller.bannerMessage)
        XCTAssertEqual(agent.kickstarts, [false])

        ipc.setFallback(MeshDaemonStatus(running: true))
        let current = try XCTUnwrap(controller.netdNotice)
        let restarted = await controller.restartNetd(confirmed: current)
        XCTAssertTrue(restarted, controller.bannerMessage)
        XCTAssertEqual(agent.kickstarts, [false, true, false])
        XCTAssertNil(controller.netdNotice)
    }

    /// F.2: `target=app` asks for an App update and leaves netd alone.
    @MainActor
    func testAppUpdateRequiredShowsTheNoticeAndRestartsNothing() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let agent = AirTTYMockLaunchAgentService(bundled: true, status: .enabled)
        let ipc = failingClient(Self.upgradeRequired(.app))
        let controller = netd.controller(client: ipc, launchAgent: agent)
        addTeardownBlock { @MainActor in await controller.shutdown() }

        let ready = await controller.ensureDaemonRunningIfNeeded()
        XCTAssertFalse(ready)
        XCTAssertEqual(controller.netdNotice, .appUpdateRequired)
        XCTAssertEqual(controller.netdNotice?.message, "请更新 AirTTY。")
        XCTAssertNil(controller.netdNoticeAction)
        XCTAssertEqual(agent.kickstarts, [false], "netd was not restarted")
        XCTAssertEqual(ipc.renegotiateCalls, 0)
        XCTAssertEqual(try netd.launchArguments(), [])
    }

    /// F.2: `target=localNetd` means the running netd is older and waits to
    /// restart: the same notice, with the limited-features line.
    @MainActor
    func testLocalNetdUpgradeRequiredShowsTheRestartNotice() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let agent = AirTTYMockLaunchAgentService(bundled: true, status: .enabled)
        let ipc = failingClient(Self.upgradeRequired(.localNetd))
        // The older netd still runs, so the new hello is refused the same way.
        ipc.failRenegotiation(with: Self.upgradeRequired(.localNetd))
        let controller = netd.controller(client: ipc, launchAgent: agent)
        addTeardownBlock { @MainActor in await controller.shutdown() }

        let ready = await controller.ensureDaemonRunningIfNeeded()
        XCTAssertFalse(ready)
        XCTAssertEqual(controller.netdNotice, .restartPending(liveSessions: nil, featuresLimited: true))
        XCTAssertEqual(controller.netdNotice?.message, "AirTTY 后台服务已更新，将在本机会话结束后自动重启。重启前部分功能不可用。")
        XCTAssertEqual(controller.netdNoticeAction, .restartNetd(title: "立即重启…", confirmation: "将结束全部本机会话。"))
        XCTAssertEqual(ipc.renegotiateCalls, 1, "a cached upgradeRequired is checked with one new hello")
        XCTAssertEqual(agent.kickstarts, [false])
        XCTAssertEqual(try netd.launchArguments(), [])
    }

    /// F.1 #10: attach-only launches, registers and restarts nothing; a
    /// pending restart is shown without an action.
    @MainActor
    func testAttachOnlyLaunchesNothingAndOffersNoRestart() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let agent = AirTTYMockLaunchAgentService(bundled: true, status: .enabled)
        let ipc = SequencedUpgradeIPCClient(statuses: [
            MeshDaemonStatus(running: true, pendingRestart: MeshPendingRestart(liveSessions: 1)),
        ])
        ipc.failNextStatus(with: .daemonUnavailable)
        let controller = MeshDaemonController(
            isDemo: false, autoLaunchDaemon: false,
            customSocketPath: netd.socket.path, customStateDirectory: netd.stateDirectory,
            ipcClient: ipc, netdURLProvider: { netd.executable },
            launchAgentController: DaemonLaunchAgentController(service: agent)
        )
        addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }

        let unavailable = await controller.ensureDaemonRunningIfNeeded()
        XCTAssertFalse(unavailable)
        XCTAssertEqual(controller.runMode, .attachOnly)
        let attached = await controller.ensureDaemonRunningIfNeeded()
        XCTAssertTrue(attached)
        XCTAssertEqual(controller.netdNotice, .restartPending(liveSessions: 1, featuresLimited: false))
        XCTAssertNil(controller.netdNoticeAction, "attach-only shows the text only")
        XCTAssertEqual(agent.kickstarts, [])
        XCTAssertEqual(agent.registerCalls, 0)
        XCTAssertNil(controller.spawnedDaemon)
        XCTAssertEqual(try netd.launchArguments(), [])
    }

    /// Reconnect: one recovery task retries at 1, 2, 5, 10 and then every 30 seconds.
    @MainActor
    func testRecoveryRetriesWithTheBackoffSequenceUntilNetdAnswers() async throws {
        let ipc = SequencedUpgradeIPCClient(statuses: [MeshDaemonStatus(running: true, pid: 9)])
        for _ in 0..<6 { ipc.failNextStatus(with: .daemonUnavailable) }
        let pauses = AirTTYRecoveryPauses()
        let controller = try isolatedAttachOnlyController(ipc, recovery: pauses)
        addTeardownBlock { @MainActor in await controller.shutdown() }
        let (states, events) = AsyncStream<ConnectionEventState>.makeStream()
        controller.startObservingDaemonLink { states }

        events.yield(ConnectionEventState(link: .down))
        try await waitForAirTTYTerminalState("recovered netd status") {
            controller.status.pid == 9 && controller.daemonRecoveryTask == nil
        }
        events.finish()
        XCTAssertEqual(pauses.pauses, [.seconds(1), .seconds(2), .seconds(5), .seconds(10), .seconds(30), .seconds(30)])
        XCTAssertEqual(ipc.recordedStatusTimeouts.count, 7)
    }

    /// A link that comes back ends the recovery; quitting ends it too.
    @MainActor
    func testLinkUpAndShutdownCancelTheRecovery() async throws {
        let ipc = SequencedUpgradeIPCClient(statuses: [MeshDaemonStatus(running: true)])
        // The first down's ensure, the link-up refresh and the second down's ensure fail.
        for _ in 0..<3 { ipc.failNextStatus(with: .daemonUnavailable) }
        let pauses = AirTTYRecoveryPauses(holding: true)
        let controller = try isolatedAttachOnlyController(ipc, recovery: pauses)
        addTeardownBlock { @MainActor in await controller.shutdown() }
        let (states, events) = AsyncStream<ConnectionEventState>.makeStream()
        defer { events.finish() }
        controller.startObservingDaemonLink { states }

        events.yield(ConnectionEventState(link: .down))
        try await waitForAirTTYTerminalState("recovery waits") { controller.daemonRecoveryTask != nil }
        events.yield(ConnectionEventState(link: .up(epoch: "back")))
        try await waitForAirTTYTerminalState("link up ended the recovery") { controller.daemonRecoveryTask == nil }

        events.yield(ConnectionEventState(link: .down))
        try await waitForAirTTYTerminalState("second recovery waits") { controller.daemonRecoveryTask != nil }
        await controller.shutdown()
        XCTAssertNil(controller.daemonRecoveryTask)
        XCTAssertEqual(pauses.pauses, [.seconds(1), .seconds(1)])
    }
}
#endif
