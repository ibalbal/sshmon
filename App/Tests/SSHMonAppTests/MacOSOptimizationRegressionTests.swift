import AppKit
import Combine
import Darwin
import Foundation
import Observation
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class MacOSOptimizationRegressionTests: XCTestCase {

    // MARK: - 1. MeshDaemonController netd.log (0600, >2MB rotation, symlink guard, >64KB non-Pipe stderr)

    @MainActor
    func testDaemonLogCreationPermissionsRotationAndSymlinkProtection() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sm-netdlog-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let suiteName = "com.sshmon.tests.netdlog.\(UUID().uuidString)"
        let testDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { testDefaults.removePersistentDomain(forName: suiteName) }

        let stateDir = tempDir.appendingPathComponent("mesh-state", isDirectory: true)
        let sockPath = tempDir.appendingPathComponent("ctrl.sock").path
        let controller = MeshDaemonController(
            isDemo: false,
            autoLaunchDaemon: false,
            customSocketPath: sockPath,
            customStateDirectory: stateDir,
            defaults: testDefaults
        )
        defer { controller.shutdown() }

        XCTAssertEqual(controller.daemonLogURL, stateDir.appendingPathComponent("netd.log"))

        let firstOpen = try controller.openDaemonLogFileHandle()
        XCTAssertEqual(firstOpen.startOffset, 0)
        try firstOpen.handle.write(contentsOf: Data("initial-line\n".utf8))
        try firstOpen.handle.close()

        var st = stat()
        XCTAssertEqual(Darwin.lstat(controller.daemonLogURL.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600, "netd.log must be restricted to 0600")

        let secondOpen = try controller.openDaemonLogFileHandle()
        XCTAssertEqual(secondOpen.startOffset, UInt64("initial-line\n".utf8.count))
        XCTAssertFalse(FileManager.default.fileExists(atPath: controller.daemonRotatedLogURL.path))

        let chunk = Data(repeating: UInt8(ascii: "A"), count: 64 * 1_024)
        for _ in 0..<33 {
            try secondOpen.handle.write(contentsOf: chunk)
        }
        try secondOpen.handle.close()

        let thirdOpen = try controller.openDaemonLogFileHandle()
        XCTAssertEqual(thirdOpen.startOffset, 0, "Rotated fresh netd.log must start at offset 0")
        try thirdOpen.handle.write(contentsOf: Data("post-rotate\n".utf8))
        try thirdOpen.handle.close()

        var rotatedStat = stat()
        XCTAssertEqual(Darwin.lstat(controller.daemonRotatedLogURL.path, &rotatedStat), 0, "netd.log.1 must exist after >2MB rotation")
        XCTAssertGreaterThan(Int64(rotatedStat.st_size), MeshDaemonController.maxDaemonLogBytes)
        XCTAssertEqual(rotatedStat.st_mode & 0o777, 0o600)

        let activeContent = try String(contentsOf: controller.daemonLogURL, encoding: .utf8)
        XCTAssertEqual(activeContent, "post-rotate\n")

        try FileManager.default.removeItem(at: controller.daemonLogURL)
        let victimURL = tempDir.appendingPathComponent("victim.txt")
        try Data("untouched".utf8).write(to: victimURL)
        try FileManager.default.createSymbolicLink(at: controller.daemonLogURL, withDestinationURL: victimURL)

        XCTAssertThrowsError(try controller.openDaemonLogFileHandle())
        XCTAssertEqual(try String(contentsOf: victimURL, encoding: .utf8), "untouched")
    }

    @MainActor
    func testDaemonStderrWritesOver64KBWithoutPipeDeadlockAndReadsFailureDiagnosticFromOffset() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sm-netdproc-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let suiteName = "com.sshmon.tests.netdproc.\(UUID().uuidString)"
        let testDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { testDefaults.removePersistentDomain(forName: suiteName) }

        let doneMarker = tempDir.appendingPathComponent("wrote-128kb.done")
        let mockNetd = tempDir.appendingPathComponent("mock-netd-heavy")
        let heavyScript = """
        #!/bin/sh
        /bin/dd if=/dev/zero bs=1024 count=140 2>/dev/null | LC_ALL=C /usr/bin/tr '\\0' 'X' >&2
        printf '\\nCOMPLETED_140KB_STDERR\\n' >&2
        /usr/bin/touch "\(doneMarker.path)"
        /bin/sleep 2
        """
        try Data(heavyScript.utf8).write(to: mockNetd)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockNetd.path)

        let ipcProbe = ToggleableStatusIPCClient(initiallyReachable: false, becomesReachableOnAttempt: 3)
        let stateDir = tempDir.appendingPathComponent("state-heavy", isDirectory: true)
        let sockPath = tempDir.appendingPathComponent("heavy.sock").path
        let heavyController = MeshDaemonController(
            isDemo: false,
            autoLaunchDaemon: true,
            customSocketPath: sockPath,
            customStateDirectory: stateDir,
            ipcClient: ipcProbe,
            defaults: testDefaults,
            netdURLProvider: { mockNetd }
        )
        defer { heavyController.shutdown(stopBackgroundDaemon: true) }

        let started = await heavyController.ensureDaemonRunningIfNeeded(silent: false)
        XCTAssertTrue(started)

        // Allow up to 5s (200 * 25ms) for detached /bin/sh + dd|tr startup under heavy parallel test CPU load;
        // fast path still returns on the first tick once doneMarker is written.
        for _ in 0..<200 {
            if FileManager.default.fileExists(atPath: doneMarker.path) { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let logData = (try? Data(contentsOf: heavyController.daemonLogURL)) ?? Data()
        let childExit = heavyController.spawnedDaemon?.terminationStatus.map(String.init) ?? "running"
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: doneMarker.path),
            "Daemon writing >64KB to stderr must not deadlock (logBytes=\(logData.count), exit=\(childExit))"
        )
        XCTAssertGreaterThan(logData.count, 140 * 1_024)
        XCTAssertTrue(String(decoding: logData.suffix(64), as: UTF8.self).contains("COMPLETED_140KB_STDERR"))
        heavyController.shutdown(stopBackgroundDaemon: true)

        let failStateDir = tempDir.appendingPathComponent("state-fail", isDirectory: true)
        try FileManager.default.createDirectory(at: failStateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let preexistingLog = failStateDir.appendingPathComponent("netd.log")
        try Data("OLD_STALE_LOG_LINE_MUST_NOT_APPEAR\n".utf8).write(to: preexistingLog)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: preexistingLog.path)

        let failingNetd = tempDir.appendingPathComponent("mock-netd-fail")
        let failMessage = "FATAL_BIND_ERROR: address already in use :: " + String(repeating: "Z", count: 320)
        let failScript = """
        #!/bin/sh
        printf '%s\\n' "\(failMessage)" >&2
        exit 2
        """
        try Data(failScript.utf8).write(to: failingNetd)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: failingNetd.path)

        let alwaysDownIPC = ToggleableStatusIPCClient(initiallyReachable: false, becomesReachableOnAttempt: nil)
        let failController = MeshDaemonController(
            isDemo: false,
            autoLaunchDaemon: true,
            customSocketPath: tempDir.appendingPathComponent("fail.sock").path,
            customStateDirectory: failStateDir,
            ipcClient: alwaysDownIPC,
            defaults: testDefaults,
            netdURLProvider: { failingNetd }
        )
        defer { failController.shutdown() }

        let failStarted = await failController.ensureDaemonRunningIfNeeded(silent: false)
        XCTAssertFalse(failStarted)
        XCTAssertTrue(failController.bannerIsError)
        XCTAssertFalse(failController.bannerMessage.contains("OLD_STALE_LOG_LINE_MUST_NOT_APPEAR"))
        XCTAssertTrue(failController.bannerMessage.contains("FATAL_BIND_ERROR: address already in use"))
        XCTAssertTrue(failController.bannerMessage.contains(String(repeating: "Z", count: 300)))
    }

    // MARK: - 2. Notification Click Routing (RuntimeOptions & AppModel)

    @MainActor
    func testNotificationUserInfoParsesUUIDAndAppModelBringsTargetHostFront() async throws {
        _ = NSApplication.shared
        let options = RuntimeOptions(isDemo: true)
        var receivedHostIDs: [UUID] = []
        options.onSelectHostNotification = { receivedHostIDs.append($0) }

        let targetUUID = UUID()
        options.handleNotificationUserInfo(["hostID": targetUUID.uuidString])
        options.handleNotificationUserInfo(["hostID": "not-a-valid-uuid"])
        options.handleNotificationUserInfo([:])
        XCTAssertEqual(receivedHostIDs, [targetUUID])

        let model = AppModel(isDemo: true)
        let hostA = model.servers[0].id
        let hostB = model.servers[1].id

        XCTAssertFalse(model.detachedHostIDs.contains(hostA))
        model.services.options.handleNotificationUserInfo(["hostID": hostA.uuidString])
        XCTAssertEqual(model.selectedID, hostA)
        XCTAssertFalse(model.detachedHostIDs.contains(hostA))
        XCTAssertEqual(model.workbenchState.selectedNodeID, hostA)
        model.workbenchWindowController?.detachAndClose()

        let workspace = try XCTUnwrap(model.openWorkspaceTerminal(for: hostB, inNewWindow: false))
        workspace.openServerTab(hostA)
        XCTAssertEqual(workspace.currentHostID, hostA)

        model.services.options.handleNotificationUserInfo(["hostID": hostB.uuidString])
        XCTAssertEqual(model.selectedID, hostB)
        XCTAssertEqual(workspace.currentHostID, hostB)
        XCTAssertFalse(model.detachedHostIDs.contains(hostB))

        await model.shutdown()
    }

    // MARK: - 3. WorkspaceWindowController Column Widths & Collapse Persistence

    @MainActor
    func testWorkspaceColumnWidthsAndMonitorCollapsePersistAcrossTabSwitchesAndUserDefaultsReload() async throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sm-ws-persist-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let suiteName = "com.sshmon.tests.workspace.columns.\(UUID().uuidString)"
        let testDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { testDefaults.removePersistentDomain(forName: suiteName) }

        let serverA = ServerDefinition(name: "prod-alpha", host: "10.0.0.11", username: "ops", authentication: .agent, usesSSHConfig: false)
        let serverB = ServerDefinition(name: "prod-beta", host: "10.0.0.12", username: "ops", authentication: .agent, usesSSHConfig: false)

        let model1 = AppModel(
            isDemo: false, sharedDirectory: tempDir, autoLaunchMeshDaemon: false,
            customDefaults: testDefaults, initialServers: [serverA, serverB]
        )

        let workspace1 = try XCTUnwrap(model1.openWorkspaceTerminal(for: serverA.id))
        workspace1.openSFTP(for: serverA.id)
        XCTAssertNil(workspace1.customMonitorWidth)
        XCTAssertTrue(workspace1.monitorCollapsed, "Fresh WorkspaceWindowController defaults monitorCollapsed = true")
        XCTAssertEqual(workspace1.presentation.monitorWidth, 0, accuracy: 0.5)
        workspace1.toggleMonitorCollapsed()
        XCTAssertEqual(workspace1.presentation.monitorWidth, ServerDetailLayout.terminalMonitorWidth, accuracy: 0.5)
        XCTAssertEqual(workspace1.sftpWidth, ServerDetailLayout.defaultSFTPWidth, accuracy: 0.5)

        workspace1.presentation.applyInteractiveColumnWidths(monitorWidth: 316, sftpWidth: 392)
        workspace1.applyAdjustedColumnWidths(monitor: 316, sftp: 392)
        XCTAssertEqual(workspace1.customMonitorWidth, 316)
        XCTAssertEqual(workspace1.sftpWidth, 392)

        workspace1.addSameServerTab()
        XCTAssertEqual(workspace1.presentation.monitorWidth, 316, accuracy: 0.5)
        XCTAssertEqual(workspace1.presentation.sftpWidth, 392, accuracy: 0.5)

        workspace1.openServerTab(serverB.id)
        XCTAssertEqual(workspace1.currentHostID, serverB.id)
        XCTAssertEqual(workspace1.presentation.monitorWidth, 316, accuracy: 0.5)
        XCTAssertEqual(workspace1.presentation.sftpWidth, 392, accuracy: 0.5)

        let firstTabID = try XCTUnwrap(workspace1.openTabs.first?.id)
        workspace1.selectTab(firstTabID)
        XCTAssertEqual(workspace1.presentation.monitorWidth, 316, accuracy: 0.5)
        XCTAssertEqual(workspace1.presentation.sftpWidth, 392, accuracy: 0.5)

        workspace1.toggleMonitorCollapsed()
        XCTAssertTrue(workspace1.monitorCollapsed)
        XCTAssertEqual(workspace1.presentation.monitorWidth, 0, accuracy: 0.5)
        XCTAssertEqual(workspace1.customMonitorWidth, 316)

        workspace1.toggleMonitorCollapsed()
        XCTAssertFalse(workspace1.monitorCollapsed)
        XCTAssertEqual(workspace1.presentation.monitorWidth, 316, accuracy: 0.5)

        workspace1.toggleMonitorCollapsed()
        XCTAssertTrue(workspace1.monitorCollapsed)
        XCTAssertEqual(testDefaults.double(forKey: WorkspaceWindowController.monitorWidthDefaultsKey), 316, accuracy: 0.5)
        XCTAssertEqual(testDefaults.double(forKey: WorkspaceWindowController.sftpWidthDefaultsKey), 392, accuracy: 0.5)
        XCTAssertTrue(testDefaults.bool(forKey: WorkspaceWindowController.monitorCollapsedDefaultsKey))

        await model1.shutdown()

        let model2 = AppModel(
            isDemo: false, sharedDirectory: tempDir, autoLaunchMeshDaemon: false,
            customDefaults: testDefaults, initialServers: [serverA, serverB]
        )
        let workspace2 = WorkspaceWindowController(model: model2, initialHostID: serverA.id)
        XCTAssertEqual(workspace2.customMonitorWidth, 316)
        XCTAssertEqual(workspace2.sftpWidth, 392)
        XCTAssertTrue(workspace2.monitorCollapsed)

        workspace2.openTerminal(for: serverA.id, focus: false)
        workspace2.openSFTP(for: serverA.id, focus: false)
        XCTAssertEqual(workspace2.presentation.monitorWidth, 0, accuracy: 0.5)
        XCTAssertEqual(workspace2.presentation.sftpWidth, 392, accuracy: 0.5)

        workspace2.toggleMonitorCollapsed()
        XCTAssertFalse(workspace2.monitorCollapsed)
        XCTAssertEqual(workspace2.presentation.monitorWidth, 316, accuracy: 0.5)

        workspace2.forceCloseAndDisconnect()
        await model2.shutdown()
    }
}

private final class ToggleableStatusIPCClient: MeshIPCClientProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var attempts = 0
    private let initiallyReachable: Bool
    private let becomesReachableOnAttempt: Int?

    init(initiallyReachable: Bool, becomesReachableOnAttempt: Int?) {
        self.initiallyReachable = initiallyReachable
        self.becomesReachableOnAttempt = becomesReachableOnAttempt
    }

    func status(timeout: TimeInterval) async throws -> MeshDaemonStatus {
        let ok = lock.withLock { () -> Bool in
            attempts += 1
            if initiallyReachable { return true }
            if let threshold = becomesReachableOnAttempt, attempts >= threshold { return true }
            return false
        }
        guard ok else { throw MeshIPCError.daemonUnavailable }
        return MeshDaemonStatus(running: true, loggedIn: false)
    }
    func login(serverURL: String, username: String, password: String, deviceName: String, timeout: TimeInterval) async throws -> MeshDaemonStatus {
        MeshDaemonStatus(running: true, loggedIn: true, serverUrl: serverURL)
    }
    func register(serverURL: String, username: String, password: String, deviceName: String, timeout: TimeInterval) async throws -> MeshDaemonStatus {
        MeshDaemonStatus(running: true, loggedIn: true, serverUrl: serverURL)
    }
    func logout(timeout: TimeInterval) async throws -> MeshDaemonStatus { MeshDaemonStatus(running: true, loggedIn: false) }
    func updateSelfPolicy(_ policy: MeshNodeSelfPolicy, timeout: TimeInterval) async throws -> MeshDaemonStatus {
        MeshDaemonStatus(running: true, loggedIn: true, selfPolicy: policy)
    }
    func createShare(_ createRequest: MeshCreateShareRequest, timeout: TimeInterval) async throws -> MeshShareCodeInfo {
        MeshShareCodeInfo(id: "s", code: "AT-0000-0000", shareUrl: "airtty://share/AT-0000-0000", nodeId: createRequest.nodeId)
    }
    func revokeShare(shareID: String, timeout: TimeInterval) async throws {}
    func revokeGrant(grantID: String, timeout: TimeInterval) async throws {}
    func redeemShare(serverURL: String, code: String, timeout: TimeInterval) async throws -> MeshShareGrantInfo {
        MeshShareGrantInfo(id: "g", code: code, nodeId: "node")
    }
    func pingPeer(nodeID: String, timeout: TimeInterval) async throws -> MeshPeerRuntimeStatus {
        MeshPeerRuntimeStatus(node: MeshNodeInfo(id: nodeID, name: "Peer", online: true), linkType: .direct, rttMillis: 4)
    }
    func refreshPeers(timeout: TimeInterval) async throws -> MeshDaemonStatus { MeshDaemonStatus(running: true, loggedIn: true) }
    func reportSnapshots(_ request: MeshSnapshotReportRequest, timeout: TimeInterval) async throws -> MeshSnapshotReportResponse {
        MeshSnapshotReportResponse(ok: true, nextIntervalSeconds: 15)
    }
    func createWatchToken(timeout: TimeInterval) async throws -> MeshWatchTokenResponse {
        MeshWatchTokenResponse(token: "smw_000000000000000000000000000000000000000000000000", createdAt: "2026-11-26T00:00:00Z")
    }
}
