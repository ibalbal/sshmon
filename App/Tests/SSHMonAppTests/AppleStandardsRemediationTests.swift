import AppKit
import Foundation
import Observation
import SSHMonTestSupport
import XCTest
@testable import SwiftTerm
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class AppleStandardsRemediationTests: XCTestCase {

    private final class ObservationCounter: @unchecked Sendable {
        var count = 0
    }

    private final class AuthBehaviorBox: @unchecked Sendable {
        var result: Result<Bool, Error> = .success(false)
    }

    // MARK: - 1. AppModel @Observable Fine-Grained Fan-Out

    @MainActor
    func testAppModelObservationFiresForPanelDefaultsAndPendingPasswords() async throws {
        let suiteName = "com.sshmon.tests.remediation.appmodel.\(UUID().uuidString)"
        let suiteDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suiteDefaults.removePersistentDomain(forName: suiteName) }

        let sharedDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sshmon-remediation-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: sharedDir) }

        let serverA = ServerDefinition(name: "panel-obs-a", host: "10.0.0.11", username: "deploy")
        let serverB = ServerDefinition(name: "panel-obs-b", host: "10.0.0.12", username: "deploy")
        let model = AppModel(
            isDemo: false,
            sharedDirectory: sharedDir,
            autoLaunchMeshDaemon: false,
            customDefaults: suiteDefaults,
            initialServers: [serverA, serverB]
        )

        XCTAssertEqual(model.selectedID, serverA.id)
        XCTAssertTrue(model.selectedPanelUsesDefaults)

        // 1. Toggling `setSelectedPanelUsesDefaults` fires `withObservationTracking` immediately.
        let panelChanges = ObservationCounter()
        withObservationTracking { _ = model.selectedPanelUsesDefaults } onChange: { panelChanges.count += 1 }
        model.setSelectedPanelUsesDefaults(false)
        XCTAssertEqual(panelChanges.count, 1, "Disabling default panel inheritance must invalidate selectedPanelUsesDefaults")
        XCTAssertFalse(model.selectedPanelUsesDefaults)

        withObservationTracking { _ = model.selectedPanelUsesDefaults } onChange: { panelChanges.count += 1 }
        model.setSelectedPanelUsesDefaults(true)
        XCTAssertEqual(panelChanges.count, 2, "Re-enabling default panel inheritance must invalidate selectedPanelUsesDefaults")
        XCTAssertTrue(model.selectedPanelUsesDefaults)

        // 2. Staging and clearing `pendingPasswords` invalidates `hasPendingPassword`.
        XCTAssertFalse(model.hasPendingPassword)
        let passwordChanges = ObservationCounter()
        withObservationTracking { _ = model.hasPendingPassword } onChange: { passwordChanges.count += 1 }

        let stagedPassword = PasswordSubmission(
            host: serverA.host,
            username: serverA.username,
            password: "ephemeral-secret",
            remember: false
        )
        model.save(server: serverA, connect: false, password: stagedPassword, reveal: false)
        for _ in 0..<50 {
            if !model.isUpdatingServers && model.hasPendingPassword { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(passwordChanges.count, 1, "Staging a pending password must invalidate hasPendingPassword")
        XCTAssertTrue(model.hasPendingPassword)

        // `shutdown()` discards pendingPasswords without mutating `selectedID`, proving direct revision tracking.
        withObservationTracking { _ = model.hasPendingPassword } onChange: { passwordChanges.count += 1 }
        await model.shutdown()
        XCTAssertEqual(passwordChanges.count, 2, "Discarding pendingPasswords must invalidate hasPendingPassword without touching selectedID")
        XCTAssertFalse(model.hasPendingPassword)
    }

    @MainActor
    func testAppModelObservationFiresWhenWorkspaceTabsAndSFTPOpenOrClose() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let hostA = model.servers[0].id
        let hostB = model.servers[1].id

        let terminalChanges = ObservationCounter()
        withObservationTracking { _ = model.workspaceTerminalOpenHostIDs } onChange: { terminalChanges.count += 1 }
        let workspace = try XCTUnwrap(model.openWorkspaceTerminal(for: hostA, inNewWindow: false))
        XCTAssertEqual(terminalChanges.count, 1)
        XCTAssertEqual(model.workspaceTerminalOpenHostIDs, [hostA])

        // Opening a second host tab inside the existing WorkspaceWindowController keeps workspaceWindows.count == 1
        // and must still fire observation on `workspaceTerminalOpenHostIDs`.
        withObservationTracking { _ = model.workspaceTerminalOpenHostIDs } onChange: { terminalChanges.count += 1 }
        _ = model.openWorkspaceTerminal(for: hostB, inNewWindow: false)
        XCTAssertEqual(model.workspaceWindows.count, 1)
        XCTAssertEqual(terminalChanges.count, 2, "Opening a tab inside an existing workspace window must invalidate workspaceTerminalOpenHostIDs")
        XCTAssertEqual(model.workspaceTerminalOpenHostIDs, [hostA, hostB])

        // Closing that tab in-place must also fire observation immediately.
        withObservationTracking { _ = model.workspaceTerminalOpenHostIDs } onChange: { terminalChanges.count += 1 }
        let tabB = try XCTUnwrap(workspace.openTabs.first { $0.server.id == hostB })
        workspace.closeTab(tabB.id)
        XCTAssertEqual(model.workspaceWindows.count, 1)
        XCTAssertEqual(terminalChanges.count, 3, "Closing a tab inside an existing workspace window must invalidate workspaceTerminalOpenHostIDs")
        XCTAssertEqual(model.workspaceTerminalOpenHostIDs, [hostA])

        // Opening and collapsing SFTP inside the existing workspace window must invalidate `workspaceSFTPOpenHostIDs`.
        let sftpChanges = ObservationCounter()
        withObservationTracking { _ = model.workspaceSFTPOpenHostIDs } onChange: { sftpChanges.count += 1 }
        _ = model.openWorkspaceSFTP(for: hostA, inNewWindow: false)
        XCTAssertEqual(sftpChanges.count, 1, "Opening SFTP must invalidate workspaceSFTPOpenHostIDs")
        XCTAssertEqual(model.workspaceSFTPOpenHostIDs, [hostA])

        withObservationTracking { _ = model.workspaceSFTPOpenHostIDs } onChange: { sftpChanges.count += 1 }
        workspace.collapseSFTP()
        XCTAssertEqual(sftpChanges.count, 2, "Collapsing SFTP must invalidate workspaceSFTPOpenHostIDs")
        XCTAssertTrue(model.workspaceSFTPOpenHostIDs.isEmpty)

        workspace.forceCloseAndDisconnect()
        await model.shutdown()
    }

    // MARK: - 2. MeshDaemonController.policyRefreshToken

    @MainActor
    func testMeshPolicyRefreshTokenIncrementsOnAuthDenialCancellationAndIPCFailure() async throws {
        let suiteName = "com.sshmon.tests.remediation.mesh.\(UUID().uuidString)"
        let suiteDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suiteDefaults.removePersistentDomain(forName: suiteName) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sshmon-mesh-policy-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let ipcClient = PolicyStubMeshIPCClient()
        let authBox = AuthBehaviorBox()
        let controller = MeshDaemonController(
            isDemo: false,
            autoLaunchDaemon: false,
            customSocketPath: tempDir.appendingPathComponent("ctrl.sock").path,
            customStateDirectory: tempDir.appendingPathComponent("state", isDirectory: true),
            ipcClient: ipcClient,
            defaults: suiteDefaults,
            ownerAuthenticator: { _ in try authBox.result.get() }
        )
        addTeardownBlock { @MainActor in await controller.shutdown() }

        await controller.refreshStatusSilently()
        XCTAssertEqual(controller.policyRefreshToken, 0)

        var attemptPTY = controller.status.selfPolicy
        attemptPTY.allowHostPTY = true

        // 1. Denied by ownerAuthenticator (returns false)
        let tokenChanges = ObservationCounter()
        withObservationTracking { _ = controller.policyRefreshToken } onChange: { tokenChanges.count += 1 }
        await controller.updateSelfPolicy(attemptPTY)
        XCTAssertEqual(controller.policyRefreshToken, 1)
        XCTAssertEqual(tokenChanges.count, 1)
        XCTAssertFalse(controller.status.selfPolicy.allowHostPTY)

        // 2. Cancelled / thrown by ownerAuthenticator
        authBox.result = .failure(NSError(domain: "Auth", code: -2))
        withObservationTracking { _ = controller.policyRefreshToken } onChange: { tokenChanges.count += 1 }
        await controller.updateSelfPolicy(attemptPTY)
        XCTAssertEqual(controller.policyRefreshToken, 2)
        XCTAssertEqual(tokenChanges.count, 2)

        // 3. Approved by ownerAuthenticator, but IPC updateSelfPolicy fails
        authBox.result = .success(true)
        ipcClient.policyError = NSError(
            domain: "MeshIPC",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "simulated IPC policy failure"]
        )
        withObservationTracking { _ = controller.policyRefreshToken } onChange: { tokenChanges.count += 1 }
        await controller.updateSelfPolicy(attemptPTY)
        XCTAssertEqual(controller.policyRefreshToken, 3, "IPC failure in updateSelfPolicy must increment policyRefreshToken")
        XCTAssertEqual(tokenChanges.count, 3)
        XCTAssertTrue(controller.bannerIsError)
        XCTAssertFalse(controller.status.selfPolicy.allowHostPTY)

        // 4. Daemon unavailable early return
        ipcClient.statusError = MeshIPCError.daemonUnavailable
        withObservationTracking { _ = controller.policyRefreshToken } onChange: { tokenChanges.count += 1 }
        await controller.updateSelfPolicy(attemptPTY)
        XCTAssertEqual(controller.policyRefreshToken, 4, "Daemon-unavailable early return must increment policyRefreshToken")
        XCTAssertEqual(tokenChanges.count, 4)
    }

    // MARK: - 3. Split Container sendShellCommand Routing

    @MainActor
    func testSendShellCommandRoutesToActiveCompanionDisplaySessionAfterSplitSwitchOrPrimaryClose() async throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "split-route", host: "demo.invalid", username: "deploy")
        let primary = SSHTerminalSession(server: server, isDemo: true, appearanceStore: makeTestAppearanceStore())
        primary.useInMemoryClipboardForTesting()
        primary.showPreview()

        let companion = try XCTUnwrap(primary.splitRight())
        companion.showPreview()
        XCTAssertTrue(primary.splitContainer.displaySession === companion)

        // 1. While companion is focused, sendShellCommand on primary forwards to companion.
        primary.sendShellCommand("echo switched_to_companion")
        let companionBuffer1 = try await waitForAirTTYTerminalOutput(companion, containing: "echo switched_to_companion")
        let primaryBuffer1 = await terminalScreenText(of: primary)
        XCTAssertTrue(companionBuffer1.contains("echo switched_to_companion"))
        XCTAssertFalse(primaryBuffer1.contains("echo switched_to_companion"))

        // 2. After closing the primary pane, sendShellCommand on primary still routes to surviving companion.
        primary.requestCloseSplitPane(primary.id)
        XCTAssertEqual(primary.splitContainer.paneCount, 1)
        XCTAssertTrue(primary.splitContainer.displaySession === companion)

        primary.sendShellCommand("echo after_primary_closed")
        let companionBuffer2 = try await waitForAirTTYTerminalOutput(companion, containing: "echo after_primary_closed")
        let primaryBuffer2 = await terminalScreenText(of: primary)
        XCTAssertTrue(companionBuffer2.contains("echo after_primary_closed"))
        XCTAssertFalse(primaryBuffer2.contains("echo after_primary_closed"))

        // 3. Non-demo verification: closed primary never spawns a ghost SSH connection when companion is active.
        let route = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 6, observedAt: Date())
        let service = FakeConnectionService(defaultRoute: route)
        let liveServer = ServerDefinition(name: "live-split", host: "10.0.0.77", username: "root")
        let livePrimary = SSHTerminalSession(
            server: liveServer, isDemo: false, connectionService: service, appearanceStore: makeTestAppearanceStore()
        )
        livePrimary.shellIntegrationAutoInject = false
        livePrimary.useInMemoryClipboardForTesting()
        let liveCompanion = try XCTUnwrap(livePrimary.splitRight())
        liveCompanion.shellIntegrationAutoInject = false
        defer {
            livePrimary.stop()
            liveCompanion.stop()
        }
        livePrimary.requestCloseSplitPane(livePrimary.id)

        let companionHandle = try await openAirTTYTestTerminal(liveCompanion, using: service, route: route)
        companionHandle.emitOutput("ready$ ")
        _ = try await waitForAirTTYTerminalOutput(liveCompanion, containing: "ready$")
        let (writes, receipt) = AsyncStream<Data>.makeStream()
        companionHandle.setWriteAction { receipt.yield($0) }

        livePrimary.sendShellCommand("uname -a")
        let written = try await nextAirTTYTestEvent(writes, "companion shell command write")
        XCTAssertEqual(String(decoding: written, as: UTF8.self), "uname -a\r")
        XCTAssertFalse(livePrimary.hasStarted, "Closed primary pane must never start a background ghost SSH session")
        XCTAssertEqual(service.openedPTYRequests.count, 1)
    }

    // MARK: - 4. ApplicationDelegate Nil-Model Guard & Custom Defaults Isolation

    @MainActor
    func testApplicationDidBecomeActiveGuardsNilModelAndCustomDefaultsPreservesStandardAppearance() async throws {
        _ = NSApplication.shared
        let savedMainMenu = NSApp.mainMenu
        defer { NSApp.mainMenu = savedMainMenu }

        // 1. Unconfigured ApplicationDelegate (`model == nil`) must never clobber `configureForTesting`'s menu.
        let testModel = AppModel(isDemo: true)
        let configuredDelegate = ApplicationDelegate()
        configuredDelegate.configureForTesting(model: testModel)
        let configuredMenu = try XCTUnwrap(NSApp.mainMenu)
        let newTabItem = try XCTUnwrap(configuredMenu.item(withTitle: "终端")?.submenu?.item(withTitle: "新建标签页"))
        XCTAssertTrue(newTabItem.target === configuredDelegate)

        let unconfiguredDelegate = ApplicationDelegate()
        XCTAssertNil(unconfiguredDelegate.model)
        unconfiguredDelegate.applicationDidBecomeActive(Notification(name: NSApplication.didBecomeActiveNotification))
        XCTAssertTrue(NSApp.mainMenu === configuredMenu)
        XCTAssertTrue(newTabItem.target === configuredDelegate)

        let customMenu = NSMenu(title: "CustomSentinelMenu")
        NSApp.mainMenu = customMenu
        unconfiguredDelegate.applicationDidBecomeActive(Notification(name: NSApplication.didBecomeActiveNotification))
        XCTAssertTrue(NSApp.mainMenu === customMenu, "applicationDidBecomeActive with nil model must not overwrite NSApp.mainMenu")
        await testModel.shutdown()

        // 2. AppModel(isDemo: false, customDefaults: suiteDefaults) must not overwrite UserDefaults.standard["app.appearance.v1"].
        let standardDefaults = UserDefaults.standard
        let originalStandardValue = standardDefaults.object(forKey: "app.appearance.v1")
        let originalStoreValue = AppAppearanceStore.shared.value
        defer {
            if let originalStandardValue {
                standardDefaults.set(originalStandardValue, forKey: "app.appearance.v1")
            } else {
                standardDefaults.removeObject(forKey: "app.appearance.v1")
            }
            AppAppearanceStore.shared.set(originalStoreValue)
        }

        AppAppearanceStore.shared.set(.dark)
        standardDefaults.set(PanelAppearance.dark.rawValue, forKey: "app.appearance.v1")

        let suiteName = "com.sshmon.tests.remediation.appearance.\(UUID().uuidString)"
        let suiteDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suiteDefaults.removePersistentDomain(forName: suiteName) }
        suiteDefaults.set(PanelAppearance.light.rawValue, forKey: "app.appearance.v1")

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sshmon-appearance-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let isolatedModel = AppModel(
            isDemo: false,
            sharedDirectory: tempDir,
            autoLaunchMeshDaemon: false,
            customDefaults: suiteDefaults,
            initialServers: []
        )
        XCTAssertEqual(isolatedModel.appAppearance, .light)
        XCTAssertEqual(
            standardDefaults.string(forKey: "app.appearance.v1"),
            PanelAppearance.dark.rawValue,
            "AppModel initialized with customDefaults must never overwrite UserDefaults.standard['app.appearance.v1']"
        )
        await isolatedModel.shutdown()
    }
}
