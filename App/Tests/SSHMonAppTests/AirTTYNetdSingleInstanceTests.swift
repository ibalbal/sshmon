#if !SSHMON_MAS
import Darwin
import Foundation
import SSHMonSSHMac
import SSHMonTestSupport
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore

/// One netd per state directory with the real sshmon-netd, in "with App"
/// mode (P2-11 patches F, F.1, F.2): an answering netd is used, the App's
/// quit ends its child, a held lock is reported, and a replaced executable
/// restarts by itself.
@MainActor
final class AirTTYNetdSingleInstanceTests: XCTestCase {
    private struct Scratch {
        let root: URL
        var socketPath: String { root.appendingPathComponent("netd.sock").path }
        var stateDirectory: URL { root.appendingPathComponent("state", isDirectory: true) }
    }

    private func fixtureNetd() throws -> URL {
        guard let fixturePath = ProcessInfo.processInfo.environment["AIRTTY_NETD_KILL_FIXTURE_DIR"] else {
            throw XCTSkip("Set AIRTTY_NETD_KILL_FIXTURE_DIR to run the real-netd single-instance checks.")
        }
        let netd = URL(fileURLWithPath: fixturePath, isDirectory: true).appendingPathComponent("sshmon-netd")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: netd.path), netd.path)
        return netd
    }

    private func makeScratch() throws -> Scratch {
        let root = URL(fileURLWithPath: "/tmp/airtty-single-\(UUID().uuidString.prefix(12))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return Scratch(root: root)
    }

    private func controller(
        _ scratch: Scratch, netd: URL, startupTimeout: Duration = .seconds(10), recovery: AirTTYRecoveryPauses = AirTTYRecoveryPauses(holding: true)
    ) throws -> MeshDaemonController {
        let suiteName = "com.airtty.tests.netd-single.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { @MainActor in defaults.removePersistentDomain(forName: suiteName) }
        return MeshDaemonController(
            isDemo: false,
            customSocketPath: scratch.socketPath,
            customStateDirectory: scratch.stateDirectory,
            defaults: defaults,
            netdURLProvider: { netd },
            startupTimeout: startupTimeout,
            recoveryDelay: recovery.wait
        )
    }

    private func startChild(_ controller: MeshDaemonController) async throws -> SpawnedDaemonHandle {
        let started = await controller.ensureDaemonRunningIfNeeded()
        XCTAssertTrue(started, controller.bannerMessage)
        let child = try XCTUnwrap(controller.spawnedDaemon)
        XCTAssertEqual(controller.status.pid, Int(child.pid))
        return child
    }

    func testSecondAppUsesTheRunningNetdWithoutLaunchingAnother() async throws {
        let netd = try fixtureNetd()
        let scratch = try makeScratch()
        let first = try controller(scratch, netd: netd)
        addTeardownBlock { @MainActor in await first.shutdown(stopBackgroundDaemon: true) }
        let child = try await startChild(first)
        let socket = try XCTUnwrap(AirTTYControlSocketIdentity(path: scratch.socketPath))

        let second = try controller(scratch, netd: netd)
        addTeardownBlock { @MainActor in await second.shutdown() }
        let ready = await second.ensureDaemonRunningIfNeeded()

        XCTAssertTrue(ready, second.bannerMessage)
        XCTAssertNil(second.spawnedDaemon, "a second netd was launched")
        XCTAssertEqual(second.status.pid, Int(child.pid))
        XCTAssertEqual(AirTTYControlSocketIdentity(path: scratch.socketPath), socket)
        XCTAssertTrue(child.isRunning)
    }

    /// The App's quit closes the child's stdin; netd exits 0 by itself and the
    /// next App launches a new netd on the same state directory.
    func testAppQuitEndsItsNetdAndReleasesTheStateDirectory() async throws {
        let netd = try fixtureNetd()
        let scratch = try makeScratch()
        let first = try controller(scratch, netd: netd)
        let child = try await startChild(first)

        await first.shutdown()
        let exit = try await nextAirTTYTestEvent(child.exitEvents(), "netd exit at stdin EOF", timeout: airTTYRealProcessTestHangLimit)
        XCTAssertEqual(exit, .status(0))
        XCTAssertNil(AirTTYControlSocketIdentity(path: scratch.socketPath), "netd removed its socket")

        let next = try controller(scratch, netd: netd)
        addTeardownBlock { @MainActor in await next.shutdown(stopBackgroundDaemon: true) }
        let replacement = try await startChild(next)
        XCTAssertNotEqual(replacement.pid, child.pid)
    }

    /// Another process holds the lock and does not answer: netd waits half
    /// the startup deadline, exits 75, and the App reports it without touching
    /// the other process.
    func testLockHeldByAnUnresponsiveProcessIsReportedAfterTheLockWait() async throws {
        let netd = try fixtureNetd()
        let scratch = try makeScratch()
        try FileManager.default.createDirectory(at: scratch.stateDirectory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let outsider = Process()
        outsider.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        outsider.arguments = [
            "-e", "use Fcntl qw(:flock); open(my $l, '>>', $ARGV[0]) or exit 70; flock($l, LOCK_EX) or exit 71; $| = 1; print \"held\\n\"; <STDIN>;",
            scratch.stateDirectory.appendingPathComponent("netd.lock").path,
        ]
        let (outsiderInput, outsiderOutput) = (Pipe(), Pipe())
        outsider.standardInput = outsiderInput
        outsider.standardOutput = outsiderOutput
        try outsider.run()
        addTeardownBlock {
            try outsiderInput.fileHandleForWriting.close()
            outsider.waitUntilExit()
        }
        XCTAssertEqual(String(decoding: outsiderOutput.fileHandleForReading.availableData, as: UTF8.self), "held\n")

        let app = try controller(scratch, netd: netd, startupTimeout: .seconds(4))
        addTeardownBlock { @MainActor in await app.shutdown(stopBackgroundDaemon: true) }
        let started = await app.ensureDaemonRunningIfNeeded()

        XCTAssertFalse(started)
        XCTAssertEqual(app.lifecycleNotice, .lockedByAnotherProcess)
        XCTAssertTrue(outsider.isRunning, "the lock holder was left alone")
    }

    /// F.2/F.3 end to end: the executable is replaced while netd is idle;
    /// once two checks five seconds apart see the same runnable file, netd
    /// exits 76 and the App launches the new file at once.
    func testReplacedNetdRestartsItselfAndTheAppRelaunchesIt() async throws {
        let fixture = try fixtureNetd()
        let scratch = try makeScratch()
        let bundled = scratch.root.appendingPathComponent("sshmon-netd")
        try FileManager.default.copyItem(at: fixture, to: bundled)
        let pauses = AirTTYRecoveryPauses()
        let app = try controller(scratch, netd: bundled, recovery: pauses)
        addTeardownBlock { @MainActor in await app.shutdown(stopBackgroundDaemon: true) }
        let old = try await startChild(app)

        // A rebuild or App update writes a new file and renames it into place.
        let staged = scratch.root.appendingPathComponent(".staged-netd")
        try FileManager.default.copyItem(at: fixture, to: staged)
        XCTAssertEqual(Darwin.rename(staged.path, bundled.path), 0)

        let exit = try await nextAirTTYTestEvent(old.exitEvents(), "old netd exit after the replacement", timeout: airTTYRealProcessTestHangLimit)
        XCTAssertEqual(exit, .binaryReplaced)
        try await waitForAirTTYTerminalState("new netd answered", timeout: airTTYRealProcessTestHangLimit) {
            guard let replacement = app.spawnedDaemon, replacement !== old else { return false }
            return app.status.pid == Int(replacement.pid)
        }
        XCTAssertEqual(pauses.pauses, [], "76 relaunches without a backoff wait")
    }
}
#endif
