import SSHMonShared
#if !SSHMON_MAS
import Foundation
import os
import SSHMonTestSupport
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

/// Run modes, notices and recovery (P2-11 patches F.1–F.3), with launchd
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
            dataRoot: AirTTYDataRoot.process.paths,
            customSocketPath: scratch.appendingPathComponent("c.sock").path,
            customStateDirectory: scratch.appendingPathComponent("state", isDirectory: true),
            ipcClient: ipc, defaults: .init(),
            netdURLProvider: { scratch.appendingPathComponent("missing-netd") },
            launchAgentController: DaemonLaunchAgentController(service: AirTTYMockLaunchAgentService(bundled: false, status: .notFound)),
            recoveryDelay: recovery.wait
        )
    }

    /// F.1 #1: an enabled stopped agent is started once with `kickstart` (no `-k`)
    /// and its netd is used; a follow-up request reuses it without kickstarting again.
    @MainActor
    func testManagedModeKickstartsTheEnabledAgentAndUsesItsNetd() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let agent = AirTTYMockLaunchAgentService(bundled: true, status: .enabled, initialJobState: .stopped)
        let controller = netd.controller(client: netd.client(launchdStartsNetdFor: agent), launchAgent: agent)
        addTeardownBlock { @MainActor in await controller.shutdown() }

        let first = await controller.requireDaemon()
        let second = await controller.requireDaemon()
        XCTAssertTrue(first && second, controller.daemonLifecycleFeedback?.message ?? "")
        XCTAssertEqual(controller.runMode, .managed)
        XCTAssertEqual(agent.kickstarts, [false], "a running managed netd is started once and reused")
        XCTAssertEqual(agent.registerCalls, 0)
        XCTAssertEqual(controller.status.pid, AirTTYFakeNetd.launchdStatusPID)
        XCTAssertNil(controller.spawnedDaemon)
        XCTAssertEqual(try netd.launchArguments(), [])
        XCTAssertEqual(controller.netdNotices, [])
    }

    /// F.3 P0: a data root moved by `AIRTTY_DATA_ROOT` (every test host has
    /// one) always runs netd with the App, even with the plist bundled and the
    /// agent enabled, and never asks SMAppService or launchctl anything.
    @MainActor
    func testOverriddenDataRootRunsWithTheAppAndNeverAsksLaunchd() async throws {
        let netd = try AirTTYFakeNetd(overridingDataRoot: true)
        addTeardownBlock { try netd.remove() }
        XCTAssertTrue(netd.dataRoot.isOverridden)
        let agent = AirTTYMockLaunchAgentService(bundled: true, status: .enabled)
        let controller = netd.controller(launchAgent: agent)
        addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }

        let ready = await controller.requireDaemon()
        XCTAssertTrue(ready, controller.daemonLifecycleFeedback?.message ?? "")
        XCTAssertEqual(controller.runMode, .withApp)
        XCTAssertNotNil(controller.spawnedDaemon)
        XCTAssertEqual(agent.serviceCalls, 0, "no SMAppService or launchctl call")
        XCTAssertEqual(controller.netdNotices, [])
    }

    /// F.3 #7: a failed registration is shown with its reason and a retry
    /// that registers again; netd runs with the App meanwhile.
    @MainActor
    func testRegistrationFailureShowsTheReasonAndRetryRegistersAgain() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let agent = AirTTYMockLaunchAgentService(
            bundled: true, status: .notRegistered, statusAfterRegister: .enabled,
            registerError: NSError(domain: "SMAppService", code: 1, userInfo: [NSLocalizedDescriptionKey: "签名无效"])
        )
        let controller = netd.controller(client: netd.client(launchdStartsNetdFor: agent), launchAgent: agent)
        addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }

        let ready = await controller.requireDaemon()
        XCTAssertTrue(ready, controller.daemonLifecycleFeedback?.message ?? "")
        XCTAssertEqual(controller.runMode, .withApp)
        XCTAssertEqual(controller.netdNotices, [.backgroundUnavailable(reason: .external("签名无效"))])
        XCTAssertEqual(controller.netdNotices.first?.message, "无法启用后台运行：签名无效")
        let notice = try XCTUnwrap(controller.netdNotices.first)
        XCTAssertEqual(controller.action(for: notice), .retryBackgroundRegistration)
        XCTAssertEqual(controller.action(for: notice)?.title, "重试")

        agent.setRegisterError(nil)
        let retried = await controller.retryBackgroundRegistration()
        XCTAssertTrue(retried, controller.daemonLifecycleFeedback?.message ?? "")
        XCTAssertEqual(agent.registerCalls, 2)
        XCTAssertEqual(controller.runMode, .managed, "the idle child made way for launchd's netd")
        XCTAssertNil(controller.spawnedDaemon)
        XCTAssertEqual(controller.netdNotices, [])
    }

    /// F.3 #8: a restart waiting on sessions stays visible, first, while
    /// background running awaits approval; each notice keeps its action.
    @MainActor
    func testApprovalDoesNotHideAPendingRestart() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let agent = AirTTYMockLaunchAgentService(bundled: true, status: .requiresApproval)
        let controller = netd.controller(launchAgent: agent)
        addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }
        netd.report(MeshDaemonStatus(running: true, activePTYCount: 1, pendingRestart: MeshPendingRestart(sessions: ["s1"])))

        let ready = await controller.requireDaemon()
        XCTAssertTrue(ready, controller.daemonLifecycleFeedback?.message ?? "")
        await controller.refreshStatusSilently()
        let restart = NetdNotice.restartPending(sessions: ["s1"], featuresLimited: false)
        XCTAssertEqual(controller.netdNotices, [restart, .needsBackgroundApproval])
        XCTAssertEqual(controller.action(for: restart), .restartNetd(title: "立即重启…"))
        guard case .ready(let prepared) = await controller.prepareRestartConfirmation(for: restart) else {
            return XCTFail("Expected ready confirmation target for restart notice")
        }
        XCTAssertEqual(prepared.confirmation, "将结束 1 个本机会话。")
        XCTAssertEqual(controller.action(for: .needsBackgroundApproval), .openLoginItemsSettings)
    }

    /// F.1 #2: an agent waiting for approval shows the notice with a working
    /// Login Items action, and this requireDaemon runs netd with the App.
    @MainActor
    func testManagedModeAwaitingApprovalShowsTheNoticeAndRunsWithTheApp() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let agent = AirTTYMockLaunchAgentService(bundled: true, status: .notRegistered, statusAfterRegister: .requiresApproval)
        let controller = netd.controller(launchAgent: agent)
        addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }

        let ready = await controller.requireDaemon()
        XCTAssertTrue(ready, controller.daemonLifecycleFeedback?.message ?? "")
        XCTAssertEqual(controller.runMode, .withApp)
        XCTAssertEqual(agent.registerCalls, 1)
        XCTAssertEqual(agent.kickstarts, [])
        XCTAssertNotNil(controller.spawnedDaemon)
        XCTAssertEqual(controller.netdNotices, [.needsBackgroundApproval])
        XCTAssertEqual(controller.netdNotices.first?.message, "允许 AirTTY 在后台运行，退出 App 后也能保留本机会话。")
        XCTAssertEqual(controller.action(for: .needsBackgroundApproval), .openLoginItemsSettings)
        XCTAssertEqual(controller.action(for: .needsBackgroundApproval)?.title, "打开登录项设置")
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

        let ready = await controller.requireDaemon()
        XCTAssertFalse(ready)
        XCTAssertEqual(controller.netdNotices, [.unresponsive])
        XCTAssertEqual(controller.netdNotices.first?.message, "后台服务无响应。")
        XCTAssertEqual(
            controller.action(for: .unresponsive),
            .restartNetd(title: "重启后台服务…"),
            "netd does not answer, so the action offers a restart"
        )
        XCTAssertFalse(agent.kickstarts.contains(true), "nothing was restarted before the confirmation")

        let refusedPrep = await controller.prepareRestartConfirmation(for: .appUpdateRequired)
        XCTAssertEqual(refusedPrep, .refused(.restartRefusedStateChanged), "a confirmation for another notice cannot be prepared")
        XCTAssertFalse(agent.kickstarts.contains(true), "a confirmation for another notice does nothing")

        guard case .ready(let target) = await controller.prepareRestartConfirmation(for: .unresponsive) else {
            return XCTFail("Expected ready confirmation target for running unresponsive managed netd")
        }
        XCTAssertEqual(target.confirmation, "将结束全部本机会话（数量未知）。")
        XCTAssertTrue(target.isDestructive)
        _ = await controller.restartNetd(confirmed: target)
        XCTAssertEqual(agent.kickstarts.filter { $0 }.count, 1)
        XCTAssertEqual(try netd.launchArguments(), [])
    }

    /// F.2/F.3: netd waits for its sessions to end. The notice shows the
    /// count; the confirmation names the sessions, and netd restarts only if
    /// they are still the live ones. launchd is not asked to kill anything.
    @MainActor
    func testPendingRestartRestartsThroughNetdOnlyForTheConfirmedSessions() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let agent = AirTTYMockLaunchAgentService(bundled: true, status: .enabled)
        let ipc = SequencedUpgradeIPCClient(statuses: [
            MeshDaemonStatus(
                running: true,
                pid: AirTTYFakeNetd.launchdStatusPID,
                activePTYCount: 3,
                pendingRestart: MeshPendingRestart(sessions: ["a", "b", "c"])
            ),
        ])
        let live = OSAllocatedUnfairLock(initialState: ["a", "b", "c"])
        ipc.answerRestart { [weak ipc] confirmed in
            guard confirmed == live.withLock({ $0 }) else { throw MeshIPCError.sessionsChanged }
            let replacement = agent.replaceRunningJob()
            ipc?.setFallback(MeshDaemonStatus(running: true, pid: Int(replacement.pid)))
        }
        let controller = netd.controller(client: ipc, launchAgent: agent)
        addTeardownBlock { @MainActor in await controller.shutdown() }

        let ready = await controller.requireDaemon()
        XCTAssertTrue(ready, controller.daemonLifecycleFeedback?.message ?? "")
        let notice = try XCTUnwrap(controller.netdNotices.first)
        XCTAssertEqual(notice, .restartPending(sessions: ["a", "b", "c"], featuresLimited: false))
        XCTAssertEqual(notice.message, "AirTTY 后台服务已更新，将在 3 个本机会话结束后自动重启。")
        XCTAssertEqual(controller.action(for: notice), .restartNetd(title: "立即重启…"))
        XCTAssertEqual(ipc.restarts, [], "nothing was restarted before the confirmation")

        // A session ended and another began while the dialog was open.
        guard case .ready(let target) = await controller.prepareRestartConfirmation(for: notice) else {
            return XCTFail("Expected ready confirmation target for session-list restart")
        }
        XCTAssertEqual(target.confirmation, "将结束 3 个本机会话。")
        live.withLock { $0 = ["a", "b", "d"] }
        let stale = await controller.restartNetd(confirmed: target)
        XCTAssertFalse(stale)
        XCTAssertEqual(controller.daemonLifecycleFeedback?.message, "本机会话已变化，未执行重启。")
        XCTAssertEqual(ipc.restarts, [["a", "b", "c"]])

        live.withLock { $0 = ["a", "b", "c"] }
        let restarted = await controller.restartNetd(confirmed: target)
        XCTAssertTrue(restarted, controller.daemonLifecycleFeedback?.message ?? "")
        XCTAssertNil(controller.daemonLifecycleFeedback, "successful restart clears prior refusal feedback")
        XCTAssertEqual(ipc.restarts, [["a", "b", "c"], ["a", "b", "c"]])
        XCTAssertFalse(agent.kickstarts.contains(true), "netd restarted itself; launchd killed nothing")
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

        let ready = await controller.requireDaemon()
        XCTAssertFalse(ready)
        XCTAssertEqual(controller.netdNotices, [.appUpdateRequired])
        XCTAssertEqual(controller.netdNotices.first?.message, "请更新 AirTTY。")
        XCTAssertNil(controller.action(for: .appUpdateRequired))
        XCTAssertEqual(agent.kickstarts, [], "netd was not kickstarted or restarted")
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

        let ready = await controller.requireDaemon()
        XCTAssertFalse(ready)
        let notice = NetdNotice.restartPending(sessions: nil, featuresLimited: true)
        XCTAssertEqual(controller.netdNotices, [notice])
        XCTAssertEqual(notice.message, "AirTTY 后台服务已更新，将在本机会话结束后自动重启。重启前部分功能不可用。")
        XCTAssertEqual(controller.action(for: notice), .restartNetd(title: "立即重启…"))
        XCTAssertEqual(ipc.renegotiateCalls, 1, "a cached upgradeRequired is checked with one new hello")
        XCTAssertFalse(agent.kickstarts.contains(true))

        // The older netd cannot check sessions: launchd restarts it, as confirmed.
        guard case .ready(let target) = await controller.prepareRestartConfirmation(for: notice) else {
            return XCTFail("Expected ready confirmation target for older incompatible managed netd")
        }
        XCTAssertEqual(target.confirmation, "将结束全部本机会话（数量未知）。")
        _ = await controller.restartNetd(confirmed: target)
        XCTAssertTrue(ipc.restarts.isEmpty, "an older netd has no /v1/restart")
        XCTAssertEqual(agent.kickstarts.filter { $0 }.count, 1, controller.daemonLifecycleFeedback?.message ?? "")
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
            MeshDaemonStatus(running: true, pendingRestart: MeshPendingRestart(sessions: ["one"])),
        ])
        ipc.failNextStatus(with: MeshIPCError.daemonUnavailable)
        let controller = MeshDaemonController(
            isDemo: false, autoLaunchDaemon: false,
            dataRoot: AirTTYDataRoot.process.paths,
            customSocketPath: netd.socket.path, customStateDirectory: netd.stateDirectory,
            ipcClient: ipc, defaults: .init(),
            netdURLProvider: { netd.executable },
            launchAgentController: DaemonLaunchAgentController(service: agent)
        )
        addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }

        let unavailable = await controller.requireDaemon()
        XCTAssertFalse(unavailable)
        XCTAssertEqual(controller.runMode, .attachOnly)
        let attached = await controller.requireDaemon()
        XCTAssertTrue(attached)
        let notice = NetdNotice.restartPending(sessions: ["one"], featuresLimited: false)
        XCTAssertEqual(controller.netdNotices, [notice])
        XCTAssertNil(controller.action(for: notice), "attach-only shows the text only")
        XCTAssertEqual(agent.serviceCalls, 0)
        XCTAssertNil(controller.spawnedDaemon)
        XCTAssertEqual(try netd.launchArguments(), [])
    }

    /// Reconnect: one recovery timer retries at 1, 2, 5, 10 and then every 30 seconds.
    @MainActor
    func testRecoveryRetriesWithTheBackoffSequenceUntilNetdAnswers() async throws {
        let ipc = SequencedUpgradeIPCClient(statuses: [MeshDaemonStatus(running: true, pid: 9)])
        for _ in 0..<6 { ipc.failNextStatus(with: MeshIPCError.daemonUnavailable) }
        let pauses = AirTTYRecoveryPauses()
        let controller = try isolatedAttachOnlyController(ipc, recovery: pauses)
        addTeardownBlock { @MainActor in await controller.shutdown() }
        let (states, events) = AsyncStream<ConnectionEventState>.makeStream()
        controller.startObservingDaemonLink { states }

        events.yield(ConnectionEventState(link: .down))
        try await waitForAirTTYTerminalState("recovered netd status") {
            controller.status.pid == 9
        }
        events.finish()
        XCTAssertEqual(pauses.pauses, [.seconds(1), .seconds(2), .seconds(5), .seconds(10), .seconds(30), .seconds(30), .seconds(30)])
        XCTAssertEqual(ipc.recordedStatusTimeouts.count, 7)
    }

    /// A link that comes back ends the recovery; quitting ends it too.
    @MainActor
    func testLinkUpAndShutdownCancelTheRecovery() async throws {
        let ipc = SequencedUpgradeIPCClient(statuses: [MeshDaemonStatus(running: true)])
        // The link-up refresh can fail while the new recovery round is deferred.
        ipc.failNextStatus(with: MeshIPCError.daemonUnavailable)
        let pauses = AirTTYRecoveryPauses(holding: true)
        let pauseEvents = pauses.pauseEvents()
        let cancellations = pauses.cancellationEvents()
        let controller = try isolatedAttachOnlyController(ipc, recovery: pauses)
        addTeardownBlock { @MainActor in await controller.shutdown() }
        let (states, events) = AsyncStream<ConnectionEventState>.makeStream()
        defer { events.finish() }
        controller.startObservingDaemonLink { states }

        events.yield(ConnectionEventState(link: .down))
        let firstPause = try await nextAirTTYTestEvent(pauseEvents, "first recovery waits")
        XCTAssertEqual(firstPause, .seconds(1))
        events.yield(ConnectionEventState(link: .up(epoch: "back")))
        let firstCancel = try await nextAirTTYTestEvent(cancellations, "link up ended the recovery")
        XCTAssertGreaterThanOrEqual(firstCancel, 1)

        events.yield(ConnectionEventState(link: .down))
        let secondPause = try await nextAirTTYTestEvent(pauseEvents, "second recovery waits")
        XCTAssertEqual(secondPause, .seconds(1))
        await controller.shutdown()
        let secondCancel = try await nextAirTTYTestEvent(cancellations, "shutdown ended the recovery") { $0 >= 2 }
        XCTAssertGreaterThanOrEqual(secondCancel, 2)
        XCTAssertEqual(pauses.pauses, [.seconds(1), .seconds(1)])
    }
}
#endif
