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

/// Deterministic Direct-track regression tests for NETD-login (§7 cases 02, 04, 06, 07):
/// fault-machine-equivalent (`spawnFailed(runs: 3435, lastExitCode: 78)`),
/// bounded activation with zero kickstart storm, helper-failure termination,
/// `.indeterminate` / `.starting` handling, error separation, single startup
/// budget, waiter cancellation, shutdown guard, and isolation boundaries.
final class NetdLoginFaultRecoveryTests: XCTestCase {
    // MARK: - 1. Fault-Machine Equivalent (runs=3435, exit=78, no PID, no socket)

    @MainActor
    func testFaultMachineSpawnFailedFallsBackToWithAppOnceAndLoginArrivesOnce() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let agent = AirTTYMockLaunchAgentService(
            bundled: true,
            status: .enabled,
            initialJobState: .spawnFailed(runs: 3435, lastExitCode: 78),
            autoAdvanceJobOnKickstart: false
        )
        let loginCount = OSAllocatedUnfairLock(initialState: 0)
        let baseClient = netd.client
        let ipc = FaultScenarioIPCClient(
            readiness: { timeout in try await baseClient.readiness(timeout: timeout) },
            login: {
                loginCount.withLock { $0 += 1 }
                let pid = Int(netd.liveChildPID() ?? 0)
                return MeshDaemonStatus(
                    running: true,
                    pid: pid,
                    loggedIn: true,
                    user: MeshUserInfo(id: "u-fault", username: "ops")
                )
            }
        )
        let controller = netd.controller(client: ipc, launchAgent: agent, startupTimeout: .seconds(5))
        addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }

        async let loginWork: Void = controller.authenticate(
            isRegister: false,
            username: "ops",
            password: "ValidPassword123",
            totpCode: "",
            deviceName: "Fault Mac",
            origin: .sidebarAccountSheet
        )
        async let terminalWork: Bool = controller.requireDaemon(silent: false)
        let (_, terminalReady) = await (loginWork, terminalWork)

        XCTAssertTrue(terminalReady, controller.daemonLifecycleFeedback?.message ?? "")
        XCTAssertEqual(controller.runMode, .withApp)
        XCTAssertNotNil(controller.spawnedDaemon)
        XCTAssertTrue(controller.status.loggedIn)
        XCTAssertEqual(loginCount.withLock { $0 }, 1, "original login must arrive exactly once")
        XCTAssertEqual(try netd.launchArguments().count, 1, "concurrent callers must share one .withApp candidate")
        XCTAssertFalse(agent.kickstarts.contains(true), "fault fallback must never issue destructive -k")
        XCTAssertLessThanOrEqual(agent.kickstarts.count, 1)
        XCTAssertFalse(controller.netdNotices.isEmpty, "managed limitation notice must remain visible in .withApp mode")
    }

    @MainActor
    func testFaultMachineSubsequent100RunsBecomeActiveAndDownEventsDoNotRepeatManagedActivation() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let agent = AirTTYMockLaunchAgentService(
            bundled: true,
            status: .enabled,
            initialJobState: .spawnFailed(runs: 3435, lastExitCode: 78),
            autoAdvanceJobOnKickstart: false
        )
        let controller = netd.controller(launchAgent: agent, startupTimeout: .seconds(5))
        addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }

        let initialReady = await controller.requireDaemon()
        XCTAssertTrue(initialReady, controller.daemonLifecycleFeedback?.message ?? "")
        XCTAssertEqual(controller.runMode, .withApp)
        let firstChild = try XCTUnwrap(controller.spawnedDaemon)
        let kickstartsAfterFallback = agent.kickstarts
        let registersAfterFallback = agent.registerCalls

        let (states, events) = AsyncStream<ConnectionEventState>.makeStream()
        defer { events.finish() }
        controller.startObservingDaemonLink { states }

        for delta in 1...100 {
            agent.setJobState(.spawnFailed(runs: 3435 + delta, lastExitCode: 78))
            if delta % 25 == 0 {
                controller.applicationDidBecomeActive()
                events.yield(ConnectionEventState(link: .down))
                let stillReady = await controller.requireDaemon(silent: true)
                XCTAssertTrue(stillReady)
            }
        }

        XCTAssertEqual(agent.kickstarts, kickstartsAfterFallback, "+100 launchd retry runs must not re-trigger kickstart storm")
        XCTAssertEqual(agent.registerCalls, registersAfterFallback, "+100 launchd retry runs must not re-trigger registration")
        XCTAssertEqual(controller.runMode, .withApp)
        XCTAssertTrue(controller.spawnedDaemon === firstChild)
        XCTAssertEqual(try netd.launchArguments().count, 1)
    }

    @MainActor
    func testMacOS27LWCRSpawnFailedFallsBackToWithAppViaRealParserInsteadOfIndeterminateLoop() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let lwcrFaultOutput = """
        gui/501/com.airtty.netd = {
        \tactive count = 0
        \tpath = (submitted by smd.501)
        \ttype = Bundle
        \tstate = spawn scheduled
        \tbundle id = com.airtty.mac
        \tprogram = Contents/Helpers/sshmon-netd
        \tparent bundle version = 28
        \targuments = {
        \t\tContents/Helpers/sshmon-netd
        \t}
        \tinherited environment = {
        \t\tSSH_AUTH_SOCK => /private/tmp/com.apple.launchd.example/Listeners
        \t}
        \tenvironment = {
        \t\tTRICKY_OPEN => value = {
        \t\tTRICKY_CLOSE => }
        \t}
        \tLWCR = {
        \t\t"reqs" => {
        \t\t\t"cdhash" => {
        \t\t\t\t"$in" => [
        \t\t\t\t\t0 = \t\t\t\t]
        \t\t\t}
        \t\t}
        \t\t"vers" => 1
        \t\t"comp" => 1
        \t\t"ccat" => 0
        \t}
        \tdomain = gui/501 [100003]
        \truns = 5079
        \tlast exit code = 78: EX_CONFIG
        \tjob state = spawn failed
        \tproperties = partial import | runatload | resolve program | needs LWCR update | has LWCR
        }
        """
        let service = LaunchctlPrintFixtureAgentService(stdout: lwcrFaultOutput)
        let controller = MeshDaemonController(
            isDemo: false,
            dataRoot: netd.dataRoot,
            ipcClient: netd.client,
            defaults: .init(),
            netdURLProvider: { netd.executable },
            launchAgentController: DaemonLaunchAgentController(service: service),
            startupTimeout: .seconds(5),
            recoveryDelay: AirTTYRecoveryPauses(holding: true).wait
        )
        addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }

        let ready = await controller.requireDaemon(silent: false)

        XCTAssertTrue(ready, controller.daemonLifecycleFeedback?.message ?? "")
        XCTAssertEqual(controller.runMode, .withApp)
        XCTAssertNotNil(controller.spawnedDaemon)
        XCTAssertGreaterThanOrEqual(service.printCalls, 2, "must parse .spawnFailed and perform the corroborating 2nd launchctl print probe")
        XCTAssertEqual(service.registerCalls, 0)
        XCTAssertEqual(service.kickstarts, [])
        XCTAssertEqual(try netd.launchArguments().count, 1)
        XCTAssertFalse(controller.netdNotices.isEmpty, "managed limitation notice must remain visible in .withApp mode")
    }

    @MainActor
    func testMacOS27LWCRRunningLaunchAgentVerifiesManagedOwnershipViaRealParser() async throws {
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let launchdPID = Int32(AirTTYFakeNetd.launchdStatusPID)
        let lwcrRunningOutput = """
        gui/501/com.airtty.netd = {
        \tactive count = 1
        \tpath = (submitted by smd.501)
        \ttype = Bundle
        \tstate = running
        \tpid = \(launchdPID)
        \tLWCR = {
        \t\t"reqs" => {
        \t\t\t"cdhash" => {
        \t\t\t\t"$in" => [
        \t\t\t\t\t0 = \t\t\t\t]
        \t\t\t}
        \t\t}
        \t\t"vers" => 1
        \t\t"comp" => 1
        \t\t"ccat" => 0
        \t}
        \truns = 1
        \tlast exit code = (never exited)
        \tjob state = running
        \tproperties = runatload | has LWCR
        }
        """
        let service = LaunchctlPrintFixtureAgentService(stdout: lwcrRunningOutput)
        let ipc = ControlledAuthIPCClient()
        ipc.setStatusResult(.success(MeshDaemonStatus(running: true, pid: Int(launchdPID))))
        let controller = MeshDaemonController(
            isDemo: false,
            dataRoot: netd.dataRoot,
            ipcClient: ipc,
            defaults: .init(),
            netdURLProvider: { netd.executable },
            launchAgentController: DaemonLaunchAgentController(service: service),
            startupTimeout: .seconds(5),
            recoveryDelay: AirTTYRecoveryPauses(holding: true).wait
        )
        addTeardownBlock { @MainActor in await controller.shutdown() }

        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: controller.controlSocketPath).deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let sockFD = try NetdNoticeTestFixtures.bindUnixSocket(at: controller.controlSocketPath)
        addTeardownBlock { Darwin.close(sockFD) }

        let ready = await controller.requireDaemon(silent: false)

        XCTAssertTrue(ready, controller.daemonLifecycleFeedback?.message ?? "")
        XCTAssertEqual(controller.runMode, .managed, "verifyOwnership must recognize a running macOS 27.2.1 LaunchAgent printing LWCR")
        XCTAssertNil(controller.spawnedDaemon)
        XCTAssertGreaterThanOrEqual(service.printCalls, 2)
        XCTAssertEqual(service.registerCalls, 0)
        XCTAssertEqual(service.kickstarts, [])
        XCTAssertEqual(try netd.launchArguments(), [])
        XCTAssertEqual(controller.netdNotices, [])
    }

    @MainActor
    func testFaultMachineHelperMissingOrRejectedTerminatesWithOriginalReasonWithoutLooping() async throws {
        // Case A: Bundled helper binary is missing.
        do {
            let netd = try AirTTYFakeNetd()
            addTeardownBlock { try netd.remove() }
            let missingBinary = netd.root.appendingPathComponent("missing-sshmon-netd")
            let agent = AirTTYMockLaunchAgentService(
                bundled: true,
                status: .enabled,
                initialJobState: .spawnFailed(runs: 3435, lastExitCode: 78),
                autoAdvanceJobOnKickstart: false
            )
            let ipc = ControlledAuthIPCClient()
            ipc.setStatusResult(.failure(MeshIPCError.daemonUnavailable))
            let controller = MeshDaemonController(
                isDemo: false,
                dataRoot: netd.dataRoot,
                ipcClient: ipc,
                defaults: .init(),
                netdURLProvider: { missingBinary },
                launchAgentController: DaemonLaunchAgentController(service: agent),
                recoveryDelay: AirTTYRecoveryPauses(holding: true).wait
            )
            addTeardownBlock { @MainActor in await controller.shutdown() }

            await controller.authenticate(
                isRegister: false,
                username: "ops",
                password: "ValidPassword123",
                totpCode: "",
                deviceName: "Mac",
                origin: .sidebarAccountSheet
            )
            XCTAssertFalse(controller.isBusy)
            XCTAssertEqual(ipc.loginCalls, 0)
            XCTAssertEqual(controller.daemonLifecycleFeedback?.kind, .daemonError)
            XCTAssertFalse((controller.daemonLifecycleFeedback?.message ?? "").isEmpty)
            XCTAssertLessThanOrEqual(agent.kickstarts.count, 1)
            XCTAssertFalse(agent.kickstarts.contains(true))
        }

        // Case B: Helper starts and exits immediately with code 78 (policy / launch constraint failure).
        do {
            let netd = try AirTTYFakeNetd(exitOnLaunch: [1: 78])
            addTeardownBlock { try netd.remove() }
            let agent = AirTTYMockLaunchAgentService(
                bundled: true,
                status: .enabled,
                initialJobState: .spawnFailed(runs: 3435, lastExitCode: 78),
                autoAdvanceJobOnKickstart: false
            )
            let pauses = AirTTYRecoveryPauses()
            // Exercise the real socket and exit race under the normal startup budget.
            // Only intercept business writes. A missing socket cannot prove an exit.
            let baseClient = netd.client
            let loginCount = OSAllocatedUnfairLock(initialState: 0)
            let ipc = FaultScenarioIPCClient(
                readiness: { timeout in try await baseClient.readiness(timeout: timeout) },
                login: {
                    loginCount.withLock { $0 += 1 }
                    throw MeshIPCError.daemonUnavailable
                }
            )
            let controller = netd.controller(client: ipc, launchAgent: agent, recovery: pauses)
            addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }

            let started = ContinuousClock.now
            await controller.authenticate(
                isRegister: false,
                username: "ops",
                password: "ValidPassword123",
                totpCode: "",
                deviceName: "Mac",
                origin: .sidebarAccountSheet
            )
            XCTAssertLessThan(started.duration(to: .now), .seconds(10))
            XCTAssertFalse(controller.isBusy)
            XCTAssertEqual(loginCount.withLock { $0 }, 0)
            XCTAssertEqual(try netd.launchArguments().count, 1, "failed candidate must not loop")
            XCTAssertEqual(pauses.pauses, [])
            XCTAssertEqual(controller.daemonLifecycleFeedback?.kind, .daemonError)
            XCTAssertTrue(
                controller.daemonLifecycleFeedback?.message.contains("78") == true,
                controller.daemonLifecycleFeedback?.message ?? ""
            )
        }
    }

    // MARK: - 2. Indeterminate vs Single Normal Starting State

    @MainActor
    func testIndeterminateAndNormalStartingStatesNeverTriggerDestructiveAction() async throws {
        // Case A: `.indeterminate` job state -> read-only probes up to budget, zero kickstart/spawn.
        do {
            let netd = try AirTTYFakeNetd()
            addTeardownBlock { try netd.remove() }
            let agent = AirTTYMockLaunchAgentService(
                bundled: true,
                status: .enabled,
                initialJobState: .indeterminate,
                autoAdvanceJobOnKickstart: false
            )
            let ipc = ControlledAuthIPCClient()
            ipc.setStatusResult(.failure(MeshIPCError.daemonUnavailable))
            let controller = netd.controller(client: ipc, launchAgent: agent, startupTimeout: .milliseconds(250))
            addTeardownBlock { @MainActor in await controller.shutdown() }

            let ready = await controller.requireDaemon()
            XCTAssertFalse(ready)
            XCTAssertEqual(agent.kickstarts, [], "indeterminate job must never be kickstarted")
            XCTAssertEqual(agent.registerCalls, 0)
            XCTAssertEqual(try netd.launchArguments(), [], "indeterminate job must not spawn a competing child")
            XCTAssertTrue(controller.daemonLifecycleFeedback?.isError == true || controller.lifecycleNotice != nil)
        }

        // Case B: Single normal `.starting` state that becomes `.running` and answers -> no child spawn.
        do {
            let netd = try AirTTYFakeNetd()
            addTeardownBlock { try netd.remove() }
            let launchdPID = Int32(AirTTYFakeNetd.launchdStatusPID)
            let agent = AirTTYMockLaunchAgentService(
                bundled: true,
                status: .enabled,
                initialJobState: .starting
            )
            let gate = NetdStatusRequestGate(maxExpectedRequests: 2)
            let ipc = ControlledAuthIPCClient(statusOverride: gate.nextStatus)
            let controller = netd.controller(client: ipc, launchAgent: agent, startupTimeout: .seconds(3))
            addTeardownBlock { @MainActor in await controller.shutdown() }

            try FileManager.default.createDirectory(
                at: URL(fileURLWithPath: controller.controlSocketPath).deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let task = Task { await controller.requireDaemon() }
            let probe1 = try await gate.nextRequest("initial probe while launchd is starting")
            let sockFD = try NetdNoticeTestFixtures.bindUnixSocket(at: controller.controlSocketPath)
            addTeardownBlock { Darwin.close(sockFD) }
            agent.setJobState(.running(DaemonLaunchAgentJobIdentity(pid: launchdPID, startSeconds: 10, startMicroseconds: 0)))
            probe1.respond(.failure(MeshIPCError.daemonUnavailable))

            let probe2 = try await gate.nextRequest("readiness probe after launchd publishes socket")
            probe2.respond(.success(MeshDaemonStatus(running: true, pid: Int(launchdPID))))

            let ready = try await withAirTTYTestDeadline("starting job finishes cleanly") { await task.value }
            XCTAssertTrue(ready)
            XCTAssertEqual(controller.runMode, .managed)
            XCTAssertEqual(agent.kickstarts, [], "already starting job must not be kickstarted")
            XCTAssertEqual(try netd.launchArguments(), [], "already starting job must not fall back to child")
        }
    }

    // MARK: - 3. Error Separation (Fatal IPC & Protocol Errors Never Degrade to `.unresponsive`)

    @MainActor
    func testFatalIPCAndProtocolErrorsNeverDegradeToUnresponsiveOrTriggerActions() async throws {
        struct ErrorCase {
            let label: String
            let error: any Error
            let expectedNotice: NetdNotice?
            let expectedFeedbackSubstring: String?
        }

        let cases: [ErrorCase] = [
            ErrorCase(
                label: "HTTP 403",
                error: MeshIPCError.apiError(statusCode: 403, message: "control endpoint forbidden"),
                expectedNotice: nil,
                expectedFeedbackSubstring: "control endpoint forbidden"
            ),
            ErrorCase(
                label: "Schema decodingFailed",
                error: MeshIPCError.decodingFailed("typeMismatch activePTYCount"),
                expectedNotice: nil,
                expectedFeedbackSubstring: "typeMismatch activePTYCount"
            ),
            ErrorCase(
                label: "Socket permission denied",
                error: MeshIPCError.socketPermissionDenied,
                expectedNotice: nil,
                expectedFeedbackSubstring: nil
            ),
            ErrorCase(
                label: "Peer UID mismatch",
                error: MeshIPCError.peerUIDMismatch,
                expectedNotice: nil,
                expectedFeedbackSubstring: nil
            ),
            ErrorCase(
                label: "Upgrade required (app)",
                error: NetdNoticeTestFixtures.upgradeRequired(.app),
                expectedNotice: .appUpdateRequired,
                expectedFeedbackSubstring: nil
            ),
            ErrorCase(
                label: "Upgrade required (localNetd)",
                error: NetdNoticeTestFixtures.upgradeRequired(.localNetd),
                expectedNotice: .restartPending(sessions: nil, featuresLimited: true),
                expectedFeedbackSubstring: nil
            ),
        ]

        for entry in cases {
            let netd = try AirTTYFakeNetd()
            addTeardownBlock { try netd.remove() }
            let agent = AirTTYMockLaunchAgentService(bundled: true, status: .enabled)
            let ipc = ControlledAuthIPCClient()
            if let connError = entry.error as? AirTTYConnError, connError.code == .upgradeRequired {
                ipc.setCachedUpgradeError(connError)
                ipc.setRenegotiationResult(.failure(connError))
            } else {
                ipc.setStatusResult(.failure(entry.error))
            }
            let controller = netd.controller(client: ipc, launchAgent: agent, startupTimeout: .milliseconds(300))
            addTeardownBlock { @MainActor in await controller.shutdown() }

            await controller.authenticate(
                isRegister: false,
                username: "ops",
                password: "ValidPassword123",
                totpCode: "",
                deviceName: "Mac",
                origin: .sidebarAccountSheet
            )

            XCTAssertNotEqual(controller.lifecycleNotice, .unresponsive, "\(entry.label) must never degrade to .unresponsive")
            XCTAssertEqual(ipc.loginCalls, 0, "\(entry.label) must not dispatch login")
            XCTAssertEqual(agent.kickstarts, [], "\(entry.label) must not kickstart launchd")
            XCTAssertEqual(agent.registerCalls, 0, "\(entry.label) must not re-register")
            XCTAssertEqual(try netd.launchArguments(), [], "\(entry.label) must not spawn child netd")

            if let expectedNotice = entry.expectedNotice {
                XCTAssertEqual(controller.lifecycleNotice, expectedNotice, entry.label)
            } else {
                XCTAssertEqual(controller.daemonLifecycleFeedback?.kind, .daemonError, entry.label)
                XCTAssertTrue(controller.daemonLifecycleFeedback?.isError == true, entry.label)
                if let expectedSubstring = entry.expectedFeedbackSubstring {
                    XCTAssertTrue(
                        controller.daemonLifecycleFeedback?.message.contains(expectedSubstring) == true,
                        "\(entry.label): \(controller.daemonLifecycleFeedback?.message ?? "nil")"
                    )
                }
            }
        }
    }

    // MARK: - 4. Bounded Single Startup Budget, Waiter Cancellation & Shutdown Guard

    @MainActor
    func testSingleStartupBudgetSharedAcrossLateWaitersAndCancellationDoesNotAbortSibling() async throws {
        // Part A: Probe + candidate launch share one startupTimeout; a late waiter does not reset the clock.
        do {
            let netd = try AirTTYFakeNetd()
            addTeardownBlock { try netd.remove() }
            let hold = try netd.holdNextSocketPublication()
            addTeardownBlock { hold.release() }
            let budget: Duration = .milliseconds(450)
            let controller = netd.controller(startupTimeout: budget)
            addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }

            let clock = ContinuousClock()
            let startedAt = clock.now
            let waiter1 = Task { await controller.requireDaemon() }
            try await hold.waitUntilParked()
            let waiter2 = Task { await controller.requireDaemon() }

            let (r1, r2) = await (waiter1.value, waiter2.value)
            let elapsed = startedAt.duration(to: clock.now)
            XCTAssertFalse(r1)
            XCTAssertFalse(r2)
            XCTAssertLessThan(elapsed, .seconds(3), "probe + candidate + late waiter must share one bounded budget, got \(elapsed)")
            XCTAssertEqual(try netd.launchArguments().count, 1)
        }

        // Part B: Cancelling waiter 1 does not abort the shared round for sibling waiter 2.
        do {
            let gate = NetdStatusRequestGate(maxExpectedRequests: 1)
            let ipc = ControlledAuthIPCClient(statusOverride: gate.nextStatus)
            let scratch = URL(fileURLWithPath: "/tmp/at-cancel-\(UUID().uuidString.prefix(8))", isDirectory: true)
            addTeardownBlock { try? FileManager.default.removeItem(at: scratch) }
            let controller = MeshDaemonController(
                isDemo: false,
                autoLaunchDaemon: false,
                dataRoot: AirTTYDataRoot.process.paths,
                customSocketPath: scratch.appendingPathComponent("c.sock").path,
                customStateDirectory: scratch.appendingPathComponent("state", isDirectory: true),
                ipcClient: ipc,
                defaults: .init()
            )
            addTeardownBlock { @MainActor in await controller.shutdown() }

            let waiter1 = Task { await controller.requireDaemon() }
            let request = try await gate.nextRequest("shared readiness probe")
            let waiter2 = Task { await controller.requireDaemon() }
            waiter1.cancel()

            request.respond(.success(MeshDaemonStatus(running: true, pid: 5501)))
            let (r1, r2) = try await withAirTTYTestDeadline("waiters settle after partial cancellation") {
                await (waiter1.value, waiter2.value)
            }
            XCTAssertFalse(r1, "cancelled waiter must return false")
            XCTAssertTrue(r2, "sibling waiter must still succeed on the shared round")
            XCTAssertEqual(gate.requestCount, 1)
            XCTAssertEqual(controller.status.pid, 5501)
        }

        // Part C: Shutdown while a probe is in flight prevents spawning a late child.
        do {
            let netd = try AirTTYFakeNetd()
            addTeardownBlock { try netd.remove() }
            let gate = NetdStatusRequestGate(maxExpectedRequests: 1)
            let ipc = ControlledAuthIPCClient(statusOverride: gate.nextStatus)
            let controller = netd.controller(client: ipc)

            let startup = Task { await controller.requireDaemon() }
            let request = try await gate.nextRequest("probe before shutdown")
            let shutdownTask = Task { await controller.shutdown(stopBackgroundDaemon: true) }
            request.respond(.failure(MeshIPCError.daemonUnavailable))

            let ready = try await withAirTTYTestDeadline("shutdown stops late child launch") {
                await shutdownTask.value
                return await startup.value
            }
            XCTAssertFalse(ready)
            XCTAssertNil(controller.spawnedDaemon)
            XCTAssertEqual(try netd.launchArguments(), [], "shutdown must prevent launching a late child")
        }
    }

    // MARK: - 5. Isolation Boundaries (Zero launchd Access)

    @MainActor
    func testCustomPathsAndUnbundledDirectColdStartNeverTouchLaunchd() async throws {
        // Custom socket/state paths on default root -> zero launchd access, launches child cleanly.
        do {
            let netd = try AirTTYFakeNetd()
            addTeardownBlock { try netd.remove() }
            let agent = AirTTYMockLaunchAgentService(bundled: true, status: .enabled)
            let controller = MeshDaemonController(
                isDemo: false,
                dataRoot: netd.dataRoot,
                customSocketPath: netd.socket.path,
                customStateDirectory: netd.stateDirectory,
                ipcClient: netd.client,
                defaults: .init(),
                netdURLProvider: { netd.executable },
                launchAgentController: DaemonLaunchAgentController(service: agent),
                recoveryDelay: AirTTYRecoveryPauses(holding: true).wait
            )
            addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }

            let ready = await controller.requireDaemon()
            XCTAssertTrue(ready, controller.daemonLifecycleFeedback?.message ?? "")
            XCTAssertEqual(controller.runMode, .withApp)
            XCTAssertNotNil(controller.spawnedDaemon)
            XCTAssertEqual(agent.serviceCalls, 0, "custom paths must never access launchd")
            XCTAssertEqual(controller.netdNotices, [])
        }

        // Unbundled plist on default root -> zero launchd access, launches child cleanly, no bogus registration error.
        do {
            let netd = try AirTTYFakeNetd()
            addTeardownBlock { try netd.remove() }
            let agent = AirTTYMockLaunchAgentService(bundled: false, status: .notFound)
            let controller = netd.controller(launchAgent: agent)
            addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }

            let ready = await controller.requireDaemon()
            XCTAssertTrue(ready, controller.daemonLifecycleFeedback?.message ?? "")
            XCTAssertEqual(controller.runMode, .withApp)
            XCTAssertNotNil(controller.spawnedDaemon)
            XCTAssertEqual(agent.serviceCalls, 0, "unbundled build must never access launchd")
            XCTAssertEqual(controller.netdNotices, [])
        }
    }
}

private final class FaultScenarioIPCClient: MeshIPCClientProtocol, @unchecked Sendable {
    private let readinessHandler: @Sendable (TimeInterval) async throws -> MeshDaemonReadiness
    private let loginHandler: @Sendable () async throws -> MeshDaemonStatus

    init(
        readiness: @escaping @Sendable (TimeInterval) async throws -> MeshDaemonReadiness,
        login: @escaping @Sendable () async throws -> MeshDaemonStatus
    ) {
        self.readinessHandler = readiness
        self.loginHandler = login
    }

    func readiness(timeout: TimeInterval) async throws -> MeshDaemonReadiness { try await readinessHandler(timeout) }
    func status(timeout: TimeInterval) async throws -> MeshDaemonStatus { try await readinessHandler(timeout).status }
    func renegotiateControl(timeout: TimeInterval) async throws {}
    func shutdown(timeout: TimeInterval) async throws {}
    func restart(confirmedSessions: [String], timeout: TimeInterval) async throws { throw MeshIPCError.daemonUnavailable }
    func restart(confirmedSessions: [String], verifyingPeer: @escaping @Sendable (Int32) -> Bool, timeout: TimeInterval) async throws {
        throw MeshIPCError.daemonUnavailable
    }
    func login(serverURL: String, username: String, password: String, deviceName: String, timeout: TimeInterval) async throws -> MeshDaemonStatus {
        try await loginHandler()
    }
    func loginWithTOTP(serverURL: String, username: String, password: String, totpCode: String?, deviceName: String, timeout: TimeInterval) async throws -> MeshDaemonStatus {
        try await loginHandler()
    }
    func register(serverURL: String, username: String, password: String, deviceName: String, timeout: TimeInterval) async throws -> MeshDaemonStatus {
        try await loginHandler()
    }
    func logout(timeout: TimeInterval) async throws -> MeshDaemonStatus { MeshDaemonStatus(running: true) }
    func updateSelfPolicy(_ policy: MeshNodeSelfPolicy, timeout: TimeInterval) async throws -> MeshDaemonStatus { MeshDaemonStatus(running: true) }
    func createShare(_ createRequest: MeshCreateShareRequest, timeout: TimeInterval) async throws -> MeshShareCodeInfo {
        MeshShareCodeInfo(id: "s", code: "AT-0000-0000", shareUrl: "", nodeId: createRequest.nodeId)
    }
    func revokeShare(shareID: String, timeout: TimeInterval) async throws {}
    func revokeGrant(grantID: String, timeout: TimeInterval) async throws {}
    func redeemShare(serverURL: String, code: String, timeout: TimeInterval) async throws -> MeshShareGrantInfo {
        MeshShareGrantInfo(id: "g", code: code, nodeId: "n")
    }
    func pingPeer(nodeID: String, timeout: TimeInterval) async throws -> MeshPeerRuntimeStatus {
        MeshPeerRuntimeStatus(node: MeshNodeInfo(id: nodeID, name: "Peer", online: true), route: AirTTYRoute(kind: .meshDirect, engine: .netd, rttMs: 5, peerService: .peer, observedAt: .now))
    }
    func refreshPeers(timeout: TimeInterval) async throws -> MeshDaemonStatus { try await status(timeout: timeout) }
    func reportSnapshots(_ request: MeshSnapshotReportRequest, timeout: TimeInterval) async throws -> MeshSnapshotReportResponse {
        MeshSnapshotReportResponse(ok: true, nextIntervalSeconds: 15)
    }
    func createWatchToken(timeout: TimeInterval) async throws -> MeshWatchTokenResponse {
        MeshWatchTokenResponse(token: "smw_0000", createdAt: "2026-12-27T00:00:00Z")
    }
}

/// Real `SystemDaemonLaunchAgentService` backed by a sanitized `launchctl print`
/// stdout fixture so end-to-end lifecycle tests exercise the production parser.
private final class LaunchctlPrintFixtureAgentService: DaemonLaunchAgentServicing, @unchecked Sendable {
    private struct Counts {
        var printCalls = 0
        var registerCalls = 0
        var kickstarts: [Bool] = []
    }

    let plistName: String = DaemonLaunchAgentController.defaultPlistName
    let isPlistBundled = true

    private let status: DaemonLaunchAgentStatus
    private let counts = OSAllocatedUnfairLock(initialState: Counts())
    private let systemService: SystemDaemonLaunchAgentService

    init(
        status: DaemonLaunchAgentStatus = .enabled,
        stdout: String,
        processStartTime: @escaping @Sendable (Int32) -> (UInt64, UInt64)? = { pid in
            (1_735_260_000 + UInt64(pid), 42_000)
        }
    ) {
        self.status = status
        let counts = self.counts
        let payload = Data(stdout.utf8)
        self.systemService = SystemDaemonLaunchAgentService(
            plistName: DaemonLaunchAgentController.defaultPlistName,
            allowsLaunchdAccess: { true },
            isPlistBundled: { true },
            processRunner: { args, _ in
                if args.first == "print" {
                    counts.withLock { $0.printCalls += 1 }
                }
                return LaunchctlProcessOutput(terminationReason: .exit, terminationStatus: 0, stdout: payload)
            },
            processStartTime: processStartTime
        )
    }

    var printCalls: Int { counts.withLock { $0.printCalls } }
    var registerCalls: Int { counts.withLock { $0.registerCalls } }
    var kickstarts: [Bool] { counts.withLock { $0.kickstarts } }

    func matchesPeer(_ pid: Int32, expected: DaemonLaunchAgentJobIdentity) -> Bool {
        systemService.matchesPeer(pid, expected: expected)
    }

    func currentStatus() -> DaemonLaunchAgentStatus { status }

    func currentJobState() async -> DaemonLaunchAgentJobState {
        await systemService.currentJobState()
    }

    func register() throws {
        counts.withLock { $0.registerCalls += 1 }
    }

    func kickstart(restarting: Bool) async throws {
        counts.withLock { $0.kickstarts.append(restarting) }
    }

    func openLoginItemsSettings() {}
}
#endif
