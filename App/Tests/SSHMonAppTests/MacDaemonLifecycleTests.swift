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

    // MARK: - LaunchAgent Controller

    #if !SSHMON_MAS
    @MainActor
    func testLaunchAgentControllerRegistrationStates() async {
        let unbundled = DaemonLaunchAgentController(service: AirTTYMockLaunchAgentService(bundled: false, status: .notFound))
        XCTAssertEqual(unbundled.ensureRegisteredIfBundled(), .notFound)
        XCTAssertFalse(unbundled.canManage(controlSocketPath: "/tmp/x.sock", stateDirectory: URL(fileURLWithPath: "/tmp")))

        let pendingApprovalService = AirTTYMockLaunchAgentService(bundled: true, status: .notRegistered, statusAfterRegister: .requiresApproval)
        let pendingApproval = DaemonLaunchAgentController(service: pendingApprovalService)
        XCTAssertEqual(pendingApproval.ensureRegisteredIfBundled(), .requiresApproval)
        XCTAssertEqual(pendingApprovalService.registerCalls, 1)

        let failingService = AirTTYMockLaunchAgentService(
            bundled: true, status: .notRegistered,
            registerError: NSError(domain: "SMAppService", code: 1, userInfo: [NSLocalizedDescriptionKey: "ad-hoc signature"])
        )
        let failing = DaemonLaunchAgentController(service: failingService)
        XCTAssertEqual(failing.ensureRegisteredIfBundled(), .notRegistered)
        XCTAssertNotNil(failing.lastError)

        let enabledService = AirTTYMockLaunchAgentService(bundled: true, status: .notRegistered, statusAfterRegister: .enabled)
        let enabled = DaemonLaunchAgentController(service: enabledService)
        XCTAssertEqual(enabled.ensureRegisteredIfBundled(), .enabled)
        XCTAssertEqual(enabled.ensureRegisteredIfBundled(), .enabled)
        XCTAssertEqual(enabledService.registerCalls, 1, "an enabled agent is not registered again")
        XCTAssertNil(enabled.lastError)
        await enabled.unregister()
        XCTAssertEqual(enabledService.unregisterCalls, 1)
        XCTAssertEqual(enabled.status, .notRegistered)
    }

    /// The system service serves only the default paths, so a controller with
    /// any other paths never hands its netd to launchd.
    func testSystemLaunchAgentServesOnlyTheDefaultPaths() {
        let service = SystemDaemonLaunchAgentService()
        XCTAssertTrue(service.serves(
            controlSocketPath: AirTTYDataPaths.current().controlSocketPath,
            stateDirectory: AirTTYDataPaths.current().stateDirectory
        ))
        XCTAssertFalse(service.serves(
            controlSocketPath: "/tmp/airtty-other.sock",
            stateDirectory: AirTTYDataPaths.current().stateDirectory
        ))
        XCTAssertFalse(service.serves(
            controlSocketPath: AirTTYDataPaths.current().controlSocketPath,
            stateDirectory: URL(fileURLWithPath: "/tmp/airtty-other-state", isDirectory: true)
        ))
    }

    @MainActor
    func testLaunchAgentKickstartReportsFailure() async {
        let service = AirTTYMockLaunchAgentService(bundled: true, status: .enabled, kickstartError: POSIXError(.EPERM))
        let controller = DaemonLaunchAgentController(service: service)
        let started = await controller.start()
        XCTAssertFalse(started)
        XCTAssertNotNil(controller.lastError)
        XCTAssertEqual(service.kickstarts, [false])
    }
    #endif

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
        XCTAssertEqual(defaultController.controlSocketPath, AirTTYDataPaths.current().controlSocketPath)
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
