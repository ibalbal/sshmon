import AppKit
import Observation
import XCTest
@testable import SwiftTerm
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class TerminalWorkspacePresentationTests: SSHTerminalTestCase {
    @MainActor
    func testWorkspaceWindowLaysOutBeforeFeedingItsFirstPrompt() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let hostID = try XCTUnwrap(model.servers.first?.id)
        let workspace = try XCTUnwrap(model.openWorkspaceTerminal(for: hostID))
        let session = try XCTUnwrap(workspace.terminalSession)
        defer { workspace.forceCloseAndDisconnect() }
        let windowNumber = workspace.window.windowNumber
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(workspace.window.windowNumber, windowNumber)
        XCTAssertGreaterThan(session.terminal.frame.width, 400)
        XCTAssertGreaterThan(session.columns, 40)
        XCTAssertTrue(buffer(session.terminal).contains("uptime"), buffer(session.terminal))
        session.changeFont(by: 1)
        XCTAssertEqual(session.columns, session.terminal.getTerminal().cols)
        await model.shutdown()
    }

    @MainActor
    func testSharedDetailsSwitchHostsWithoutNewWindowsOrStartingUnopenedConnections() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let dock = MultiHostStripController(model: model)
        dock.revealDrawer(focus: false, animated: false)
        let a = model.servers[0].id, b = model.servers[1].id
        let monitorGeneration = model.states[a]!.connectionGeneration

        // Monitor Dock preview stays a lightweight floating monitor-only card without creating terminal sessions.
        dock.session.open(a)
        XCTAssertTrue(dock.preview.isVisible)
        XCTAssertNil(model.existingTerminalSession(for: a))
        dock.session.open(b)
        XCTAssertNil(model.existingTerminalSession(for: b), "Switching monitor preview must not create or authenticate a shell")

        // Opening Terminal dismisses hover preview and opens one unified WorkbenchWindow.
        dock.openTerminal(for: a)
        XCTAssertFalse(dock.preview.isVisible)
        XCTAssertTrue(model.workspaceWindows.isEmpty)
        let workbench = try XCTUnwrap(model.workbenchWindowController)
        defer { workbench.detachAndClose() }
        let first = try XCTUnwrap(model.existingTerminalSession(for: a))
        first.terminal.feed(text: "\r\nretained-session-A\r\n")
        XCTAssertTrue(workbench.window.canBecomeMain)
        XCTAssertEqual(workbench.window.level, .normal)
        XCTAssertEqual(workbench.state.selectedNodeID, a)
        XCTAssertEqual(model.states[a]?.connectionGeneration, monitorGeneration)
        XCTAssertFalse(model.states[a]?.connecting ?? true)

        // Opening Terminal for Server B merges into the SAME unified WorkbenchWindow.
        dock.openTerminal(for: b)
        XCTAssertEqual(model.workbenchWindows.count, 1)
        XCTAssertEqual(model.terminalSessions.count, 2)
        XCTAssertEqual(workbench.state.selectedNodeID, b)
        XCTAssertTrue(buffer(first.terminal).contains("retained-session-A"))

        dock.shutdown()
        await model.shutdown()
    }

    @MainActor
    func testWorkspaceMonitorTogglePreservesShellAndOutput() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let server = model.servers[0]
        let workspace = try XCTUnwrap(model.openWorkspaceTerminal(for: server.id))
        let originalContent = workspace.window.contentView
        let shell = try XCTUnwrap(workspace.terminalSession)
        shell.terminal.feed(text: "\r\nanimation-keeps-this-output\r\n")
        workspace.toggleMonitorCollapsed()
        XCTAssertEqual(workspace.presentation.monitorWidth, 240)
        workspace.toggleMonitorCollapsed()
        XCTAssertTrue(workspace.window.contentView === originalContent)
        XCTAssertTrue(workspace.presentation.terminal === shell)
        XCTAssertEqual(workspace.presentation.monitorWidth, 0)
        XCTAssertFalse(shell.terminal.geometrySuspended)
        XCTAssertTrue(buffer(shell.terminal).contains("animation-keeps-this-output"))
        workspace.forceCloseAndDisconnect()
        await model.shutdown()
    }

    @MainActor
    func testDroppedWorkspaceKeepsPositionAcrossSwitchCollapseAndReset() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let dock = MultiHostStripController(model: model)
        defer { dock.shutdown() }
        dock.revealDrawer(focus: false, animated: false)
        let a = model.servers[0].id, b = model.servers[1].id
        dock.session.open(a)
        try await settle(dock.presentation)
        let screen = MonitorScreenGeometry.visibleFrame(for: dock.preview)
        let dropped = CGPoint(x: screen.minX + 20, y: screen.minY + 20)
        dock.preview.onFloatingDrag?(true)
        dock.preview.setFrameOrigin(dropped)
        dock.preview.onFloatingDrag?(false)
        let topLeft = CGPoint(x: dock.preview.frame.minX, y: dock.preview.frame.maxY)
        dock.session.open(b)
        XCTAssertEqual(dock.preview.frame.minX, topLeft.x, accuracy: 1)
        dock.session.dismiss(); dock.session.open(a)
        XCTAssertEqual(dock.preview.frame.minX, topLeft.x, accuracy: 1)
        dock.resetPreviewPosition()
        try await settle(dock.presentation)
        let expected = MonitorDockLayout.previewFrame(anchor: dock.edge.drawerFrame, size: dock.preview.frame.size,
            screens: MonitorScreenGeometry.visibleFrames)
        // AppKit's NSWindow.setFrame(_:display:) snaps fractional centered origins (e.g. 139.5 -> 139.0)
        // onto the WindowServer integral point grid on odd-height display visibleFrames.
        let actual = dock.preview.frame
        XCTAssertEqual(actual.origin.x, expected.origin.x, accuracy: 1.0, "actual=\(actual) expected=\(expected)")
        XCTAssertEqual(actual.origin.y, expected.origin.y, accuracy: 1.0, "actual=\(actual) expected=\(expected)")
        XCTAssertEqual(actual.size.width, expected.size.width, accuracy: 0.5, "actual=\(actual) expected=\(expected)")
        XCTAssertEqual(actual.size.height, expected.size.height, accuracy: 0.5, "actual=\(actual) expected=\(expected)")
        await model.shutdown()
    }

    @MainActor
    func testSwitchingToAnotherApplicationKeepsExpandedTerminalVisibleAndDismissesMonitorOnlyPreview() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let dock = MultiHostStripController(model: model)
        dock.revealDrawer(focus: false, animated: false)
        let id = model.servers[0].id

        // Monitor-only floating preview auto-dismisses when switching to another app.
        dock.session.open(id)
        try await settle(dock.presentation)
        XCTAssertGreaterThan(dock.preview.level.rawValue, NSWindow.Level.normal.rawValue)
        dock.applicationActivated(processIdentifier: -1)
        XCTAssertNil(dock.session.previewID)
        XCTAssertFalse(dock.preview.isVisible)
        XCTAssertTrue(dock.panel.isVisible)

        // Opening Terminal opens unified standard WorkbenchWindow that stays visible when switching apps.
        dock.openTerminal(for: id)
        let workbench = try XCTUnwrap(model.workbenchWindowController)
        let shell = try XCTUnwrap(model.existingTerminalSession(for: id))
        shell.terminal.feed(text: "retained-after-app-switch")
        XCTAssertEqual(workbench.window.level, .normal)
        XCTAssertTrue(workbench.window.canBecomeMain)
        dock.applicationActivated(processIdentifier: -1)
        dock.closeIfOutside()
        XCTAssertTrue(workbench.window.isVisible, "Workbench window must stay visible when switching apps")
        XCTAssertTrue(buffer(shell.terminal).contains("retained-after-app-switch"))

        // Closing the active tab removes the session; detaching closes the window.
        model.closeWorkbenchRemoteTab(shell.id)
        workbench.detachAndClose()
        XCTAssertFalse(model.hasOpenStandardWorkspaceWindows)
        XCTAssertEqual(model.sessions(for: id).count, 0)
        dock.shutdown(); await model.shutdown()
    }

    @MainActor
    func testTerminalReopensWithMonitorUntilExplicitlyClosed() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let dock = MultiHostStripController(model: model)
        dock.revealDrawer(focus: false, animated: false)
        let a = model.servers[0].id
        let b = model.servers[1].id

        // Opening terminal on A shows green terminal badge in Monitor Dock via model.workspaceTerminalOpenHostIDs.
        dock.openTerminal(for: a)
        let workbench = try XCTUnwrap(model.workbenchWindowController)
        XCTAssertTrue(model.workspaceTerminalOpenHostIDs.contains(a))
        XCTAssertFalse(dock.preview.isVisible)

        // Hovering/opening B in Monitor Dock stays pure floating monitor preview without touching workbench A.
        dock.session.open(b)
        try await settle(dock.presentation)
        XCTAssertEqual(dock.session.previewID, b)
        XCTAssertTrue(dock.preview.isVisible)
        XCTAssertTrue(workbench.window.isVisible)

        // Clicking terminal for A again dismisses hover preview and brings existing tab A to front without duplicating it.
        let initialTabID = try XCTUnwrap(model.existingTerminalSession(for: a)).id
        dock.openTerminal(for: a)
        XCTAssertFalse(dock.preview.isVisible)
        XCTAssertEqual(model.sessions(for: a).count, 1)
        XCTAssertEqual(workbench.state.selectedSessionID, initialTabID)

        // Explicitly closing the tab and detaching clears the badge.
        model.closeWorkbenchRemoteTab(initialTabID)
        workbench.detachAndClose()
        XCTAssertFalse(model.workspaceTerminalOpenHostIDs.contains(a))
        XCTAssertFalse(model.hasOpenStandardWorkspaceWindows)

        dock.shutdown(); await model.shutdown()
    }

    @MainActor
    func testDockPanelPreservesFloatingMonitorPanelSuperclassAfterN3Retirement() {
        _ = NSApplication.shared
        let dockPanel = DockPanel(
            contentRect: NSRect(x: 0, y: 0, width: 28, height: 76),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        XCTAssertTrue((dockPanel as Any) is FloatingMonitorPanel, "DockPanel must continue inheriting from FloatingMonitorPanel")
    }

    @MainActor
    func testGlobalAppearancePropagatesToDockPanelsAndTerminal() async throws {
        _ = NSApplication.shared
        let savedAppearanceKey = UserDefaults.standard.object(forKey: "app.appearance.v1")
        let savedStoreAppearance = AppAppearanceStore.shared.value
        defer {
            AppAppearanceStore.shared.set(savedStoreAppearance)
            if let savedAppearanceKey {
                UserDefaults.standard.set(savedAppearanceKey, forKey: "app.appearance.v1")
            } else {
                UserDefaults.standard.removeObject(forKey: "app.appearance.v1")
            }
        }
        let model = AppModel(isDemo: true)
        let id = model.servers[0].id
        let shell = try XCTUnwrap(model.terminalSession(for: id))

        model.updateAppAppearance(.light)
        XCTAssertEqual(model.appAppearance, .light)
        XCTAssertEqual(model.stripAppearance, .light)
        XCTAssertEqual(model.defaultPanelPreferences.appearance, .light)
        XCTAssertEqual(model.states[id]?.preferences.appearance, .light)
        let lightBg = try XCTUnwrap(shell.terminal.nativeBackgroundColor.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(lightBg.redComponent, 0.9, "Terminal background must switch to light palette")

        model.updateAppAppearance(.dark)
        XCTAssertEqual(model.appAppearance, .dark)
        XCTAssertEqual(model.stripAppearance, .dark)
        XCTAssertEqual(model.defaultPanelPreferences.appearance, .dark)
        let darkBg = try XCTUnwrap(shell.terminal.nativeBackgroundColor.usingColorSpace(.sRGB))
        XCTAssertLessThan(darkBg.redComponent, 0.15, "Terminal background must switch back to dark palette")

        // Built-in Powerlevel10k / Catppuccin themes and CJK + Nerd Font cascade
        shell.selectTheme(.p10kDark)
        XCTAssertEqual(shell.colorTheme, .p10kDark)
        shell.selectTheme(.catppuccinLatte)
        let latteBg = try XCTUnwrap(shell.terminal.nativeBackgroundColor.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(latteBg.redComponent, 0.9, "Catppuccin Latte must apply light palette")
        shell.selectTheme(.adaptive)

        let cascade = shell.terminal.font.fontDescriptor.object(forKey: .cascadeList) as? [NSFontDescriptor]
        XCTAssertNotNil(cascade, "Terminal font must include CoreText fallback cascade for p10k Nerd Font icons and Chinese CJK")
        shell.terminal.feed(text: "中文测试 · 生产服务器 · \u{e0b0} main\r\n")
        XCTAssertTrue(buffer(shell.terminal).contains("中文测试 · 生产服务器"))

        await model.shutdown()
    }

    @MainActor
    func testHiddenDetachedPanelsStayUnmountedAndSteadyMetricsDoNotInvalidateAppModel() throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let firstID = try XCTUnwrap(model.servers.first?.id)
        let state = try XCTUnwrap(model.states[firstID])

        // Steady-state 1 Hz metric frames must not spam AppModel @Observable invalidation.
        final class Counter: @unchecked Sendable { var count = 0 }
        let appInvalidations = Counter()
        func armAppObservation() {
            withObservationTracking {
                _ = model.servers
                _ = model.statusRevision
            } onChange: {
                appInvalidations.count += 1
            }
        }

        let now = Date()
        func makeSnapshot(seq: Int64, cpu: Double) -> LinuxMetricsSnapshot {
            let status = LinuxModuleStatus(.available, sampledAt: now.addingTimeInterval(Double(seq)))
            return LinuxMetricsSnapshot(
                receivedAt: now.addingTimeInterval(Double(seq)),
                serverUptime: 100 + Double(seq),
                sequence: seq,
                host: nil,
                cpu: LinuxCPUUsage(overallPercent: cpu, perCore: [:], loadAverages: [0.2, 0.2, 0.2]),
                memory: LinuxMemoryUsage(totalBytes: 1024, availableBytes: 512, usedBytes: 512, swapTotalBytes: 0, swapUsedBytes: 0, cachedBytes: 0),
                networks: [], disks: [], volumes: [], temperatures: [], processes: [], containers: [],
                modules: ["cpu": status, "memory": status]
            )
        }

        // First sample transitions isMonitoring false -> true and connectionMessage -> "SSH · 实时".
        state.apply(makeSnapshot(seq: 1, cpu: 15))
        appInvalidations.count = 0
        armAppObservation()

        // Subsequent 20 steady-state metric frames must trigger ZERO AppModel invalidations.
        for tick in 2...21 {
            state.apply(makeSnapshot(seq: Int64(tick), cpu: Double(tick)))
        }
        XCTAssertEqual(appInvalidations.count, 0, "Steady per-second metric frames must not broadcast global AppModel invalidations")

        // Genuine alert/connection transitions must still propagate immediately.
        state.alertMessage = "CPU 连续超过阈值"
        XCTAssertGreaterThan(appInvalidations.count, 0)
    }

    @MainActor
    func testPinnedTerminalSurvivesAppSwitchAndDetachHandsOffExpandedSession() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let dock = MultiHostStripController(model: model)
        dock.revealDrawer(focus: false, animated: false)
        let id = model.servers[0].id
        dock.openTerminal(for: id)
        let workbench = try XCTUnwrap(model.workbenchWindowController)
        defer { workbench.detachAndClose() }
        let shell = try XCTUnwrap(model.existingTerminalSession(for: id))
        shell.terminal.feed(text: "pinned-session-content")

        dock.applicationActivated(processIdentifier: -1)
        dock.closeIfOutside()
        XCTAssertTrue(workbench.window.isVisible, "Workbench window must stay visible when switching apps")
        XCTAssertTrue(shell.isPresented)
        XCTAssertEqual(shell.terminal.window, workbench.window)
        XCTAssertTrue(buffer(shell.terminal).contains("pinned-session-content"))

        dock.shutdown()
        await model.shutdown()
    }

    @MainActor
    func testClosingWorkspaceWindowDetachesLiveSessionsWithoutStoppingThem() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let hostID = try XCTUnwrap(model.servers.first?.id)
        let workspace = try XCTUnwrap(model.openWorkspaceTerminal(for: hostID))
        let session = try XCTUnwrap(workspace.terminalSession)
        session.tabState.status = .connected
        session.terminal.feed(text: "\r\nsurvives-window-close\r\n")

        XCTAssertTrue(workspace.windowShouldClose(workspace.window))
        workspace.detachAndCloseWindow()

        XCTAssertFalse(session.isPresented)
        XCTAssertEqual(session.status, .connected, "Closing the workspace window must detach UI without stopping live sessions")
        XCTAssertTrue(model.terminalSessions.contains(where: { $0.id == session.id }))
        XCTAssertTrue(buffer(session.terminal).contains("survives-window-close"))
        await model.shutdown()
    }

    @MainActor
    func testAnimatedExpandPreSizesPTYWithoutMidStartupResizeOrOrphanZshPercent() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let dock = MultiHostStripController(model: model)
        defer { dock.shutdown() }
        dock.revealDrawer(focus: false, animated: false)
        let id = model.servers[0].id
        dock.session.open(id)

        // Open terminal in unified WorkbenchWindow; columns/rows must already match final geometry BEFORE process start.
        dock.openTerminal(for: id)
        let workbench = try XCTUnwrap(model.workbenchWindowController)
        defer { workbench.detachAndClose() }
        let shell = try XCTUnwrap(model.existingTerminalSession(for: id))
        let preSettleCols = shell.columns
        let preSettleRows = shell.rows
        XCTAssertGreaterThan(preSettleCols, 60)
        XCTAssertGreaterThan(preSettleRows, 20)

        // Simulate Zsh PROMPT_SP (`%` + (cols - 1) spaces + `\r \r`) + p10k prompt arriving immediately!
        let promptSP = "\u{1b}[1m\u{1b}[7m%\u{1b}[27m\u{1b}[1m\u{1b}[0m"
            + String(repeating: " ", count: max(0, preSettleCols - 1))
            + "\r \r"
        shell.terminal.feed(text: promptSP + "deploy@prod ~/app \u{e0b0} ")

        workbench.window.contentView?.layoutSubtreeIfNeeded()
        shell.refreshDimensions()

        XCTAssertEqual(shell.columns, preSettleCols, "Columns must not jump after layout settles")
        XCTAssertEqual(shell.rows, preSettleRows, "Rows must not jump after layout settles")
        let topLine = shell.terminal.getTerminal().getLine(row: 0)?.translateToString(trimRight: true) ?? ""
        XCTAssertFalse(topLine.hasPrefix("%"), "Zsh PROMPT_SP must cleanly erase '%' without leaving an orphan '%' at row 0, got: \(topLine)")
        XCTAssertTrue(topLine.contains("deploy@prod ~/app"), "First prompt must remain intact on row 0 without duplication, got: \(topLine)")

        await model.shutdown()
    }
}
