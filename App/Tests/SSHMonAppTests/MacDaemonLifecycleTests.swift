import AppKit
import Darwin
import Foundation
import IOKit.pwr_mgt
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonShared
@testable import SSHMonSSHMac

final class MacDaemonLifecycleTests: XCTestCase {

    // MARK: - Test Doubles

    private final class MockIdleSleepBackend: IdleSleepAssertionBackend, @unchecked Sendable {
        private let lock = NSLock()
        private var nextID: IOPMAssertionID = 100
        var shouldSucceed = true
        private(set) var acquiredReasons: [String] = []
        private(set) var acquiredIDs: [IOPMAssertionID] = []
        private(set) var releasedIDs: [IOPMAssertionID] = []

        func acquirePreventUserIdleSystemSleep(reason: String) -> IOPMAssertionID? {
            lock.withLock {
                guard shouldSucceed else { return nil }
                let id = nextID
                nextID += 1
                acquiredReasons.append(reason)
                acquiredIDs.append(id)
                return id
            }
        }

        func releaseAssertion(id: IOPMAssertionID) {
            lock.withLock {
                releasedIDs.append(id)
            }
        }
    }

    private final class MockLaunchAgentService: DaemonLaunchAgentServicing, @unchecked Sendable {
        let plistName: String = DaemonLaunchAgentController.defaultPlistName
        private let lock = NSLock()
        private var _bundled: Bool
        private var _status: DaemonLaunchAgentStatus
        private var _statusAfterRegister: DaemonLaunchAgentStatus
        private let registerError: (any Error)?
        private let startError: (any Error)?
        private(set) var registerCalls = 0
        private(set) var startCalls = 0
        private(set) var unregisterCalls = 0

        init(
            bundled: Bool,
            status: DaemonLaunchAgentStatus,
            statusAfterRegister: DaemonLaunchAgentStatus? = nil,
            registerError: (any Error)? = nil,
            startError: (any Error)? = nil
        ) {
            self._bundled = bundled
            self._status = status
            self._statusAfterRegister = statusAfterRegister ?? status
            self.registerError = registerError
            self.startError = startError
        }

        var isPlistBundled: Bool { lock.withLock { _bundled } }
        func currentStatus() -> DaemonLaunchAgentStatus { lock.withLock { _status } }

        func register() throws {
            try lock.withLock {
                registerCalls += 1
                if let registerError { throw registerError }
                _status = _statusAfterRegister
            }
        }

        func startRegistered() async throws {
            try lock.withLock {
                startCalls += 1
                if let startError { throw startError }
            }
        }

        func unregister() async throws {
            lock.withLock {
                unregisterCalls += 1
                _status = .notRegistered
            }
        }
    }

    private final class UpgradeProbeIPCClient: MeshIPCClientProtocol, @unchecked Sendable {
        private let lock = NSLock()
        var currentStatus: MeshDaemonStatus
        var isReachable = true
        var upgradedVersion: String = MeshDaemonStatus.minimumRequiredDaemonVersion
        private(set) var shutdownCalls = 0

        init(status: MeshDaemonStatus) {
            self.currentStatus = status
        }

        func setStatus(_ next: MeshDaemonStatus) {
            lock.withLock { currentStatus = next }
        }

        func status(timeout: TimeInterval) async throws -> MeshDaemonStatus {
            try lock.withLock {
                guard isReachable else { throw MeshIPCError.daemonUnavailable }
                return currentStatus
            }
        }

        func shutdown(timeout: TimeInterval) async throws {
            lock.withLock {
                shutdownCalls += 1
                currentStatus.version = upgradedVersion
                currentStatus.activePTYCount = 0
            }
        }

        func login(serverURL: String, username: String, password: String, deviceName: String, timeout: TimeInterval) async throws -> MeshDaemonStatus { currentStatus }
        func register(serverURL: String, username: String, password: String, deviceName: String, timeout: TimeInterval) async throws -> MeshDaemonStatus { currentStatus }
        func logout(timeout: TimeInterval) async throws -> MeshDaemonStatus { currentStatus }
        func updateSelfPolicy(_ policy: MeshNodeSelfPolicy, timeout: TimeInterval) async throws -> MeshDaemonStatus { currentStatus }
        func createShare(_ createRequest: MeshCreateShareRequest, timeout: TimeInterval) async throws -> MeshShareCodeInfo {
            MeshShareCodeInfo(id: "s", code: "AT-0000-0000", shareUrl: "airtty://share/AT-0000-0000", nodeId: createRequest.nodeId)
        }
        func revokeShare(shareID: String, timeout: TimeInterval) async throws {}
        func revokeGrant(grantID: String, timeout: TimeInterval) async throws {}
        func redeemShare(serverURL: String, code: String, timeout: TimeInterval) async throws -> MeshShareGrantInfo {
            MeshShareGrantInfo(id: "g", code: code, nodeId: "node-g")
        }
        func pingPeer(nodeID: String, timeout: TimeInterval) async throws -> MeshPeerRuntimeStatus {
            MeshPeerRuntimeStatus(node: MeshNodeInfo(id: nodeID, name: "Peer", online: true), linkType: .direct, rttMillis: 5)
        }
        func refreshPeers(timeout: TimeInterval) async throws -> MeshDaemonStatus { currentStatus }
        func reportSnapshots(_ request: MeshSnapshotReportRequest, timeout: TimeInterval) async throws -> MeshSnapshotReportResponse {
            MeshSnapshotReportResponse(ok: true, nextIntervalSeconds: 15)
        }
        func createWatchToken(timeout: TimeInterval) async throws -> MeshWatchTokenResponse {
            MeshWatchTokenResponse(token: "smw_0000", createdAt: "2026-12-07T00:00:00Z")
        }
    }

    // MARK: - Detached Launch & Shutdown

    #if !SSHMON_MAS
    @MainActor
    func testLaunchAgentControllerRegistrationAndFallbackStates() async {
        let unbundled = DaemonLaunchAgentController(
            service: MockLaunchAgentService(bundled: false, status: .notFound)
        )
        XCTAssertEqual(unbundled.ensureRegisteredIfBundled(), .notFound)

        let pendingApprovalService = MockLaunchAgentService(
            bundled: true,
            status: .notRegistered,
            statusAfterRegister: .requiresApproval
        )
        let pendingApproval = DaemonLaunchAgentController(service: pendingApprovalService)
        XCTAssertEqual(pendingApproval.ensureRegisteredIfBundled(), .requiresApproval)
        XCTAssertEqual(pendingApprovalService.registerCalls, 1)

        let failingService = MockLaunchAgentService(
            bundled: true,
            status: .notRegistered,
            registerError: NSError(domain: "SMAppService", code: 1, userInfo: [NSLocalizedDescriptionKey: "ad-hoc signature"])
        )
        let failing = DaemonLaunchAgentController(service: failingService)
        XCTAssertEqual(failing.ensureRegisteredIfBundled(), .notRegistered)
        XCTAssertNotNil(failing.lastError)

        let enabledService = MockLaunchAgentService(
            bundled: true,
            status: .notRegistered,
            statusAfterRegister: .enabled
        )
        let enabled = DaemonLaunchAgentController(service: enabledService)
        XCTAssertEqual(enabled.ensureRegisteredIfBundled(), .enabled)
        XCTAssertNil(enabled.lastError)
        await enabled.unregister()
        XCTAssertEqual(enabledService.unregisterCalls, 1)
        XCTAssertEqual(enabled.status, .notRegistered)
    }

    @MainActor
    func testLaunchAgentStartHandlesFreshRegistrationAndAlreadyEnabledService() async {
        let newlyRegisteredService = MockLaunchAgentService(
            bundled: true, status: .notRegistered, statusAfterRegister: .enabled
        )
        let newlyRegistered = DaemonLaunchAgentController(service: newlyRegisteredService)
        let acceptedRegistration = await newlyRegistered.requestStartIfBundled()
        XCTAssertTrue(acceptedRegistration)
        XCTAssertEqual(newlyRegisteredService.registerCalls, 1)
        XCTAssertEqual(newlyRegisteredService.startCalls, 0)

        let enabledService = MockLaunchAgentService(bundled: true, status: .enabled)
        let enabled = DaemonLaunchAgentController(service: enabledService)
        let acceptedStart = await enabled.requestStartIfBundled()
        XCTAssertTrue(acceptedStart)
        XCTAssertEqual(enabledService.registerCalls, 0)
        XCTAssertEqual(enabledService.startCalls, 1)

        let unavailableService = MockLaunchAgentService(
            bundled: true, status: .enabled, startError: POSIXError(.EPERM)
        )
        let unavailable = DaemonLaunchAgentController(service: unavailableService)
        let acceptedUnavailableStart = await unavailable.requestStartIfBundled()
        XCTAssertFalse(acceptedUnavailableStart)
        XCTAssertEqual(unavailableService.startCalls, 1)
        XCTAssertNotNil(unavailable.lastError)
    }
    #endif

    // MARK: - Hot-Upgrade Precheck

    @MainActor
    func testHotUpgradePrecheckDefersUntilIdleAndSupportsRestartNow() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("at-upgrade-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fakeBinary = tempDir.appendingPathComponent("sshmon-netd")
        try Data("#!/bin/sh\n".utf8).write(to: fakeBinary)

        let ipc = UpgradeProbeIPCClient(
            status: MeshDaemonStatus(running: true, version: "0.7.0", pid: 99999, activePTYCount: 2)
        )
        let suiteName = "com.airtty.tests.upgrade.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let controller = MeshDaemonController(
            isDemo: false,
            autoLaunchDaemon: true,
            customSocketPath: tempDir.appendingPathComponent("c.sock").path,
            customStateDirectory: tempDir.appendingPathComponent("mesh", isDirectory: true),
            ipcClient: ipc,
            defaults: defaults,
            netdURLProvider: { fakeBinary },
            allowUpgradeCheckWithInjectedClient: true
        )
        addTeardownBlock { @MainActor in await controller.shutdown() }

        var notified: [MeshDaemonController.PendingDaemonUpgrade] = []
        controller.onPendingDaemonUpgrade = { notified.append($0) }

        let ready = await controller.ensureDaemonRunningIfNeeded(silent: false)
        XCTAssertTrue(ready)
        XCTAssertEqual(ipc.shutdownCalls, 0, "Must not blindly kill daemon while activePTYCount > 0")
        XCTAssertEqual(controller.pendingDaemonUpgrade?.activePTYCount, 2)
        XCTAssertEqual(controller.pendingDaemonUpgrade?.reason, .incompatibleVersion)
        XCTAssertEqual(controller.pendingDaemonUpgrade?.deferredUntilIdle, false)
        XCTAssertEqual(notified.count, 1)

        // Choose deferUntilIdle; while PTY count drops from 2 -> 1, still must not restart.
        await controller.handlePendingDaemonUpgrade(.deferUntilIdle)
        XCTAssertEqual(controller.pendingDaemonUpgrade?.deferredUntilIdle, true)
        ipc.setStatus(MeshDaemonStatus(running: true, version: "0.7.0", pid: 99999, activePTYCount: 1))
        await controller.refreshStatusSilently()
        XCTAssertEqual(ipc.shutdownCalls, 0)
        XCTAssertEqual(controller.pendingDaemonUpgrade?.activePTYCount, 1)

        // Dropping to activePTYCount == 0 triggers deferred upgrade automatically.
        ipc.setStatus(MeshDaemonStatus(running: true, version: "0.7.0", pid: 99999, activePTYCount: 0))
        await controller.refreshStatusSilently()
        for _ in 0..<30 {
            if ipc.shutdownCalls > 0 && controller.pendingDaemonUpgrade == nil { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(ipc.shutdownCalls, 1)
        XCTAssertNil(controller.pendingDaemonUpgrade)

        // Bridge upgrade precheck blocks when PTYs are active, then restartNow proceeds.
        ipc.setStatus(MeshDaemonStatus(running: true, version: MeshDaemonStatus.minimumRequiredDaemonVersion, pid: 99999, activePTYCount: 1))
        let restarted = await controller.restartDaemonForBridgeUpgrade()
        XCTAssertFalse(restarted)
        XCTAssertEqual(controller.pendingDaemonUpgrade?.reason, .bridgeUpgradeRequested)
        XCTAssertEqual(ipc.shutdownCalls, 1)

        let forced = await controller.handlePendingDaemonUpgrade(.restartNow)
        XCTAssertTrue(forced)
        XCTAssertEqual(ipc.shutdownCalls, 2)
        XCTAssertNil(controller.pendingDaemonUpgrade)
    }

    // MARK: - Default Socket Path & Menu Shortcut

    @MainActor
    func testMainMenuHasQuitAndStopBackgroundDaemonOptCmdQAndPreservesCmdK() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let delegate = ApplicationDelegate()
        delegate.configureForTesting(model: model)
        defer { Task { await model.shutdown() } }

        let mainMenu = try XCTUnwrap(NSApp.mainMenu)
        let appMenu = try XCTUnwrap(mainMenu.items.first?.submenu)
        let quitAndStop = try XCTUnwrap(appMenu.items.first {
            $0.action == #selector(ApplicationDelegate.quitAndStopBackgroundDaemon(_:))
        })
        XCTAssertEqual(quitAndStop.title, "退出并停止后台会话")
        XCTAssertEqual(quitAndStop.keyEquivalent, "q")
        XCTAssertEqual(quitAndStop.keyEquivalentModifierMask, [.command, .option])
        XCTAssertTrue(delegate.validateMenuItem(quitAndStop))

        let shellMenu = try XCTUnwrap(mainMenu.item(withTitle: "终端")?.submenu)
        let clearItem = try XCTUnwrap(shellMenu.item(withTitle: "清屏"))
        XCTAssertEqual(clearItem.keyEquivalent, "k")
        XCTAssertEqual(clearItem.action, #selector(SSHShellView.sshmonClearScrollback(_:)))

        let defaultController = MeshDaemonController(isDemo: true)
        XCTAssertEqual(defaultController.controlSocketPath, DaemonSocketPathResolver.resolvePath())
    }

    // MARK: - Idle Sleep Assertion Controller

    @MainActor
    func testIdleSleepAssertionControllerLifecycleWithMockBackend() {
        let backend = MockIdleSleepBackend()
        var controller: IdleSleepAssertionController? = IdleSleepAssertionController(
            isEnabled: false,
            defaults: nil,
            persistPreference: false,
            backend: backend
        )

        // Disabled with active sessions -> no assertion.
        controller?.updateActiveSessionCount(2)
        XCTAssertFalse(controller?.isAssertionActive ?? true)
        XCTAssertNil(controller?.statusText)
        XCTAssertTrue(backend.acquiredIDs.isEmpty)

        // Enable with 2 active sessions -> acquire once.
        controller?.setEnabled(true)
        XCTAssertTrue(controller?.isAssertionActive ?? false)
        XCTAssertEqual(controller?.statusText, "因 2 个活跃会话保持唤醒")
        XCTAssertEqual(backend.acquiredIDs.count, 1)
        XCTAssertTrue(controller?.scopeDisclaimer.contains("空闲休眠") ?? false)

        // Increasing 2 -> 4 reuses the existing assertion without leaking a second one.
        controller?.updateActiveSessionCount(4)
        XCTAssertEqual(backend.acquiredIDs.count, 1)
        XCTAssertEqual(controller?.statusText, "因 4 个活跃会话保持唤醒")

        // Dropping to 0 releases assertion.
        controller?.updateActiveSessionCount(0)
        XCTAssertFalse(controller?.isAssertionActive ?? true)
        XCTAssertNil(controller?.statusText)
        XCTAssertEqual(backend.releasedIDs, [100])

        // Re-acquire then disable releases assertion.
        controller?.updateActiveSessionCount(1)
        XCTAssertEqual(backend.acquiredIDs, [100, 101])
        XCTAssertEqual(controller?.statusText, "因 1 个活跃会话保持唤醒")
        controller?.setEnabled(false)
        XCTAssertFalse(controller?.isAssertionActive ?? true)
        XCTAssertEqual(backend.releasedIDs, [100, 101])

        // Re-acquire then terminate releases and blocks subsequent acquisitions.
        controller?.setEnabled(true)
        XCTAssertEqual(backend.acquiredIDs, [100, 101, 102])
        controller?.releaseForTermination()
        XCTAssertFalse(controller?.isAssertionActive ?? true)
        XCTAssertEqual(backend.releasedIDs, [100, 101, 102])
        controller?.updateActiveSessionCount(5)
        XCTAssertEqual(backend.acquiredIDs.count, 3)

        // Separate instance deallocation releases assertion automatically.
        controller = IdleSleepAssertionController(
            isEnabled: true,
            defaults: nil,
            persistPreference: false,
            backend: backend
        )
        controller?.updateActiveSessionCount(1)
        XCTAssertEqual(backend.acquiredIDs.last, 103)
        controller = nil
        XCTAssertEqual(backend.releasedIDs.last, 103)
    }
}
