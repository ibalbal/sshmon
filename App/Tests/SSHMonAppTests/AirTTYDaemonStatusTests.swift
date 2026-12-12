import Foundation
import os
import SSHMonTestSupport
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

#if SSHMON_MAS
extension MacAppStoreSandboxComplianceTests {
    @MainActor
    func testRealCBridgeRefreshesSettingsFromDaemonStatusEvent() async throws {
        let runtime = try AirTTYInProcessRuntime.start(stateDirectory: Self.inProcessStateDirectory)
        let source = InProcessMeshIPCClient(meshCall: runtime.meshCall)
        let started = try await source.status()
        XCTAssertTrue(started.running)
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let observed = InProcessMeshIPCClient { request in
            let object = try JSONSerialization.jsonObject(with: Data(request.utf8)) as? [String: Any]
            if object?["path"] as? String == "/v1/status" {
                reads.withLock { $0 += 1 }
            }
            return try runtime.meshCall(request)
        }
        let controller = MeshDaemonController(
            isDemo: false, autoLaunchDaemon: false, customStateDirectory: Self.inProcessStateDirectory,
            inProcessClient: observed
        )
        addTeardownBlock { @MainActor in await controller.shutdown() }
        try await verifyAirTTYDaemonStatusRefresh(
            controller, service: runtime.connectionClient, mutationClient: source, test: self,
            statusReadCount: { reads.withLock { $0 } }
        )
    }
}
#else
@MainActor
final class AirTTYDaemonStatusTests: XCTestCase {
    func testRealUnixSocketRefreshesSettingsFromDaemonStatusEvent() async throws {
        guard let fixturePath = ProcessInfo.processInfo.environment["AIRTTY_NETD_KILL_FIXTURE_DIR"] else {
            throw XCTSkip("Set AIRTTY_NETD_KILL_FIXTURE_DIR to run the isolated real-netd daemonStatus test.")
        }
        let netd = URL(fileURLWithPath: fixturePath).appendingPathComponent("sshmon-netd")
        let scratch = URL(fileURLWithPath: "/tmp/airtty-status-\(UUID().uuidString.prefix(12))", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: scratch) }

        let suiteName = "com.airtty.tests.daemon-status.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { @MainActor in defaults.removePersistentDomain(forName: suiteName) }
        let socketPath = scratch.appendingPathComponent("netd.sock").path
        let stateDirectory = scratch.appendingPathComponent("state", isDirectory: true)
        let starter = MeshDaemonController(
            isDemo: false, customSocketPath: socketPath, customStateDirectory: stateDirectory,
            defaults: defaults, netdURLProvider: { netd }
        )
        addTeardownBlock { @MainActor in await starter.shutdown(stopBackgroundDaemon: true) }
        let started = await starter.ensureDaemonRunningIfNeeded()
        XCTAssertTrue(started, starter.bannerMessage)
        _ = try XCTUnwrap(starter.spawnedDaemon)

        let live = MeshIPCClient(socketPath: socketPath)
        let observed = MacDaemonLifecycleTests.SequencedUpgradeIPCClient(statuses: []) {
            try await live.status(timeout: 3)
        }
        let controller = MeshDaemonController(
            isDemo: false, autoLaunchDaemon: false, customSocketPath: socketPath,
            customStateDirectory: stateDirectory, ipcClient: observed, defaults: defaults
        )
        addTeardownBlock { @MainActor in await controller.shutdown() }
        let service = ConnectionClient(transport: UnixSocketTransport(
            socketPath: socketPath, stateDirectory: stateDirectory.path
        ))
        try await verifyAirTTYDaemonStatusRefresh(controller, service: service, mutationClient: live, test: self) {
            observed.recordedStatusTimeouts.count
        }
    }
}
#endif

@MainActor
private func verifyAirTTYDaemonStatusRefresh(
    _ controller: MeshDaemonController,
    service: ConnectionClient,
    mutationClient: any MeshIPCClientProtocol,
    test: XCTestCase,
    statusReadCount: @MainActor () -> Int
) async throws {
    let updates = await service.events.updates()
    let initial = try await nextAirTTYTestEvent(updates, "daemon status initial link", timeout: airTTYRealProcessTestHangLimit) { state in
        if case .up = state.link { return true }
        return false
    }
    let (feed, gate) = AsyncStream<ConnectionEventState>.makeStream()
    defer { gate.finish() }
    controller.startObservingDaemonLink { feed }
    let observer = try XCTUnwrap(controller.daemonLinkTask)
    gate.yield(initial)
    try await waitForAirTTYTerminalState("settings initial status", timeout: airTTYRealProcessTestHangLimit) {
        controller.status.running
    }
    let before = controller.status.selfPolicy
    XCTAssertFalse(controller.status.loggedIn)
    XCTAssertEqual(statusReadCount(), 1)

    // Change the Go daemon via a separate control call while withholding SSE delivery from the App.
    test.addTeardownBlock { _ = try await mutationClient.updateSelfPolicy(before) }
    var policy = before
    policy.allowHostMetrics.toggle()
    let committed = try await mutationClient.updateSelfPolicy(policy)
    XCTAssertEqual(committed.selfPolicy.allowHostMetrics, policy.allowHostMetrics)
    let changed = try await nextAirTTYTestEvent(updates, "same-epoch daemonStatus revision", timeout: airTTYRealProcessTestHangLimit) { state in
        guard state.link == initial.link, let revision = state.daemonStatusRevision else { return false }
        return revision > (initial.daemonStatusRevision ?? 0)
    }
    XCTAssertEqual(statusReadCount(), 1)
    XCTAssertEqual(controller.status.selfPolicy.allowHostMetrics, before.allowHostMetrics)

    gate.yield(changed)
    gate.finish()
    await observer.value
    XCTAssertEqual(statusReadCount(), 2)
    XCTAssertEqual(controller.status.selfPolicy.allowHostMetrics, policy.allowHostMetrics)
    let revision = try XCTUnwrap(changed.daemonStatusRevision)
    print("Q51 daemonStatus revision \(revision): 1 initial status read, 0 additional reads while holding the event, 1 read after delivery with settings updated in the same epoch.")
}
