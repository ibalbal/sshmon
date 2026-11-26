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
        let tempDir = URL(fileURLWithPath: "/tmp/sm-netdlog-\(UUID().uuidString.prefix(8))", isDirectory: true)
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

        // 1. Initial creation sets 0600 permissions and startOffset 0
        let firstOpen = try controller.openDaemonLogFileHandle()
        XCTAssertEqual(firstOpen.startOffset, 0)
        try firstOpen.handle.write(contentsOf: Data("initial-line\n".utf8))
        try firstOpen.handle.close()

        var st = stat()
        XCTAssertEqual(Darwin.lstat(controller.daemonLogURL.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600, "netd.log must be restricted to 0600")

        // 2. Reopening under 2 MB appends without rotating and records current offset
        let secondOpen = try controller.openDaemonLogFileHandle()
        XCTAssertEqual(secondOpen.startOffset, UInt64("initial-line\n".utf8.count))
        XCTAssertFalse(FileManager.default.fileExists(atPath: controller.daemonRotatedLogURL.path))

        // Write > 2 MB so the next launch rotates netd.log -> netd.log.1
        let chunk = Data(repeating: UInt8(ascii: "A"), count: 64 * 1_024)
        for _ in 0..<33 { // 33 * 64 KB = 2,112 KB > 2,048 KB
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

        // 3. Symlink guard: replacing netd.log with a symlink must throw and never write to target
        try FileManager.default.removeItem(at: controller.daemonLogURL)
        let victimURL = tempDir.appendingPathComponent("victim.txt")
        try Data("untouched".utf8).write(to: victimURL)
        try FileManager.default.createSymbolicLink(at: controller.daemonLogURL, withDestinationURL: victimURL)

        XCTAssertThrowsError(try controller.openDaemonLogFileHandle())
        XCTAssertEqual(try String(contentsOf: victimURL, encoding: .utf8), "untouched")
    }

    @MainActor
    func testDaemonStderrWritesOver64KBWithoutPipeDeadlockAndReadsFailureDiagnosticFromOffset() async throws {
        let tempDir = URL(fileURLWithPath: "/tmp/sm-netdproc-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let suiteName = "com.sshmon.tests.netdproc.\(UUID().uuidString)"
        let testDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { testDefaults.removePersistentDomain(forName: suiteName) }

        // Script writes >128 KB to stderr (which would deadlock forever on a 64 KB unread Pipe!)
        // and then writes a marker file to prove write(2) never blocked.
        let doneMarker = tempDir.appendingPathComponent("wrote-128kb.done")
        let mockNetd = tempDir.appendingPathComponent("mock-netd-heavy")
        let heavyScript = """
        #!/bin/sh
        dd if=/dev/zero bs=1024 count=140 2>/dev/null | tr '\\0' 'X' >&2
        printf '\\nCOMPLETED_140KB_STDERR\\n' >&2
        touch "\(doneMarker.path)"
        sleep 2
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

        let started = await heavyController.ensureDaemonRunningIfNeeded(silent: false)
        XCTAssertTrue(started)

        for _ in 0..<60 {
            if FileManager.default.fileExists(atPath: doneMarker.path) { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: doneMarker.path), "Daemon writing >64KB to stderr must not deadlock")
        let logData = try Data(contentsOf: heavyController.daemonLogURL)
        XCTAssertGreaterThan(logData.count, 140 * 1_024)
        XCTAssertTrue(String(decoding: logData.suffix(64), as: UTF8.self).contains("COMPLETED_140KB_STDERR"))
        heavyController.shutdown()

        // Verify startup failure reads up to 512 bytes starting strictly at logStartOffset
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
        // Old 240-byte truncation would cut off before 300 chars; 512-byte limit preserves full 364-char message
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

        // Verify AppModel wires RuntimeOptions.onSelectHostNotification end-to-end
        let model = AppModel(isDemo: true)
        let hostA = model.servers[0].id
        let hostB = model.servers[1].id

        // 1) Host not open in Workspace -> opens/shows detached panel for hostA
        XCTAssertFalse(model.detachedHostIDs.contains(hostA))
        model.services.options.handleNotificationUserInfo(["hostID": hostA.uuidString])
        XCTAssertEqual(model.selectedID, hostA)
        XCTAssertTrue(model.detachedHostIDs.contains(hostA))

        // 2) Host open in WorkspaceWindowController -> brings WorkspaceWindow front and selects hostB tab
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
        let tempDir = URL(fileURLWithPath: "/tmp/sm-ws-persist-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let suiteName = "com.sshmon.tests.workspace.columns.\(UUID().uuidString)"
        let testDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { testDefaults.removePersistentDomain(forName: suiteName) }

        let serverA = ServerDefinition(name: "prod-alpha", host: "10.0.0.11", username: "ops", authentication: .agent, usesSSHConfig: false)
        let serverB = ServerDefinition(name: "prod-beta", host: "10.0.0.12", username: "ops", authentication: .agent, usesSSHConfig: false)

        let model1 = AppModel(
            isDemo: false,
            sharedDirectory: tempDir,
            autoLaunchMeshDaemon: false,
            customDefaults: testDefaults,
            initialServers: [serverA, serverB]
        )

        let workspace1 = try XCTUnwrap(model1.openWorkspaceTerminal(for: serverA.id))
        workspace1.openSFTP(for: serverA.id)
        XCTAssertNil(workspace1.customMonitorWidth)
        XCTAssertEqual(workspace1.presentation.monitorWidth, ServerDetailLayout.terminalMonitorWidth, accuracy: 0.5)
        XCTAssertEqual(workspace1.sftpWidth, ServerDetailLayout.defaultSFTPWidth, accuracy: 0.5)

        // Simulate interactive divider drag adjusting both Monitor (316 pt) and SFTP (392 pt)
        workspace1.presentation.applyInteractiveColumnWidths(monitorWidth: 316, sftpWidth: 392)
        workspace1.applyAdjustedColumnWidths(monitor: 316, sftp: 392)
        XCTAssertEqual(workspace1.customMonitorWidth, 316)
        XCTAssertEqual(workspace1.sftpWidth, 392)

        // Add tab and switch across same-server & cross-server tabs: Monitor width MUST stay 316 (never snap back to 240)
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

        // Collapse Monitor -> width becomes 0, customMonitorWidth preserved; uncollapse -> width restores to 316
        workspace1.toggleMonitorCollapsed()
        XCTAssertTrue(workspace1.monitorCollapsed)
        XCTAssertEqual(workspace1.presentation.monitorWidth, 0, accuracy: 0.5)
        XCTAssertEqual(workspace1.customMonitorWidth, 316)

        workspace1.toggleMonitorCollapsed()
        XCTAssertFalse(workspace1.monitorCollapsed)
        XCTAssertEqual(workspace1.presentation.monitorWidth, 316, accuracy: 0.5)

        // Collapse once more so reload verifies monitorCollapsed = true alongside customMonitorWidth & sftpWidth
        workspace1.toggleMonitorCollapsed()
        XCTAssertTrue(workspace1.monitorCollapsed)
        XCTAssertEqual(testDefaults.double(forKey: WorkspaceWindowController.monitorWidthDefaultsKey), 316, accuracy: 0.5)
        XCTAssertEqual(testDefaults.double(forKey: WorkspaceWindowController.sftpWidthDefaultsKey), 392, accuracy: 0.5)
        XCTAssertTrue(testDefaults.bool(forKey: WorkspaceWindowController.monitorCollapsedDefaultsKey))

        await model1.shutdown()

        // Reload in a fresh AppModel + WorkspaceWindowController backed by the same UserDefaults
        let model2 = AppModel(
            isDemo: false,
            sharedDirectory: tempDir,
            autoLaunchMeshDaemon: false,
            customDefaults: testDefaults,
            initialServers: [serverA, serverB]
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

    // MARK: - 4. Settings Window Close Stops Mesh Poll, StatusBar Alert Lag & Main Menu Shortcuts

    @MainActor
    func testClosingSettingsWindowStopsMeshBackgroundPollingAndReopenRestoresIt() async throws {
        _ = NSApplication.shared
        let tempDir = URL(fileURLWithPath: "/tmp/sm-settings-poll-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let suiteName = "com.sshmon.tests.settings.poll.\(UUID().uuidString)"
        let testDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { testDefaults.removePersistentDomain(forName: suiteName) }

        let server = ServerDefinition(name: "edge-01", host: "10.0.1.5", username: "root", authentication: .agent, usesSSHConfig: false)
        let model = AppModel(
            isDemo: false,
            sharedDirectory: tempDir,
            autoLaunchMeshDaemon: false,
            customDefaults: testDefaults,
            initialServers: [server]
        )
        let delegate = ApplicationDelegate()
        delegate.configureForTesting(model: model, observeStatusBar: true)

        XCTAssertFalse(model.meshController.isSettingsVisible)
        XCTAssertFalse(model.meshController.isPollingActive)
        XCTAssertNil(delegate.statusBarStaleTimer, "Stale timer must not run when zero hosts are monitoring")

        // Open Settings on .mesh -> starts polling
        model.settingsRoute = .mesh
        delegate.openSettings()
        for _ in 0..<30 {
            if model.meshController.isPollingActive { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertTrue(model.meshController.isSettingsVisible)
        XCTAssertTrue(model.meshController.isPollingActive)

        // Close cached settingsWindow (isReleasedWhenClosed == false) -> windowWillClose must stop polling!
        let settingsWin = try XCTUnwrap(delegate.settingsWindow)
        XCTAssertFalse(settingsWin.isReleasedWhenClosed)
        settingsWin.close()
        XCTAssertFalse(model.meshController.isSettingsVisible)
        XCTAssertFalse(model.meshController.isPollingActive)

        // Re-opening cached settingsWindow while still on .mesh must re-enable polling even without SwiftUI onAppear!
        delegate.openSettings()
        for _ in 0..<30 {
            if model.meshController.isPollingActive { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertTrue(model.meshController.isSettingsVisible)
        XCTAssertTrue(model.meshController.isPollingActive)
        settingsWin.close()
        XCTAssertFalse(model.meshController.isSettingsVisible)

        // Verify alertDidChange immediately invalidates AppModel @Observable tracking for status bar icon refresh
        final class Counter: @unchecked Sendable { var count = 0 }
        let observationCounter = Counter()
        withObservationTracking {
            _ = model.servers
            _ = model.statusRevision
        } onChange: {
            observationCounter.count += 1
        }
        model.services.alertDidChange?(server.id, "CPU 连续超过阈值")
        XCTAssertEqual(model.states[server.id]?.alertMessage, "CPU 连续超过阈值")
        XCTAssertGreaterThanOrEqual(observationCounter.count, 1)

        // Verify leaf TimelineView timer gating for PanelView
        let hostState = try XCTUnwrap(model.states[server.id])
        XCTAssertFalse(PanelHeaderStatusDot.shouldRunPeriodicTimer(for: hostState))
        XCTAssertFalse(PanelFooterTimestamp.shouldRunPeriodicTimer(for: hostState))
        hostState.isMonitoring = true
        XCTAssertTrue(PanelHeaderStatusDot.shouldRunPeriodicTimer(for: hostState))
        XCTAssertTrue(PanelFooterTimestamp.shouldRunPeriodicTimer(for: hostState))

        let demoState = HostState(server: server, isDemo: true)
        demoState.isMonitoring = true
        XCTAssertFalse(PanelHeaderStatusDot.shouldRunPeriodicTimer(for: demoState))
        XCTAssertFalse(PanelFooterTimestamp.shouldRunPeriodicTimer(for: demoState))

        await model.shutdown()
    }

    @MainActor
    func testMainMenuShortcutsAndSmartWorkspaceRouting() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let delegate = ApplicationDelegate()
        delegate.configureForTesting(model: model)

        let mainMenu = try XCTUnwrap(NSApp.mainMenu)
        let shellMenu = try XCTUnwrap(mainMenu.item(withTitle: "终端")?.submenu)
        let viewMenu = try XCTUnwrap(mainMenu.item(withTitle: "视图")?.submenu)
        let windowMenu = try XCTUnwrap(mainMenu.item(withTitle: "窗口")?.submenu)

        // Verify Settings sidebar navigation items use Control+Command+1..6 (never bare Command+1..6)
        let settingsNavItems = windowMenu.items.filter { $0.action == #selector(ApplicationDelegate.navigateSidebar(_:)) }
        XCTAssertEqual(settingsNavItems.count, 6)
        for item in settingsNavItems {
            XCTAssertEqual(item.keyEquivalentModifierMask, [.command, .control])
        }

        // Verify Shell & View responder-chain selectors and key equivalents
        XCTAssertEqual(shellMenu.item(withTitle: "向右分屏")?.action, #selector(SSHShellView.sshmonSplitRight(_:)))
        XCTAssertEqual(shellMenu.item(withTitle: "向下分屏")?.action, #selector(SSHShellView.sshmonSplitDown(_:)))
        XCTAssertEqual(shellMenu.item(withTitle: "清屏")?.action, #selector(SSHShellView.sshmonClearScrollback(_:)))
        XCTAssertEqual(shellMenu.item(withTitle: "重新连接终端")?.action, #selector(SSHShellView.sshmonReconnectSession(_:)))
        XCTAssertEqual(viewMenu.item(withTitle: "放大终端字体")?.action, #selector(SSHShellView.sshmonZoomIn(_:)))
        XCTAssertEqual(viewMenu.item(withTitle: "缩小终端字体")?.action, #selector(SSHShellView.sshmonZoomOut(_:)))
        XCTAssertEqual(viewMenu.item(withTitle: "实际字体大小")?.action, #selector(SSHShellView.sshmonZoomReset(_:)))

        // Open Workspace window and focus non-terminal responder (simulating SFTP/Monitor focus)
        let hostID = model.servers[0].id
        let workspace = try XCTUnwrap(model.openWorkspaceTerminal(for: hostID))
        delegate.testingKeyWindow = workspace.window
        workspace.window.makeFirstResponder(nil)

        // Cmd+T adds a second tab; Cmd+1 / Cmd+9 / Cmd+Shift+[ route to Workspace tabs even when SFTP/Monitor is focused
        delegate.newTerminalTab(nil)
        XCTAssertEqual(workspace.openTabs.count, 2)
        let tab1 = workspace.openTabs[0]
        let tab2 = workspace.openTabs[1]
        XCTAssertEqual(workspace.terminalSession?.id, tab2.id)

        let cmd1Item = try XCTUnwrap(windowMenu.items.first {
            $0.action == #selector(ApplicationDelegate.selectWorkspaceTabByNumber(_:)) && $0.tag == 1
        })
        XCTAssertTrue(delegate.validateMenuItem(cmd1Item))
        delegate.selectWorkspaceTabByNumber(cmd1Item)
        XCTAssertEqual(workspace.terminalSession?.id, tab1.id)

        delegate.selectNextWorkspaceTab(nil)
        XCTAssertEqual(workspace.terminalSession?.id, tab2.id)

        // View menu toggles SFTP (Cmd+Shift+E) and Monitor collapse (Cmd+Ctrl+S)
        XCTAssertNil(workspace.sftpSession)
        delegate.toggleWorkspaceSFTPColumn(nil)
        XCTAssertNotNil(workspace.sftpSession)

        XCTAssertFalse(workspace.monitorCollapsed)
        delegate.toggleWorkspaceMonitorColumn(nil)
        XCTAssertTrue(workspace.monitorCollapsed)

        // Smart Cmd+W when focus is NOT in SSHShellView:
        // 1) With 2 tabs open -> closes active tab first
        workspace.window.makeFirstResponder(nil)
        let smartCloseItem = try XCTUnwrap(shellMenu.items.first {
            $0.action == #selector(ApplicationDelegate.smartCloseTabOrWindow(_:))
        })
        XCTAssertTrue(delegate.validateMenuItem(smartCloseItem))
        XCTAssertEqual(smartCloseItem.title, "关闭标签页")
        delegate.smartCloseTabOrWindow(nil)
        XCTAssertEqual(workspace.openTabs.count, 1)
        XCTAssertNotNil(workspace.sftpSession)

        // 2) With 1 tab + SFTP open and focus outside SSHShellView -> closes SFTP column
        workspace.window.makeFirstResponder(nil)
        XCTAssertTrue(delegate.validateMenuItem(smartCloseItem))
        XCTAssertEqual(smartCloseItem.title, "关闭 SFTP 分栏")
        delegate.smartCloseTabOrWindow(nil)
        XCTAssertNil(workspace.sftpSession)
        XCTAssertEqual(workspace.openTabs.count, 1)

        delegate.testingKeyWindow = nil
        workspace.forceCloseAndDisconnect()
        await model.shutdown()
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
            if let threshold = becomesReachableOnAttempt, attempts >= threshold {
                return true
            }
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

    func logout(timeout: TimeInterval) async throws -> MeshDaemonStatus {
        MeshDaemonStatus(running: true, loggedIn: false)
    }

    func updateSelfPolicy(_ policy: MeshNodeSelfPolicy, timeout: TimeInterval) async throws -> MeshDaemonStatus {
        MeshDaemonStatus(running: true, loggedIn: true, selfPolicy: policy)
    }

    func createShare(_ createRequest: MeshCreateShareRequest, timeout: TimeInterval) async throws -> MeshShareCodeInfo {
        MeshShareCodeInfo(id: "s", code: "SM-0000-0000", shareUrl: "sshmon://share/SM-0000-0000", nodeId: createRequest.nodeId)
    }

    func revokeShare(shareID: String, timeout: TimeInterval) async throws {}
    func revokeGrant(grantID: String, timeout: TimeInterval) async throws {}

    func redeemShare(serverURL: String, code: String, timeout: TimeInterval) async throws -> MeshShareGrantInfo {
        MeshShareGrantInfo(id: "g", code: code, nodeId: "node")
    }

    func pingPeer(nodeID: String, timeout: TimeInterval) async throws -> MeshPeerRuntimeStatus {
        MeshPeerRuntimeStatus(node: MeshNodeInfo(id: nodeID, name: "Peer", online: true), linkType: .direct, rttMillis: 4)
    }

    func refreshPeers(timeout: TimeInterval) async throws -> MeshDaemonStatus {
        MeshDaemonStatus(running: true, loggedIn: true)
    }

    func reportSnapshots(_ request: MeshSnapshotReportRequest, timeout: TimeInterval) async throws -> MeshSnapshotReportResponse {
        MeshSnapshotReportResponse(ok: true, nextIntervalSeconds: 15)
    }

    func createWatchToken(timeout: TimeInterval) async throws -> MeshWatchTokenResponse {
        MeshWatchTokenResponse(token: "smw_000000000000000000000000000000000000000000000000", createdAt: "2026-11-26T00:00:00Z")
    }
}
