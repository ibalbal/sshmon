import AppKit
import Observation
import XCTest
@testable import SwiftTerm
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class TerminalWorkspacePresentationTests: SSHTerminalTestCase {
    @MainActor
    func testFloatingWindowLaysOutBeforeFeedingItsFirstPrompt() async throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "preview", host: "demo.invalid")
        let state = HostState(server: server, isDemo: true)
        let session = SSHTerminalSession(server: server, isDemo: true, presenter: AuthenticationPresenter())
        let controller = FloatingPanelController(model: state)
        defer { controller.hide() }
        let window = controller.panel.windowNumber
        controller.toggleTerminal(session)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(controller.panel.windowNumber, window)
        XCTAssertGreaterThan(session.terminal.frame.width, 400)
        XCTAssertGreaterThan(session.columns, 40)
        XCTAssertTrue(buffer(session.terminal).contains("deploy@preview:~$ uptime"), buffer(session.terminal))
        session.changeFont(by: 1)
        XCTAssertEqual(session.columns, session.terminal.getTerminal().cols)
        controller.collapseTerminal()
        XCTAssertFalse(session.isPresented)
        XCTAssertTrue(buffer(session.terminal).contains("docker ps"))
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

        // Opening Terminal dismisses hover preview and opens one shared standard macOS Workspace window (Option A).
        dock.openTerminal(for: a)
        XCTAssertFalse(dock.preview.isVisible)
        let workspace = try XCTUnwrap(model.primaryWorkspaceWindow)
        let first = try XCTUnwrap(model.existingTerminalSession(for: a))
        first.terminal.feed(text: "\r\nretained-session-A\r\n")
        XCTAssertTrue(workspace.window.canBecomeMain)
        XCTAssertEqual(workspace.window.level, .normal)
        XCTAssertEqual(workspace.presentation.monitorWidth, 240)
        XCTAssertEqual(model.states[a]?.connectionGeneration, monitorGeneration)
        XCTAssertFalse(model.states[a]?.connecting ?? true)

        // Opening Terminal for Server B merges into the SAME standard Workspace window as a tab.
        dock.openTerminal(for: b)
        XCTAssertEqual(model.workspaceWindows.count, 1)
        XCTAssertEqual(workspace.openTabs.count, 2)
        XCTAssertTrue(buffer(first.terminal).contains("retained-session-A"))

        dock.shutdown()
        await model.shutdown()
    }

    @MainActor
    func testAnimatedWorkspaceCanReverseWithoutReplacingTheShellOrLosingItsOutput() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let server = model.servers[0]
        let state = try XCTUnwrap(model.states[server.id])
        let panelController = FloatingPanelController(model: state)
        defer { panelController.hide() }
        panelController.show()
        let originalFrame = panelController.panel.frame
        let originalContent = panelController.panel.contentView
        let shell = try XCTUnwrap(model.terminalSession(for: server.id))
        panelController.toggleTerminal(shell)
        shell.terminal.feed(text: "\r\nanimation-keeps-this-output\r\n")
        try await Task.sleep(for: .milliseconds(70))
        panelController.collapseTerminal()
        try await Task.sleep(for: .milliseconds(35))
        panelController.toggleTerminal(shell)
        try await settle(panelController.presentation)
        XCTAssertTrue(panelController.panel.contentView === originalContent)
        XCTAssertTrue(panelController.presentation.terminal === shell)
        XCTAssertEqual(panelController.presentation.monitorWidth, 240)
        XCTAssertFalse(shell.terminal.geometrySuspended)
        XCTAssertTrue(buffer(shell.terminal).contains("animation-keeps-this-output"))
        panelController.collapseTerminal()
        try await settle(panelController.presentation)
        XCTAssertEqual(panelController.panel.frame.width, originalFrame.width, accuracy: 1)
        XCTAssertNil(panelController.presentation.terminal)
        XCTAssertFalse(shell.terminal.geometrySuspended)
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
        XCTAssertEqual(dock.preview.frame, expected)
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

        // Opening Terminal opens a real standard NSWindow that stays visible when switching apps.
        dock.openTerminal(for: id)
        let workspace = try XCTUnwrap(model.primaryWorkspaceWindow)
        let shell = try XCTUnwrap(workspace.terminalSession)
        shell.terminal.feed(text: "retained-after-app-switch")
        XCTAssertEqual(workspace.window.level, .normal)
        XCTAssertTrue(workspace.window.canBecomeMain)
        dock.applicationActivated(processIdentifier: -1)
        dock.closeIfOutside()
        XCTAssertTrue(workspace.window.isVisible, "Standard Workspace window must stay visible when switching apps")
        XCTAssertTrue(buffer(shell.terminal).contains("retained-after-app-switch"))

        // Closing the Workspace window (Option B) disconnects and cleans up its tabs.
        workspace.forceCloseAndDisconnect()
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
        let workspace = try XCTUnwrap(model.primaryWorkspaceWindow)
        XCTAssertTrue(model.workspaceTerminalOpenHostIDs.contains(a))
        XCTAssertFalse(dock.preview.isVisible)

        // Hovering/opening B in Monitor Dock stays pure floating monitor preview without touching workspace A.
        dock.session.open(b)
        try await settle(dock.presentation)
        XCTAssertEqual(dock.session.previewID, b)
        XCTAssertTrue(dock.preview.isVisible)
        XCTAssertTrue(workspace.window.isVisible)

        // Clicking terminal for A again dismisses hover preview and brings existing tab A to front without duplicating it.
        let initialTabID = workspace.terminalSession?.id
        dock.openTerminal(for: a)
        XCTAssertFalse(dock.preview.isVisible)
        XCTAssertEqual(workspace.openTabs.count, 1)
        XCTAssertEqual(workspace.terminalSession?.id, initialTabID)

        // Explicitly closing the workspace disconnects and clears the badge.
        workspace.forceCloseAndDisconnect()
        XCTAssertFalse(model.workspaceTerminalOpenHostIDs.contains(a))
        XCTAssertFalse(model.hasOpenStandardWorkspaceWindows)

        dock.shutdown(); await model.shutdown()
    }

    @MainActor
    func testDetachedCompactPanelLocksHeightAndTerminalExpandsToFullWidth() async throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "detached-compact", host: "demo.invalid")
        let state = HostState(server: server, isDemo: true)
        state.updatePreferences { $0.compact = true; $0.width = 320 }
        let controller = FloatingPanelController(model: state)
        defer { controller.hide() }

        controller.show()
        try await settle(controller.presentation)
        XCTAssertEqual(controller.panel.frame.height, FloatingPanelController.compactPanelHeight, accuracy: 1)
        XCTAssertEqual(controller.panel.minSize.height, FloatingPanelController.compactPanelHeight, accuracy: 1)
        XCTAssertEqual(controller.panel.maxSize.height, FloatingPanelController.compactPanelHeight, accuracy: 1)

        let session = SSHTerminalSession(server: server, isDemo: true, presenter: AuthenticationPresenter())
        controller.toggleTerminal(session)
        try await settle(controller.presentation)
        XCTAssertGreaterThan(controller.panel.frame.width, 800,
                             "Detached panel terminal must expand to full monitor+terminal width, not clamp at 440pt")
        XCTAssertNotNil(controller.presentation.terminal)
        XCTAssertEqual(controller.presentation.terminalOpacity, 1, accuracy: 0.01)

        controller.collapseTerminal()
        try await settle(controller.presentation)
        XCTAssertEqual(controller.panel.frame.height, FloatingPanelController.compactPanelHeight, accuracy: 1)
        XCTAssertEqual(controller.panel.frame.width, 320, accuracy: 1)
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

        // Hidden detached panels must not instantiate NSHostingView at launch.
        let panelController = FloatingPanelController(model: state)
        XCTAssertFalse(panelController.isContentMounted, "Hidden panels must not mount SwiftUI views or timers")
        panelController.show()
        XCTAssertTrue(panelController.isContentMounted)
        panelController.hide()
        XCTAssertFalse(panelController.isContentMounted, "Hiding a detached panel without a terminal must release its view hierarchy")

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
        let workspace = try XCTUnwrap(model.primaryWorkspaceWindow)
        let shell = try XCTUnwrap(workspace.terminalSession)
        shell.terminal.feed(text: "pinned-session-content")

        dock.applicationActivated(processIdentifier: -1)
        dock.closeIfOutside()
        XCTAssertTrue(workspace.window.isVisible, "Standard Workspace window must stay visible when switching apps")
        XCTAssertTrue(shell.isPresented)
        XCTAssertEqual(shell.terminal.window, workspace.window)
        XCTAssertTrue(buffer(shell.terminal).contains("pinned-session-content"))

        dock.shutdown()
        await model.shutdown()
    }

    @MainActor
    func testClickThroughIsSuspendedWhileTerminalIsExpandedAndRestoredOnCollapse() async throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "clickthrough", host: "demo.invalid")
        let state = HostState(server: server, isDemo: true)
        state.updatePreferences { $0.clickThrough = true }
        let panelController = FloatingPanelController(model: state)
        defer { panelController.hide() }

        panelController.show()
        XCTAssertTrue(panelController.panel.ignoresMouseEvents)

        let session = SSHTerminalSession(server: server, isDemo: true, presenter: AuthenticationPresenter())
        panelController.toggleTerminal(session)
        try await settle(panelController.presentation)
        XCTAssertFalse(panelController.panel.ignoresMouseEvents, "Interactive SSH terminal must never be locked out by click-through")

        panelController.collapseTerminal()
        try await settle(panelController.presentation)
        XCTAssertTrue(panelController.panel.ignoresMouseEvents, "Collapsing terminal must restore configured click-through")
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

        // Open terminal in standard Workspace window; columns/rows must already match final geometry BEFORE process start.
        dock.openTerminal(for: id)
        let workspace = try XCTUnwrap(model.primaryWorkspaceWindow)
        let shell = try XCTUnwrap(workspace.terminalSession)
        let preSettleCols = shell.columns
        let preSettleRows = shell.rows
        XCTAssertGreaterThan(preSettleCols, 60)
        XCTAssertGreaterThan(preSettleRows, 20)

        // Simulate Zsh PROMPT_SP (`%` + (cols - 1) spaces + `\r \r`) + p10k prompt arriving immediately!
        let promptSP = "\u{1b}[1m\u{1b}[7m%\u{1b}[27m\u{1b}[1m\u{1b}[0m"
            + String(repeating: " ", count: max(0, preSettleCols - 1))
            + "\r \r"
        shell.terminal.feed(text: promptSP + "deploy@prod ~/app \u{e0b0} ")

        workspace.window.contentView?.layoutSubtreeIfNeeded()
        shell.refreshDimensions()

        XCTAssertEqual(shell.columns, preSettleCols, "Columns must not jump after layout settles")
        XCTAssertEqual(shell.rows, preSettleRows, "Rows must not jump after layout settles")
        let topLine = shell.terminal.getTerminal().getLine(row: 0)?.translateToString(trimRight: true) ?? ""
        XCTAssertFalse(topLine.hasPrefix("%"), "Zsh PROMPT_SP must cleanly erase '%' without leaving an orphan '%' at row 0, got: \(topLine)")
        XCTAssertTrue(topLine.contains("deploy@prod ~/app"), "First prompt must remain intact on row 0 without duplication, got: \(topLine)")

        await model.shutdown()
    }
}
