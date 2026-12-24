import AppKit
import SwiftUI
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonShared

final class WorkbenchWave2RedesignTests: XCTestCase {

    // MARK: - 1. Dual-Group Sidebar Ordering, Sprite Poses & Non-Destructive Sprite Save

    @MainActor
    func testDualGroupSidebarSortsByStatusAndSwitchesToByNodeWithSpritePoses() {
        let localID = WorkbenchNodeItem.localMacNodeID
        let prodID = UUID()
        let dbID = UUID()

        let idleLocal = makeSession(nodeID: localID, title: "zsh", turnState: .idle)
        let workingLocal = makeSession(nodeID: localID, title: "claude", agentKind: .claude, turnState: .working)
        let waitingProd = makeSession(nodeID: prodID, title: "codex", agentKind: .codex, turnState: .waitingApproval)
        let completedProd = makeSession(nodeID: prodID, title: "deploy.sh", turnState: .idle, hasCompletedUnread: true)
        let offlineDB = makeSession(nodeID: dbID, title: "psql", isConnected: false, turnState: .idle, isOffline: true)

        let localNode = WorkbenchNodeItem(
            id: localID, serverID: nil, name: "This Mac", subtitle: "mac.local",
            isLocal: true, isOnline: true, cpuPercent: nil,
            sessions: [idleLocal, workingLocal]
        )
        let prodNode = WorkbenchNodeItem(
            id: prodID, serverID: prodID, name: "prod-web-01", subtitle: "203.0.113.10",
            isLocal: false, isOnline: true, cpuPercent: 18,
            sessions: [completedProd, waitingProd], username: "ops", isPeerDirect: true
        )
        let dbNode = WorkbenchNodeItem(
            id: dbID, serverID: dbID, name: "mysql-01", subtitle: "203.0.113.20",
            isLocal: false, isOnline: false, cpuPercent: nil,
            sessions: [offlineDB], username: "dba"
        )

        let byStatus = WorkbenchSidebarOrdering.sortedSessions(from: [localNode, prodNode, dbNode], mode: .byStatus)
        XCTAssertEqual(byStatus.map(\.session.title), ["codex", "claude", "deploy.sh", "psql", "zsh"])

        // Nodes expose calm SF Symbols (pixel sprites belong exclusively to Bots).
        XCTAssertEqual(localNode.nodeSymbolName, "laptopcomputer")
        XCTAssertEqual(prodNode.nodeSymbolName, "point.3.connected.trianglepath.dotted")
        XCTAssertEqual(dbNode.nodeSymbolName, "server.rack")

        let byNode = WorkbenchSidebarOrdering.sortedSessions(from: [localNode, prodNode, dbNode], mode: .byNode)
        XCTAssertEqual(byNode.map(\.session.title), ["zsh", "claude", "deploy.sh", "codex", "psql"])
    }

    @MainActor
    func testUpdatingBotSpritePersistsWithoutDiscardingLiveTerminal() async throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("at-bot-sprite-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let storeURL = tempDir.appendingPathComponent("workbench_bots.json")

        let server = ServerDefinition(name: "prod-01", host: "203.0.113.10", username: "ops")
        let model = AppModel(isDemo: false, autoLaunchMeshDaemon: false, initialServers: [server])
        let session = try XCTUnwrap(model.createAdditionalTerminalSession(for: server.id))
        session.tabState.status = .connected

        let botStore = WorkbenchBotStore(persistence: WorkbenchBotPersistence(fileURL: storeURL), defaults: nil)
        let bot = botStore.createBot(name: "API Ops", targetNodeIDs: [server.id], initialSessionID: session.tabID)
        botStore.updateSprite(.cat, for: bot.id) // Legacy alias canonicalizes to `.amber`.
        XCTAssertEqual(botStore.bot(id: bot.id)?.spriteID, .amber)
        XCTAssertTrue(model.existingTerminalSession(for: server.id) === session, "Sprite update must never discard live terminal")
        XCTAssertEqual(session.status, .connected)
        let reloaded = WorkbenchBotStore(persistence: WorkbenchBotPersistence(fileURL: storeURL), defaults: nil)
        XCTAssertEqual(reloaded.bot(id: bot.id)?.spriteID, .amber)
        await model.shutdown()
    }

    // MARK: - 2. Narrow Window (< 960pt) Mutex & Terminal Width Floor (>= 420pt)

    @MainActor
    func testColumnResolutionEnforcesNarrowMutexAnd420ptTerminalFloor() {
        // Wide window (1280pt): both sidebar (default 256pt) and inspector fit comfortably.
        let wide = WorkbenchLayoutMetrics.resolveColumns(
            windowWidth: 1280, sidebarVisible: true, inspectorVisible: true,
            preferredSidebar: 256, preferredInspector: 300
        )
        XCTAssertTrue(wide.showSidebar)
        XCTAssertTrue(wide.showInspector)
        XCTAssertEqual(wide.sidebarWidth, 256)
        XCTAssertEqual(wide.inspectorWidth, 300)
        XCTAssertEqual(wide.terminalWidth, 722)
        XCTAssertEqual(wide.totalWidth, 1280)

        // Diff inspector at 1040pt clamps gracefully while keeping terminal >= 420pt.
        let tight3Col = WorkbenchLayoutMetrics.resolveColumns(
            windowWidth: 1040, sidebarVisible: true, inspectorVisible: true,
            preferredSidebar: 300, preferredInspector: 480
        )
        XCTAssertTrue(tight3Col.showSidebar)
        XCTAssertTrue(tight3Col.showInspector)
        XCTAssertGreaterThanOrEqual(tight3Col.terminalWidth, 420)
        XCTAssertEqual(tight3Col.totalWidth, 1040)

        // Narrow window (< 960pt): sidebar & inspector are mutually exclusive (inspector yields first).
        for width in [959.0, 860.0, 760.0] {
            let narrow = WorkbenchLayoutMetrics.resolveColumns(
                windowWidth: width, sidebarVisible: true, inspectorVisible: true,
                preferredSidebar: 240, preferredInspector: 320
            )
            XCTAssertTrue(narrow.showSidebar, "width=\(width)")
            XCTAssertFalse(narrow.showInspector, "Inspector must auto-collapse first below 960pt (width=\(width))")
            XCTAssertGreaterThanOrEqual(narrow.terminalWidth, 420, "Terminal must keep >= 420pt at width=\(width)")
            XCTAssertEqual(narrow.totalWidth, width, "Zero horizontal overflow at width=\(width)")
        }

        // Opening inspector on a narrow window collapses sidebar; opening sidebar collapses inspector.
        let state = WorkbenchState(app: WorkbenchAppState())
        state.sidebarVisible = true
        state.companionVisible = false
        state.setCompanionVisible(true, windowWidth: 820)
        XCTAssertTrue(state.companionVisible)
        XCTAssertFalse(state.sidebarVisible)
        state.setSidebarVisible(true, windowWidth: 820)
        XCTAssertTrue(state.sidebarVisible)
        XCTAssertFalse(state.companionVisible)

        // Very tight width (< 180 + 420 + 1) auto-collapses sidebar too.
        let tiny = WorkbenchLayoutMetrics.resolveColumns(
            windowWidth: 540, sidebarVisible: true, inspectorVisible: false,
            preferredSidebar: 220, preferredInspector: 300
        )
        XCTAssertFalse(tiny.showSidebar)
        XCTAssertEqual(tiny.terminalWidth, 540)

        // Autopilot overlay cap ensures terminal keeps >= 62% of stage height.
        XCTAssertEqual(WorkbenchLayoutMetrics.autopilotMaxHeight(forStageHeight: 500), 190)
        XCTAssertEqual(WorkbenchLayoutMetrics.autopilotMaxHeight(forStageHeight: 900), 260)
    }

    // MARK: - 3. Contextual Right Inspector Tabs & toggleInspectorTab Fix

    @MainActor
    func testContextualInspectorTabsFilterByNodeCapabilityAndFixToggleSwitch() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let hostID = try XCTUnwrap(model.servers.first?.id)

        XCTAssertEqual(WorkbenchCompanionTab.visibleTabs(isLocal: false), [.files, .telemetry, .timeline])
        XCTAssertEqual(WorkbenchCompanionTab.visibleTabs(isLocal: true), [.diff, .sourceControl, .checks, .timeline])

        XCTAssertEqual(WorkbenchCompanionTab.tab(forShortcutDigit: 1, isLocal: false), .files)
        XCTAssertEqual(WorkbenchCompanionTab.tab(forShortcutDigit: 2, isLocal: false), .telemetry)
        XCTAssertEqual(WorkbenchCompanionTab.tab(forShortcutDigit: 3, isLocal: false), .timeline)
        XCTAssertNil(WorkbenchCompanionTab.tab(forShortcutDigit: 4, isLocal: false))

        XCTAssertEqual(WorkbenchCompanionTab.tab(forShortcutDigit: 1, isLocal: true), .diff)
        XCTAssertEqual(WorkbenchCompanionTab.tab(forShortcutDigit: 2, isLocal: true), .sourceControl)
        XCTAssertEqual(WorkbenchCompanionTab.tab(forShortcutDigit: 3, isLocal: true), .checks)
        XCTAssertEqual(WorkbenchCompanionTab.tab(forShortcutDigit: 4, isLocal: true), .timeline)

        let controller = model.workbenchRouter.ensureWindow(selecting: hostID, focus: false)
        defer { controller.detachAndClose() }
        XCTAssertEqual(controller.state.companionTab, .files)

        // Toggle .files -> opens drawer on .files.
        model.workbenchRouter.toggleInspectorTab(.files, in: controller)
        XCTAssertTrue(controller.state.companionVisible)
        XCTAssertEqual(controller.state.companionTab, .files)

        // Toggle .telemetry while .files is open -> switches to .telemetry and KEEPS drawer open!
        model.workbenchRouter.toggleInspectorTab(.telemetry, in: controller)
        XCTAssertTrue(controller.state.companionVisible)
        XCTAssertEqual(controller.state.companionTab, .telemetry)

        // Toggle .telemetry again -> closes drawer.
        model.workbenchRouter.toggleInspectorTab(.telemetry, in: controller)
        XCTAssertFalse(controller.state.companionVisible)

        // Switching from remote (.telemetry) to This Mac auto-normalizes tab to .diff.
        model.selectWorkbenchNode(WorkbenchNodeItem.localMacNodeID, in: controller)
        XCTAssertEqual(controller.state.companionTab, .diff)

        // Switching back to remote from .sourceControl auto-normalizes to .files.
        controller.state.companionTab = .sourceControl
        model.selectWorkbenchNode(hostID, in: controller)
        XCTAssertEqual(controller.state.companionTab, .files)

        await model.shutdown()
    }

    // MARK: - 4. Approval Shortcut Non-Collision (`⌃⌥↩` / `⌃⌥⌫` vs `⌘↩`)

    @MainActor
    func testApprovalBarShortcutsDoNotCollideWithCommandReturn() {
        XCTAssertEqual(WorkbenchInlineApprovalBar.approveKey, .return)
        XCTAssertEqual(WorkbenchInlineApprovalBar.approveModifiers, [.control, .option])
        XCTAssertNotEqual(WorkbenchInlineApprovalBar.approveModifiers, .command)
        XCTAssertEqual(WorkbenchInlineApprovalBar.approveShortcutLabel, "⌃⌥↩")

        XCTAssertEqual(WorkbenchInlineApprovalBar.denyKey, .delete)
        XCTAssertEqual(WorkbenchInlineApprovalBar.denyModifiers, [.control, .option])
        XCTAssertEqual(WorkbenchInlineApprovalBar.denyShortcutLabel, "⌃⌥⌫")
    }

    // MARK: - 5. `⌘T` Instant Shell, `⌘W` Close-Tab-First, Single-Window Routing & `⌘N` Multi-Window

    @MainActor
    func testInstantShellCloseTabFirstAndSingleWindowRouting() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        var injectedWindow: NSWindow?
        let delegate = ApplicationDelegate(keyWindowProvider: { injectedWindow })
        delegate.configureForTesting(model: model)

        // Brand unified to AirTTY in Main Menu.
        XCTAssertEqual(NSApp.mainMenu?.items.first?.title, BrandConstants.displayName)

        let hostA = model.servers[0].id
        let hostB = model.servers[1].id

        // openTerminal / openSFTP / MonitorDockSession ALL route into WorkbenchWindow (zero legacy WorkspaceWindow!).
        model.openTerminal(for: hostA)
        XCTAssertTrue(model.workspaceWindows.isEmpty, "openTerminal must not spawn legacy WorkspaceWindowController")
        XCTAssertEqual(model.workbenchWindows.count, 1)
        let wb = try XCTUnwrap(model.workbenchWindows.last)
        XCTAssertEqual(wb.state.selectedNodeID, hostA)
        XCTAssertEqual(model.sessions(for: hostA).count, 1)

        injectedWindow = wb.window
        wb.window.makeFirstResponder(nil) // Simulate sidebar / topbar focus.

        // ⌘T opens an instant second shell WITHOUT presenting Quick Launcher sheet.
        delegate.newTerminalTab(nil)
        XCTAssertFalse(wb.state.quickLauncherPresented)
        XCTAssertEqual(model.sessions(for: hostA).count, 2)

        // ⌥⌘T opens Quick Launcher sheet.
        delegate.openWorkbenchQuickLauncher(nil)
        XCTAssertTrue(wb.state.quickLauncherPresented)
        wb.state.quickLauncherPresented = false

        // ⇧⌘T opens a new tab in cwd.
        delegate.newTerminalTabInCurrentDirectory(nil)
        XCTAssertEqual(model.sessions(for: hostA).count, 3)

        // ⌘W with sidebar/topbar focus (firstResponder == nil) closes active tab first, NOT the window!
        XCTAssertTrue(wb.window.isVisible)
        let shellMenu = try XCTUnwrap(NSApp.mainMenu?.item(withTitle: "终端")?.submenu)
        let closeItem = try XCTUnwrap(shellMenu.items.first { $0.action == #selector(ApplicationDelegate.smartCloseTabOrWindow(_:)) })
        XCTAssertTrue(delegate.validateMenuItem(closeItem))
        XCTAssertEqual(closeItem.title, "关闭标签页")

        delegate.smartCloseTabOrWindow(nil)
        XCTAssertEqual(model.sessions(for: hostA).count, 2)
        XCTAssertTrue(wb.window.isVisible)

        delegate.smartCloseTabOrWindow(nil)
        XCTAssertEqual(model.sessions(for: hostA).count, 1)
        delegate.smartCloseTabOrWindow(nil)
        XCTAssertEqual(model.sessions(for: hostA).count, 0)
        XCTAssertTrue(wb.window.isVisible, "Closing the last active tab leaves landing page open until next ⌘W")

        // Next ⌘W with 0 active sessions closes the window.
        XCTAssertTrue(delegate.validateMenuItem(closeItem))
        XCTAssertEqual(closeItem.title, "关闭窗口")
        delegate.smartCloseTabOrWindow(nil)
        XCTAssertFalse(wb.window.isVisible)

        // Multi-window ⌘N creates independent secondary WorkbenchWindow.
        let win1 = model.workbenchRouter.ensureWindow(selecting: hostA, focus: false)
        let win2 = model.workbenchRouter.openNewWorkbenchWindow(selecting: hostB, focus: false)
        XCTAssertEqual(model.workbenchWindows.count, 2)
        injectedWindow = win2.window
        XCTAssertTrue(delegate.keyWorkbenchController() === win2)
        XCTAssertEqual(win1.state.selectedNodeID, hostA)
        XCTAssertEqual(win2.state.selectedNodeID, hostB)

        // Add server request wiring uses requestAddServerSheet().
        let dockSession = MonitorDockSession(model: model)
        let prevRev = model.settingsPresentation.addServerRequestRevision
        dockSession.addServer()
        XCTAssertTrue(model.settingsPresentation.presentAddServer)
        XCTAssertEqual(model.settingsPresentation.addServerRequestRevision, prevRev + 1)

        // Clean teardown.
        injectedWindow = nil
        win2.detachAndClose()
        win1.detachAndClose()
        XCTAssertTrue(model.workbenchWindows.isEmpty)
        XCTAssertTrue(model.workspaceWindows.isEmpty)
        await model.shutdown()
    }

    // MARK: - 6. Zero Synchronous `statfs` in Footer & Async Local Sampler

    @MainActor
    func testFooterHasZeroSyncFileSystemCallAndLocalSamplerUpdatesAsync() async throws {
        let footerURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("macOS/Workbench/WorkbenchTelemetryFooterBar.swift")
        let source = try String(contentsOf: footerURL, encoding: .utf8)
        XCTAssertFalse(source.contains("attributesOfFileSystem"), "Footer must never call synchronous FileManager.attributesOfFileSystem in SwiftUI body")
        XCTAssertFalse(source.contains("statfs("), "Footer must never call synchronous statfs in SwiftUI body")

        let sampler = LocalMacTelemetrySampler(isDemo: false, intervalSeconds: 5.0)
        sampler.start()
        defer { sampler.stop() }
        for _ in 0..<40 {
            if sampler.snapshot.diskUsedPercent != nil && sampler.snapshot.memoryUsedBytes != nil {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertGreaterThan(sampler.snapshot.memoryTotalBytes, 0)
        XCTAssertNotNil(sampler.snapshot.memoryUsedBytes)
        XCTAssertNotNil(sampler.snapshot.diskUsedPercent)
    }

    private func makeSession(
        nodeID: UUID,
        title: String,
        agentKind: WorkbenchAgentKind? = nil,
        isConnected: Bool = true,
        turnState: WorkbenchTurnState,
        hasCompletedUnread: Bool = false,
        isOffline: Bool = false
    ) -> WorkbenchSessionItem {
        WorkbenchSessionItem(
            id: TerminalTabID(),
            nodeID: nodeID,
            title: title,
            directory: "~",
            statusText: "ok",
            isConnected: isConnected,
            isDetached: false,
            hasUnreadOutput: hasCompletedUnread,
            launchCommand: agentKind?.rawValue,
            agentKind: agentKind,
            turnState: turnState,
            pendingApproval: nil,
            hasCompletedUnreadTask: hasCompletedUnread,
            isOffline: isOffline,
            isDemoPreview: nodeID == WorkbenchNodeItem.localMacNodeID
        )
    }
}
