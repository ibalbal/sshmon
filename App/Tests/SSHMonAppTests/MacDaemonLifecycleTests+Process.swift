#if !SSHMON_MAS
import Darwin
import Foundation
import os
import SSHMonTestSupport
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

/// "With App" mode (P2-11 patch F.1): netd is the App's child, reached
/// through its stdin pipe and its exit event; the App sends it no signal.
extension MacDaemonLifecycleTests {
    @MainActor
    private func startChild(_ netd: AirTTYFakeNetd, _ controller: MeshDaemonController) async throws -> SpawnedDaemonHandle {
        let started = await controller.requireDaemon()
        XCTAssertTrue(started, controller.daemonLifecycleFeedback?.message ?? "")
        XCTAssertEqual(controller.runMode, .withApp)
        return try XCTUnwrap(controller.spawnedDaemon)
    }

    /// F.1 #3: a netd that answers is used; nothing is launched.
    @MainActor
    func testWithAppUsesAnAnsweringNetdWithoutLaunching() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let answering = SequencedUpgradeIPCClient(statuses: [MeshDaemonStatus(running: true, pid: 4242)])
        let controller = netd.controller(client: answering)
        addTeardownBlock { @MainActor in await controller.shutdown() }

        let ready = await controller.requireDaemon()
        XCTAssertTrue(ready, controller.daemonLifecycleFeedback?.message ?? "")
        XCTAssertEqual(controller.runMode, .attachOnly)
        XCTAssertEqual(controller.status.pid, 4242)
        XCTAssertNil(controller.spawnedDaemon)
        XCTAssertEqual(try netd.launchArguments(), [])
    }

    /// The child gets the pipe flag and a lock wait shorter than the App's
    /// startup deadline, in its own session.
    @MainActor
    func testWithAppLaunchesTheChildWithExitWithParentAndABoundedLockWait() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let controller = netd.controller(startupTimeout: .seconds(4))
        addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }

        let child = try await startChild(netd, controller)
        let arguments = try XCTUnwrap(netd.launchArguments().first)
        let parts = arguments.components(separatedBy: " --lock-wait ")
        XCTAssertEqual(parts.first, "daemon --state-dir \(netd.stateDirectory.path) --control-socket \(netd.socket.path)")
        let wait = try XCTUnwrap(parts.last)
        XCTAssertTrue(wait.hasSuffix("ms --exit-with-parent"))
        let milliseconds = try XCTUnwrap(Int(wait.dropLast("ms --exit-with-parent".count)))
        XCTAssertGreaterThan(milliseconds, 0)
        XCTAssertLessThanOrEqual(milliseconds, 2_000)
        XCTAssertEqual(getsid(child.pid), child.pid, "netd runs in its own POSIX session")
        var directoryStatus = stat()
        XCTAssertEqual(lstat(netd.socketDirectory.path, &directoryStatus), 0)
        XCTAssertEqual(directoryStatus.st_mode & 0o777, mode_t(0o700))
    }

    /// F.1 #4: a child that served and then died is launched again after the
    /// first backoff step, and the App recovers.
    @MainActor
    func testWithAppRelaunchesAChildThatDiedAfterTheFirstBackoffStep() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let pauses = AirTTYRecoveryPauses()
        let controller = netd.controller(recovery: pauses)
        addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }
        let first = try await startChild(netd, controller)

        // The test, not the App, kills the child.
        XCTAssertEqual(Darwin.kill(first.pid, SIGKILL), 0)
        try await waitForAirTTYTerminalState("replacement child answered", timeout: airTTYRealProcessTestHangLimit) {
            guard let replacement = controller.spawnedDaemon, replacement !== first else { return false }
            return controller.status.running && controller.status.pid == Int(replacement.pid)
        }
        XCTAssertEqual(pauses.pauses, [.seconds(1)])
        XCTAssertEqual(try netd.launchArguments().count, 2)
        XCTAssertTrue(controller.status.running)
        XCTAssertNil(controller.lifecycleNotice)
    }

    /// F.2: a child that restarted for a replaced executable (76) is launched
    /// again at once, without a backoff wait.
    @MainActor
    func testWithAppRelaunchesAChildThatExited76AtOnce() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let pauses = AirTTYRecoveryPauses()
        let controller = netd.controller(recovery: pauses)
        addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }
        let first = try await startChild(netd, controller)

        try netd.exit(with: AirTTYDaemonExit.binaryReplaced.code)
        let exit = try await nextAirTTYTestEvent(first.exitEvents(), "first child exit", timeout: airTTYRealProcessTestHangLimit)
        XCTAssertEqual(exit, .binaryReplaced)
        try await waitForAirTTYTerminalState("replacement child answered", timeout: airTTYRealProcessTestHangLimit) {
            guard let replacement = controller.spawnedDaemon, replacement !== first else { return false }
            return controller.status.running && controller.status.pid == Int(replacement.pid)
        }
        XCTAssertEqual(pauses.pauses, [], "76 waits for no backoff step")
        XCTAssertEqual(try netd.launchArguments().count, 2)
        XCTAssertTrue(controller.status.running)
    }

    /// The successor is listening, but its public socket is not published yet.
    /// Reaching parked means it already holds the state-directory lock. Recovery
    /// stays unfinished until that socket is published, then adopts this successor only.
    @MainActor
    func testWithAppRelaunchAfter76WaitsUntilTheSocketIsPublished() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let pauses = AirTTYRecoveryPauses()
        let controller = netd.controller(recovery: pauses)
        addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }
        let first = try await startChild(netd, controller)
        let hold = try netd.holdNextSocketPublication()
        addTeardownBlock { hold.release() }
        let successorVersion = "successor-7601"
        netd.report(MeshDaemonStatus(running: true, version: successorVersion))

        try netd.exit(with: AirTTYDaemonExit.binaryReplaced.code)
        let exit = try await nextAirTTYTestEvent(first.exitEvents(), "first child exit", timeout: airTTYRealProcessTestHangLimit)
        XCTAssertEqual(exit, .binaryReplaced)
        try await hold.waitUntilParked()
        XCTAssertNil(AirTTYControlSocketIdentity(path: netd.socket.path), "the public socket is unpublished while the launch is held")
        try await waitForAirTTYTerminalState("successor launched", timeout: airTTYRealProcessTestHangLimit) {
            controller.spawnedDaemon.map { $0 !== first } ?? false
        }
        XCTAssertNil(controller.lifecycleNotice)
        XCTAssertNil(controller.daemonLifecycleFeedback, controller.daemonLifecycleFeedback?.message ?? "")
        XCTAssertEqual(pauses.pauses, [], "an unpublished socket is not a failed requireDaemon")
        XCTAssertNotEqual(controller.status.version, successorVersion, "the successor has not answered status yet")
        hold.release()
        try await waitForAirTTYTerminalState("successor answered with its own status", timeout: airTTYRealProcessTestHangLimit) {
            guard let replacement = controller.spawnedDaemon, replacement !== first else { return false }
            return controller.status.version == successorVersion && controller.status.pid == Int(replacement.pid)
        }
        XCTAssertEqual(pauses.pauses, [], "76 waits for no backoff step")
        XCTAssertEqual(try netd.launchArguments().count, 2)
    }

    /// F.1 #5: quitting the App closes the pipe; the child exits on its own
    /// and releases the state directory lock.
    @MainActor
    func testAppQuitClosesThePipeAndTheChildReleasesTheLock() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let controller = netd.controller()
        let child = try await startChild(netd, controller)
        XCTAssertFalse(try netd.lockIsFree())

        await controller.shutdown()
        let exit = try await nextAirTTYTestEvent(child.exitEvents(), "child exit at stdin EOF", timeout: airTTYRealProcessTestHangLimit)
        XCTAssertEqual(exit, .status(0), "the child exited by itself, not by a signal")
        XCTAssertTrue(try netd.lockIsFree())
        XCTAssertNil(controller.spawnedDaemon)
        XCTAssertEqual(try netd.launchArguments().count, 1, "quitting launches nothing")
    }

    /// F.1 #11: another process holds the state directory lock and does not
    /// answer. The launched child exits 75, the App says so, and the other
    /// process is left alone.
    @MainActor
    func testUnresponsiveLockHolderIsReportedAndLeftRunning() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        try FileManager.default.createDirectory(at: netd.stateDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let outsider = Process()
        outsider.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        outsider.arguments = [
            "-e", "use Fcntl qw(:flock); open(my $l, '>>', $ARGV[0]) or exit 70; flock($l, LOCK_EX) or exit 71; $| = 1; print \"held\\n\"; <STDIN>;",
            netd.stateDirectory.appendingPathComponent("netd.lock").path,
        ]
        let (outsiderInput, outsiderOutput) = (Pipe(), Pipe())
        outsider.standardInput = outsiderInput
        outsider.standardOutput = outsiderOutput
        try outsider.run()
        addTeardownBlock {
            try outsiderInput.fileHandleForWriting.close()
            outsider.waitUntilExit()
        }
        // The outsider prints once it holds the lock.
        XCTAssertEqual(String(decoding: outsiderOutput.fileHandleForReading.availableData, as: UTF8.self), "held\n")

        let controller = netd.controller()
        addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }
        let started = await controller.requireDaemon()

        XCTAssertFalse(started)
        XCTAssertEqual(controller.lifecycleNotice, .lockedByAnotherProcess)
        XCTAssertTrue(controller.netdNotices.first?.message.contains("活动监视器") ?? false)
        XCTAssertNil(controller.action(for: .lockedByAnotherProcess), "the App offers no way to stop a process it does not own")
        XCTAssertTrue(outsider.isRunning, "the lock holder was left alone")
        XCTAssertEqual(try netd.launchArguments().count, 1)
    }

    /// F.3 in "with App" mode: the confirmation names the child's sessions
    /// and the child restarts (76) only if they are still its live ones; the
    /// App then launches it again. A changed set restarts nothing.
    @MainActor
    func testConfirmedRestartRestartsTheChildOnlyForTheConfirmedSessions() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let controller = netd.controller()
        addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }
        let first = try await startChild(netd, controller)
        netd.report(MeshDaemonStatus(running: true, activePTYCount: 2, pendingRestart: MeshPendingRestart(sessions: ["s1", "s2"])))
        await controller.refreshStatusSilently()
        let notice = try XCTUnwrap(controller.netdNotices.first)
        XCTAssertEqual(controller.action(for: notice), .restartNetd(title: "立即重启…"))
        XCTAssertTrue(first.isRunning, "nothing happens before the confirmation")

        // One session ended and another began while the dialog was open.
        guard case .ready(let target) = await controller.prepareRestartConfirmation(for: notice) else {
            return XCTFail("Expected ready target for child session-list restart")
        }
        XCTAssertEqual(target.confirmation, "将结束 2 个本机会话。")
        netd.report(MeshDaemonStatus(running: true, activePTYCount: 2, pendingRestart: MeshPendingRestart(sessions: ["s1", "s3"])))
        let stale = await controller.restartNetd(confirmed: target)
        XCTAssertFalse(stale)
        XCTAssertEqual(controller.daemonLifecycleFeedback?.message, "本机会话已变化，未执行重启。")
        XCTAssertTrue(first.isRunning)

        netd.report(MeshDaemonStatus(running: true, activePTYCount: 2, pendingRestart: MeshPendingRestart(sessions: ["s1", "s2"])))
        let confirmed = await controller.restartNetd(confirmed: target)
        XCTAssertTrue(confirmed, controller.daemonLifecycleFeedback?.message ?? "")
        let exit = try await nextAirTTYTestEvent(first.exitEvents(), "first child exit", timeout: airTTYRealProcessTestHangLimit)
        XCTAssertEqual(exit, .binaryReplaced)
        try await waitForAirTTYTerminalState("replacement child answered", timeout: airTTYRealProcessTestHangLimit) {
            guard let replacement = controller.spawnedDaemon, replacement !== first else { return false }
            return controller.status.running && controller.status.pid == Int(replacement.pid)
        }
        XCTAssertEqual(try netd.launchArguments().count, 2)
    }

    /// F.3 fallback in "with App" mode: a child that does not answer cannot
    /// check sessions, so the confirmation said "unknown"; the App closes its
    /// pipe, waits for its exit and launches a new one.
    @MainActor
    func testUnresponsiveChildRestartClosesThePipeAndRelaunches() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let unresponsivePID = OSAllocatedUnfairLock<Int32?>(initialState: nil)
        let baseClient = netd.client
        let ipc = SequencedUpgradeIPCClient(
            readinessOverride: {
                if let blocked = unresponsivePID.withLock({ $0 }), netd.liveChildPID() == blocked {
                    throw MeshIPCError.daemonUnavailable
                }
                return try await baseClient.readiness(timeout: 1)
            }
        )
        let controller = netd.controller(client: ipc, startupTimeout: .seconds(2))
        addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }
        let first = try await startChild(netd, controller)

        unresponsivePID.withLock { $0 = first.pid }
        let stillResponsive = await controller.requireDaemon()
        XCTAssertFalse(stillResponsive)
        XCTAssertEqual(controller.lifecycleNotice, .unresponsive)
        XCTAssertEqual(
            controller.action(for: .unresponsive),
            .restartNetd(title: "重启后台服务…")
        )

        guard case .ready(let target) = await controller.prepareRestartConfirmation(for: .unresponsive) else {
            return XCTFail("Expected ready target for unresponsive child restart")
        }
        XCTAssertEqual(target.confirmation, "将结束全部本机会话（数量未知）。")
        let restarted = await controller.restartNetd(confirmed: target)
        XCTAssertTrue(restarted, controller.daemonLifecycleFeedback?.message ?? "")
        let exit = try await nextAirTTYTestEvent(first.exitEvents(), "first child exit")
        XCTAssertEqual(exit, .status(0))
        XCTAssertTrue(controller.spawnedDaemon.map { $0 !== first } ?? false)
        XCTAssertEqual(try netd.launchArguments().count, 2)
    }

    /// F.3 #3 / §5.2: the user approves background running while the App's child
    /// has sessions. The child keeps them (and quitting would end them) until
    /// it is idle; then it exits via peer-verified restart and launchd's netd
    /// takes the state directory.
    @MainActor
    func testChildWithSessionsStaysUntilIdleThenLaunchdTakesOver() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let agent = AirTTYMockLaunchAgentService(bundled: true, status: .requiresApproval)
        let kickstarts = agent.kickstartEvents()
        let ipc = netd.client(launchdStartsNetdFor: agent)
        let controller = netd.controller(client: ipc, launchAgent: agent)
        addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }
        let child = try await startChild(netd, controller)
        netd.report(MeshDaemonStatus(running: true, activePTYCount: 2))
        await controller.refreshStatusSilently()
        XCTAssertEqual(controller.sessionsEndingOnQuit, 2, "quitting asks first")

        agent.setStatus(.enabled)
        let ready = await controller.requireDaemon()
        XCTAssertTrue(ready, controller.daemonLifecycleFeedback?.message ?? "")
        XCTAssertEqual(controller.runMode, .withApp, "a child with sessions is kept")
        XCTAssertTrue(controller.spawnedDaemon === child)
        XCTAssertTrue(child.isRunning)
        XCTAssertFalse(agent.kickstarts.contains(true), "handoff never uses -k")

        netd.report(MeshDaemonStatus(running: true, activePTYCount: 0))
        await controller.refreshStatusSilently()
        let exit = try await nextAirTTYTestEvent(child.exitEvents(), "idle child exit", timeout: airTTYRealProcessTestHangLimit)
        XCTAssertEqual(exit, .binaryReplaced)
        let restarting = try await nextAirTTYTestEvent(kickstarts, "launchd kickstart", timeout: airTTYRealProcessTestHangLimit)
        XCTAssertFalse(restarting, "launchd starts the idle netd without -k")
        try await waitForAirTTYTerminalState("launchd netd answered status", timeout: airTTYRealProcessTestHangLimit) {
            controller.runMode == .managed && controller.status.pid == AirTTYFakeNetd.launchdStatusPID
        }
        XCTAssertEqual(controller.runMode, .managed)
        XCTAssertEqual(agent.kickstarts, [false])
        XCTAssertNil(controller.spawnedDaemon)
        XCTAssertEqual(controller.sessionsEndingOnQuit, 0, "launchd's netd outlives the App")
        XCTAssertTrue(try netd.lockIsFree(), "the child released the state directory")
        XCTAssertEqual(try netd.launchArguments().count, 1, "the App launched no second child")
    }

    /// A launched netd whose socket appears but whose status fails is reported once.
    @MainActor
    func testNewDaemonSocketStatusFailureIsReportedOnce() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let requests = AirTTYDaemonStatusRequests()
        let ipc = SequencedUpgradeIPCClient(statuses: [], statusOverride: requests.status)
        let controller = netd.controller(client: ipc)
        addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }

        let startup = Task { await controller.requireDaemon() }
        try await requests.next("probe before launching").respond(.failure(.daemonUnavailable))
        let confirmation = try await requests.next("status confirmation on the new socket")
        XCTAssertNotNil(AirTTYControlSocketIdentity(path: netd.socket.path))
        let child = try XCTUnwrap(controller.spawnedDaemon)
        confirmation.respond(.failure(.socketPermissionDenied))

        let started = await startup.value
        XCTAssertFalse(started)
        XCTAssertEqual(controller.daemonLifecycleFeedback?.kind, .daemonError)
        XCTAssertTrue(
            controller.daemonLifecycleFeedback?.message.contains(MeshIPCError.socketPermissionDenied.localizedDescription) == true,
            controller.daemonLifecycleFeedback?.message ?? ""
        )
        XCTAssertTrue(child.isRunning)
        XCTAssertEqual(ipc.recordedStatusTimeouts.count, 2)
        XCTAssertEqual(try netd.launchArguments().count, 1)
    }

    @MainActor
    func testDaemonThatExitsBeforeReadinessReportsExitCodeWithoutRelaunching() async throws {
        let netd = try AirTTYFakeNetd(exitOnLaunch: [1: 23])
        addTeardownBlock { try netd.remove() }
        let pauses = AirTTYRecoveryPauses()
        let controller = netd.controller(recovery: pauses)
        addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }

        let started = await controller.requireDaemon()
        XCTAssertFalse(started)
        XCTAssertEqual(controller.daemonLifecycleFeedback?.kind, .daemonError)
        XCTAssertTrue(controller.daemonLifecycleFeedback?.isError == true)
        XCTAssertTrue(controller.daemonLifecycleFeedback?.message.contains("23") == true, controller.daemonLifecycleFeedback?.message ?? "")
        XCTAssertFalse(controller.status.running)
        XCTAssertEqual(try netd.launchArguments().count, 1)
        XCTAssertEqual(pauses.pauses, [])
    }
}

extension AirTTYDaemonExit {
    var code: Int32 {
        switch self {
        case .status(let code): code
        }
    }
}

final class AirTTYDaemonStatusRequests: Sendable {
    struct Request: Sendable {
        let reply: AsyncStream<Result<MeshDaemonStatus, MeshIPCError>>.Continuation

        func respond(_ response: Result<MeshDaemonStatus, MeshIPCError>) {
            reply.yield(response)
            reply.finish()
        }
    }

    private let events: AsyncStream<Request>
    private let requests: AsyncStream<Request>.Continuation

    init() {
        (events, requests) = AsyncStream.makeStream()
    }

    func status() async throws -> MeshDaemonStatus {
        let (replies, reply) = AsyncStream<Result<MeshDaemonStatus, MeshIPCError>>.makeStream()
        defer { reply.finish() }
        requests.yield(Request(reply: reply))
        for await response in replies {
            return try response.get()
        }
        try Task.checkCancellation()
        throw MeshIPCError.daemonUnavailable
    }

    func next(_ label: String) async throws -> Request {
        try await nextAirTTYTestEvent(events, label, timeout: airTTYRealProcessTestHangLimit)
    }
}
#endif
