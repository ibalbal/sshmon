#if !SSHMON_MAS
import Darwin
import Foundation
import SSHMonTestSupport
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

extension MacDaemonLifecycleTests {
    @MainActor
    func testDaemonExitDuringDownHandlingStartsReplacementWithoutSecondDown() async throws {
        let fixture = try AirTTYDaemonProcessFixture()
        addTeardownBlock { fixture.remove() }
        let requests = AirTTYDaemonStatusRequests()
        let ipc = SequencedUpgradeIPCClient(statuses: [], statusOverride: requests.status)
        let controller = fixture.controller(client: ipc)
        addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }

        let startup = Task { await controller.ensureDaemonRunningIfNeeded() }
        let absent = try await requests.next("initial daemon status probe")
        absent.respond(.failure(.daemonUnavailable))
        let ready = try await requests.next("initial socket status confirmation")
        let old = try XCTUnwrap(controller.spawnedDaemon)
        ready.respond(.success(MeshDaemonStatus(running: true, pid: Int(old.pid))))
        let started = await startup.value
        XCTAssertTrue(started)
        XCTAssertEqual(controller.status.pid, Int(old.pid))

        let (states, events) = AsyncStream<ConnectionEventState>.makeStream()
        controller.startObservingDaemonLink { states }
        let observer = try XCTUnwrap(controller.daemonLinkTask)
        events.yield(ConnectionEventState(link: .down))
        events.finish()

        let disconnected = try await requests.next("status probe after the only SSE down")
        XCTAssertTrue(old.isRunning)
        disconnected.respond(.failure(.daemonUnavailable))

        // Leave the old socket's confirmation pending so process exit must win.
        let pending = try await requests.next("readiness confirmation for the old socket")
        defer { pending.respond(.failure(.daemonUnavailable)) }
        XCTAssertEqual(Darwin.kill(old.pid, SIGKILL), 0)
        let oldExit = try await nextAirTTYTestEvent(
            old.exitEvents(), "old process exit", timeout: airTTYRealProcessTestHangLimit
        )
        XCTAssertEqual(oldExit, .status(128 + SIGKILL))

        let replacementReady = try await requests.next("replacement socket status confirmation")
        let replacement = try XCTUnwrap(controller.spawnedDaemon)
        XCTAssertNotEqual(replacement.pid, old.pid)
        replacementReady.respond(.success(MeshDaemonStatus(running: true, pid: Int(replacement.pid))))
        try await waitForAirTTYTerminalState("replacement daemon accepts the first status confirmation") {
            controller.status.running && controller.status.pid == Int(replacement.pid)
        }
        await observer.value
        XCTAssertTrue(controller.status.running)
        XCTAssertEqual(controller.status.pid, Int(replacement.pid))
        XCTAssertEqual(try fixture.launchArguments().count, 2)
    }

    @MainActor
    func testNewDaemonSocketStatusFailureReturnsWhileProcessIsRunning() async throws {
        try await assertStartupStatusFailure()
    }

    @MainActor
    func testDaemonExitDuringReadinessConfirmationReportsExitCode() async throws {
        try await assertStartupStatusFailure(exiting: SIGKILL)
    }

    @MainActor
    private func assertStartupStatusFailure(exiting signal: Int32? = nil) async throws {
        let fixture = try AirTTYDaemonProcessFixture()
        addTeardownBlock { fixture.remove() }
        let requests = AirTTYDaemonStatusRequests()
        let ipc = SequencedUpgradeIPCClient(statuses: [], statusOverride: requests.status)
        let controller = fixture.controller(client: ipc)
        addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }

        XCTAssertNil(AirTTYControlSocketIdentity(path: fixture.socket.path))
        let (completions, completed) = AsyncStream<Bool>.makeStream()
        let startup = Task {
            completed.yield(await controller.ensureDaemonRunningIfNeeded())
            completed.finish()
        }
        defer { startup.cancel() }
        let probe = try await requests.next("initial probe before spawning the daemon")
        probe.respond(.failure(.daemonUnavailable))
        let confirmation = try await requests.next("only status confirmation on the new socket")
        XCTAssertNotNil(AirTTYControlSocketIdentity(path: fixture.socket.path))
        let child = try XCTUnwrap(controller.spawnedDaemon)

        let statusError = MeshIPCError.socketPermissionDenied
        if let signal {
            XCTAssertEqual(Darwin.kill(child.pid, signal), 0)
            let exit = try await nextAirTTYTestEvent(child.exitEvents(), "child exit while status is pending")
            XCTAssertEqual(exit, .status(128 + signal))
        }
        confirmation.respond(.failure(statusError))

        // The test deadline is shorter than the startup deadline. An error
        // that waits for the live process or the startup deadline fails here.
        let started = try await nextAirTTYTestEvent(completions, "startup returns after its one status failure")
        XCTAssertFalse(started)
        XCTAssertTrue(controller.bannerIsError)
        XCTAssertEqual(controller.bannerSource, .daemonLifecycle)
        XCTAssertFalse(controller.status.running)
        let expectedDetail = signal.map { String(128 + $0) } ?? statusError.localizedDescription
        XCTAssertTrue(controller.bannerMessage.contains(expectedDetail), controller.bannerMessage)
        XCTAssertEqual(child.isRunning, signal == nil)
        XCTAssertEqual(ipc.recordedStatusTimeouts.count, 2, "One initial probe and one readiness confirmation")
        XCTAssertEqual(try fixture.launchArguments().count, 1)
    }

    @MainActor
    func testDaemonThatExitsBeforeReadinessReportsExitCodeWithoutRelaunching() async throws {
        let fixture = try AirTTYDaemonProcessFixture(exitBeforeReadiness: 23)
        addTeardownBlock { fixture.remove() }
        let controller = fixture.controller()
        addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }

        let started = await controller.ensureDaemonRunningIfNeeded()
        XCTAssertFalse(started)
        XCTAssertTrue(controller.bannerIsError)
        XCTAssertEqual(controller.bannerSource, .daemonLifecycle)
        XCTAssertTrue(controller.bannerMessage.contains("23"), controller.bannerMessage)
        XCTAssertFalse(controller.status.running)
        XCTAssertEqual(try fixture.launchArguments().count, 1)
    }

    @MainActor
    func testDetachedSetsidLaunchOmitsWatchPPIDAndSurvivesDefaultShutdown() async throws {
        let fixture = try AirTTYDaemonProcessFixture()
        addTeardownBlock { fixture.remove() }
        let controller = fixture.controller()
        addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }
        let started = await controller.ensureDaemonRunningIfNeeded()
        XCTAssertTrue(started)
        let child = try XCTUnwrap(controller.spawnedDaemon)
        XCTAssertEqual(controller.launchAgentController.lastLaunchMode, .detachedSetsid)

        var directoryStatus = stat()
        XCTAssertEqual(lstat(fixture.socketDirectory.path, &directoryStatus), 0)
        XCTAssertEqual(directoryStatus.st_mode & 0o777, mode_t(0o700))
        let arguments = try XCTUnwrap(fixture.launchArguments().first)
        XCTAssertFalse(arguments.contains("--watch-ppid"), String(arguments))
        XCTAssertTrue(arguments.contains("--control-socket \(fixture.socket.path)"), String(arguments))
        XCTAssertEqual(getsid(child.pid), child.pid, "Detached daemon must run in its own POSIX session")

        await controller.shutdown()
        XCTAssertTrue(child.isRunning, "Default shutdown must leave the detached daemon running")

        let stopController = fixture.controller()
        stopController.spawnedDaemon = child
        try await assertShutdown(stopController, child: child, expectedSignal: SIGTERM)
    }

    @MainActor
    func testShutdownEscalatesAfterTerminationGracePeriod() async throws {
        let fixture = try AirTTYDaemonProcessFixture(ignoresTermination: true)
        addTeardownBlock { fixture.remove() }
        let controller = fixture.controller()
        addTeardownBlock { @MainActor in await controller.shutdown(stopBackgroundDaemon: true) }
        let started = await controller.ensureDaemonRunningIfNeeded()
        XCTAssertTrue(started)
        let child = try XCTUnwrap(controller.spawnedDaemon)

        let clock = ContinuousClock()
        let start = clock.now
        try await assertShutdown(controller, child: child, expectedSignal: SIGKILL)
        XCTAssertGreaterThanOrEqual(start.duration(to: clock.now), SpawnedDaemonHandle.stopGracePeriod)
    }

    @MainActor
    private func assertShutdown(
        _ controller: MeshDaemonController,
        child: SpawnedDaemonHandle,
        expectedSignal: Int32
    ) async throws {
        addTeardownBlock {
            if child.isRunning { await child.stop(forceOnTimeout: true) }
        }
        await controller.shutdown(stopBackgroundDaemon: true)
        XCTAssertFalse(child.isRunning, "Async shutdown returns after the child exits")
        let exit = try await nextAirTTYTestEvent(
            child.exitEvents(), "process exit after explicit shutdown", timeout: airTTYRealProcessTestHangLimit
        )
        XCTAssertEqual(exit, .status(128 + expectedSignal))
    }
}

private struct AirTTYDaemonProcessFixture {
    let root: URL
    let executable: URL
    let socketDirectory: URL
    let socket: URL
    let arguments: URL

    init(ignoresTermination: Bool = false, exitBeforeReadiness: Int32? = nil) throws {
        root = URL(fileURLWithPath: "/tmp/at-lifecycle-\(UUID().uuidString.prefix(8))", isDirectory: true)
        executable = root.appendingPathComponent("sshmon-netd")
        socketDirectory = root.appendingPathComponent("run", isDirectory: true)
        socket = socketDirectory.appendingPathComponent("c.sock")
        arguments = root.appendingPathComponent("launches")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let launch = """
        #!/bin/sh
        printf '%s\\n' "$*" >> "\(arguments.path)"
        """
        let stayOpen = """
        \(ignoresTermination ? "trap '' TERM" : "")
        umask 0177
        /bin/rm -f "$5"
        exec /usr/bin/nc -d -lU "$5"
        """
        let body = exitBeforeReadiness.map { "exit \($0)" } ?? stayOpen
        try (launch + "\n" + body + "\n").write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    }

    @MainActor
    func controller(client: (any MeshIPCClientProtocol)? = nil) -> MeshDaemonController {
        let fallback = MacDaemonLifecycleTests.SequencedUpgradeIPCClient(statuses: []) {
            var info = stat()
            guard lstat(socket.path, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK else {
                throw MeshIPCError.daemonUnavailable
            }
            return MeshDaemonStatus(running: true)
        }
        return MeshDaemonController(
            isDemo: false,
            customSocketPath: socket.path,
            customStateDirectory: root.appendingPathComponent("state", isDirectory: true),
            ipcClient: client ?? fallback,
            netdURLProvider: { executable }
        )
    }

    func launchArguments() throws -> [Substring] {
        try String(contentsOf: arguments, encoding: .utf8).split(separator: "\n")
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}

private final class AirTTYDaemonStatusRequests: Sendable {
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
