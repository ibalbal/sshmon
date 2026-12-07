import AppKit
import Foundation
import Observation
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore

extension MacOSOptimizationRegressionTests {

    // MARK: - 4. Settings Window Close Stops Mesh Poll, StatusBar Alert Lag & Main Menu Shortcuts

    @MainActor
    func testClosingSettingsWindowStopsMeshBackgroundPollingAndReopenRestoresIt() async throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sm-settings-poll-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let suiteName = "com.sshmon.tests.settings.poll.\(UUID().uuidString)"
        let testDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { testDefaults.removePersistentDomain(forName: suiteName) }

        let server = ServerDefinition(name: "edge-01", host: "10.0.1.5", username: "root", authentication: .agent, usesSSHConfig: false)
        let isolatedMesh = MeshDaemonController(
            isDemo: false,
            autoLaunchDaemon: false,
            customSocketPath: tempDir.appendingPathComponent("ctrl.sock").path,
            customStateDirectory: tempDir.appendingPathComponent("mesh-state", isDirectory: true),
            defaults: testDefaults
        )
        let model = AppModel(
            isDemo: false,
            sharedDirectory: tempDir,
            autoLaunchMeshDaemon: false,
            customDefaults: testDefaults,
            customMeshController: isolatedMesh,
            initialServers: [server]
        )
        let delegate = ApplicationDelegate()
        delegate.configureForTesting(model: model, observeStatusBar: true)

        XCTAssertFalse(model.meshController.isSettingsVisible)
        XCTAssertFalse(model.meshController.isPollingActive)
        XCTAssertNil(delegate.statusBarStaleTimer, "Stale timer must not run when zero hosts are monitoring")

        model.settingsRoute = .mesh
        delegate.openSettings()
        for _ in 0..<30 {
            if model.meshController.isPollingActive { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertTrue(model.meshController.isSettingsVisible)
        XCTAssertTrue(model.meshController.isPollingActive)

        let settingsWin = try XCTUnwrap(delegate.settingsWindow)
        XCTAssertFalse(settingsWin.isReleasedWhenClosed)
        settingsWin.close()
        XCTAssertFalse(model.meshController.isSettingsVisible)
        XCTAssertFalse(model.meshController.isPollingActive)

        delegate.openSettings()
        for _ in 0..<30 {
            if model.meshController.isPollingActive { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertTrue(model.meshController.isSettingsVisible)
        XCTAssertTrue(model.meshController.isPollingActive)
        settingsWin.close()
        XCTAssertFalse(model.meshController.isSettingsVisible)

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

        let settingsNavItems = windowMenu.items.filter { $0.action == #selector(ApplicationDelegate.navigateSidebar(_:)) }
        XCTAssertEqual(settingsNavItems.count, 6)
        for item in settingsNavItems {
            XCTAssertEqual(item.keyEquivalentModifierMask, [.command, .control])
        }

        XCTAssertEqual(shellMenu.item(withTitle: "向右分屏")?.action, #selector(SSHShellView.sshmonSplitRight(_:)))
        XCTAssertEqual(shellMenu.item(withTitle: "向下分屏")?.action, #selector(SSHShellView.sshmonSplitDown(_:)))
        XCTAssertEqual(shellMenu.item(withTitle: "清屏")?.action, #selector(SSHShellView.sshmonClearScrollback(_:)))
        XCTAssertEqual(shellMenu.item(withTitle: "重新连接终端")?.action, #selector(SSHShellView.sshmonReconnectSession(_:)))
        XCTAssertEqual(viewMenu.item(withTitle: "放大终端字体")?.action, #selector(SSHShellView.sshmonZoomIn(_:)))
        XCTAssertEqual(viewMenu.item(withTitle: "缩小终端字体")?.action, #selector(SSHShellView.sshmonZoomOut(_:)))
        XCTAssertEqual(viewMenu.item(withTitle: "实际字体大小")?.action, #selector(SSHShellView.sshmonZoomReset(_:)))

        let hostID = model.servers[0].id
        let workspace = try XCTUnwrap(model.openWorkspaceTerminal(for: hostID))
        delegate.testingKeyWindow = workspace.window
        workspace.window.makeFirstResponder(nil)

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

        XCTAssertNil(workspace.sftpSession)
        delegate.toggleWorkspaceSFTPColumn(nil)
        XCTAssertNotNil(workspace.sftpSession)

        XCTAssertTrue(workspace.monitorCollapsed)
        delegate.toggleWorkspaceMonitorColumn(nil)
        XCTAssertFalse(workspace.monitorCollapsed)
        delegate.toggleWorkspaceMonitorColumn(nil)
        XCTAssertTrue(workspace.monitorCollapsed)

        workspace.window.makeFirstResponder(nil)
        let smartCloseItem = try XCTUnwrap(shellMenu.items.first {
            $0.action == #selector(ApplicationDelegate.smartCloseTabOrWindow(_:))
        })
        XCTAssertTrue(delegate.validateMenuItem(smartCloseItem))
        XCTAssertEqual(smartCloseItem.title, "关闭标签页")
        delegate.smartCloseTabOrWindow(nil)
        XCTAssertEqual(workspace.openTabs.count, 1)
        XCTAssertNotNil(workspace.sftpSession)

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
