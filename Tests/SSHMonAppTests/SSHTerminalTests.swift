import AppKit
import XCTest
@testable import SwiftTerm
import Combine
@testable import SSHMonApp
@testable import SSHMonCore

final class SSHTerminalTests: XCTestCase {
    @MainActor
    func testRealPTYRoundTripAndTerminalSize() async throws {
        _ = NSApplication.shared
        let terminal = SSHShellView(frame: NSRect(x: 0, y: 0, width: 700, height: 340))
        defer { terminal.terminate() }
        terminal.startProcess(executable: "/bin/sh", args: ["-c", #"test -t 0 && test -t 1 || exit 7; stty size; printf '\033[32mPTY_READY\033[0m\r\n'; IFS= read -r reply; printf 'INPUT=%s\r\n' "$reply""#])
        XCTAssertTrue(terminal.process.running, "The shell must run inside a real pseudo-terminal")
        for _ in 0..<100 {
            if buffer(terminal).contains("PTY_READY") { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertTrue(buffer(terminal).contains("PTY_READY"), buffer(terminal))
        let size = terminal.getWindowSize()
        XCTAssertGreaterThan(size.ws_col, 40)
        XCTAssertGreaterThan(size.ws_row, 10)
        terminal.send(source: terminal, data: Array("sshmon-roundtrip\r".utf8)[...])
        for _ in 0..<100 {
            if buffer(terminal).contains("INPUT=sshmon-roundtrip") { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertTrue(buffer(terminal).contains("INPUT=sshmon-roundtrip"), buffer(terminal))
    }

    @MainActor
    func testEmulatorSupportsAlternateScreenAndCursorPositioning() {
        _ = NSApplication.shared
        let terminal = SSHShellView(frame: NSRect(x: 0, y: 0, width: 700, height: 340))
        terminal.feed(text: "normal-screen")
        terminal.feed(text: "\u{1b}[?1049h\u{1b}[2J\u{1b}[Hfull-screen-program")
        XCTAssertTrue(buffer(terminal).contains("full-screen-program"))
        XCTAssertFalse(buffer(terminal).contains("normal-screen"))
        terminal.feed(text: "\u{1b}[?1049l")
        XCTAssertTrue(buffer(terminal).contains("normal-screen"))
        XCTAssertFalse(buffer(terminal).contains("full-screen-program"))
    }

    @MainActor
    func testDemoNeverStartsAShellOrAcceptsInputAndDoesNotDuplicateOutput() {
        _ = NSApplication.shared
        let session = SSHTerminalSession(server: ServerDefinition(name: "preview", host: "demo.invalid"), isDemo: true, presenter: AuthenticationPresenter())
        session.start()
        session.showPreview()
        let first = buffer(session.terminal)
        session.showPreview()
        XCTAssertEqual(buffer(session.terminal), first)
        XCTAssertFalse(session.terminal.acceptsShellInput)
        XCTAssertFalse(session.terminal.process.running)
        XCTAssertEqual(session.statusText, "DEMO · 仅预览")
    }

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
        dock.panel.orderFrontRegardless()
        let a = model.servers[0].id, b = model.servers[1].id
        let monitorGeneration = model.states[a]!.connectionGeneration
        dock.session.open(a)
        let originalWindow = dock.preview.windowNumber
        let narrowWidth = dock.preview.frame.width
        dock.openTerminal(for: a)
        try await settle(dock.presentation)
        let first = try XCTUnwrap(model.existingTerminalSession(for: a))
        first.terminal.feed(text: "\r\nretained-session-A\r\n")
        XCTAssertGreaterThan(dock.preview.frame.width, narrowWidth + 350,
            "expanded=\(dock.session.terminalExpanded), preview=\(dock.preview.frame), dock=\(dock.panel.frame), monitor=\(model.states[a]!.preferences.width), screens=\(NSScreen.screens.map(\.visibleFrame))")
        XCTAssertEqual(dock.preview.windowNumber, originalWindow)
        XCTAssertEqual(dock.presentation.monitorWidth, 240)
        XCTAssertFalse(dock.preview.frame.intersects(dock.panel.frame), "Expanded details must keep the host switcher reachable")
        dock.session.open(b)
        XCTAssertNil(model.existingTerminalSession(for: b), "Switching to a host whose terminal was not opened must not create or authenticate a shell")
        XCTAssertFalse(first.isPresented)
        XCTAssertFalse(dock.session.terminalExpanded)
        dock.session.open(a)
        XCTAssertTrue(dock.session.terminalExpanded, "Returning to a host whose terminal was left open must reopen monitor and terminal together")
        XCTAssertTrue(model.existingTerminalSession(for: a) === first)
        XCTAssertTrue(buffer(first.terminal).contains("retained-session-A"))
        XCTAssertEqual(dock.preview.windowNumber, originalWindow)
        XCTAssertEqual(model.states[a]?.connectionGeneration, monitorGeneration)
        XCTAssertFalse(model.states[a]?.connecting ?? true)
        dock.session.setTerminalExpanded(false)
        try await settle(dock.presentation)
        XCTAssertEqual(dock.preview.frame.width, narrowWidth, accuracy: 1)
        XCTAssertTrue(buffer(first.terminal).contains("retained-session-A"))
        dock.shutdown()
        await model.shutdown()
    }

    @MainActor
    func testAnimatedWorkspaceCanReverseWithoutReplacingTheShellOrLosingItsOutput() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let dock = MultiHostStripController(model: model)
        dock.panel.orderFrontRegardless()
        let id = model.servers[0].id
        dock.session.open(id)
        let originalFrame = dock.preview.frame
        let originalContent = dock.preview.contentView
        dock.openTerminal(for: id)
        let shell = try XCTUnwrap(model.existingTerminalSession(for: id))
        shell.terminal.feed(text: "\r\nanimation-keeps-this-output\r\n")
        try await Task.sleep(for: .milliseconds(70))
        dock.session.setTerminalExpanded(false)
        try await Task.sleep(for: .milliseconds(35))
        dock.session.setTerminalExpanded(true)
        try await settle(dock.presentation)
        XCTAssertTrue(dock.preview.contentView === originalContent)
        XCTAssertTrue(dock.presentation.terminal === shell)
        XCTAssertEqual(dock.presentation.monitorWidth, 240)
        XCTAssertFalse(shell.terminal.geometrySuspended)
        XCTAssertTrue(buffer(shell.terminal).contains("animation-keeps-this-output"))
        dock.session.setTerminalExpanded(false)
        try await settle(dock.presentation)
        XCTAssertEqual(dock.preview.frame.width, originalFrame.width, accuracy: 1)
        XCTAssertEqual(dock.preview.frame.minX, originalFrame.minX, accuracy: 1)
        XCTAssertNil(dock.presentation.terminal)
        XCTAssertFalse(shell.terminal.geometrySuspended)
        dock.shutdown()
        await model.shutdown()
    }

    @MainActor
    func testDroppedWorkspaceKeepsPositionAcrossSwitchCollapseAndReset() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let dock = MultiHostStripController(model: model)
        defer { dock.shutdown() }
        dock.panel.orderFrontRegardless()
        let a = model.servers[0].id, b = model.servers[1].id
        dock.openTerminal(for: a)
        try await settle(dock.presentation)
        let screen = MonitorScreenGeometry.visibleFrame(for: dock.preview)
        let dropped = CGPoint(x: screen.minX + 20, y: screen.minY + 20)
        dock.preview.onFloatingDrag?(true)
        dock.preview.setFrameOrigin(dropped)
        dock.preview.onFloatingDrag?(false)
        let topLeft = CGPoint(x: dock.preview.frame.minX, y: dock.preview.frame.maxY)
        dock.session.open(b)
        XCTAssertEqual(dock.preview.frame.minX, topLeft.x, accuracy: 1)
        dock.session.setTerminalExpanded(false)
        try await settle(dock.presentation)
        XCTAssertEqual(dock.preview.frame.minX, topLeft.x, accuracy: 1)
        XCTAssertEqual(dock.preview.frame.maxY, topLeft.y, accuracy: 1)
        dock.session.dismiss(); dock.session.open(a)
        XCTAssertEqual(dock.preview.frame.minX, topLeft.x, accuracy: 1)
        dock.resetPreviewPosition()
        try await settle(dock.presentation)
        let expected = MonitorDockLayout.previewFrame(anchor: dock.panel.frame, size: dock.preview.frame.size,
            screens: MonitorScreenGeometry.visibleFrames)
        XCTAssertEqual(dock.preview.frame, expected)
        await model.shutdown()
    }

    @MainActor
    func testSwitchingToAnotherApplicationKeepsExpandedTerminalVisibleAndDismissesMonitorOnlyPreview() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let dock = MultiHostStripController(model: model)
        dock.panel.orderFrontRegardless()
        let id = model.servers[0].id
        dock.openTerminal(for: id)
        try await settle(dock.presentation)
        let shell = try XCTUnwrap(model.existingTerminalSession(for: id))
        shell.terminal.feed(text: "retained-after-app-switch")

        // Clicking another application or outside keeps the expanded SSH terminal window open (not dismissed),
        // while using normal window level so other active apps can naturally cover it without forced always-on-top.
        XCTAssertEqual(dock.preview.level, .normal)
        shell.isPinned = false
        dock.applicationActivated(processIdentifier: -1)
        dock.closeIfOutside()
        XCTAssertEqual(dock.session.previewID, id, "Visible SSH terminal window must never disappear when clicking another application")
        XCTAssertTrue(dock.preview.isVisible)
        XCTAssertTrue(buffer(shell.terminal).contains("retained-after-app-switch"))

        // Once the SSH terminal pane is explicitly closed (monitor-only preview), floating level and auto-dismiss are restored.
        dock.session.closeTerminalPane()
        try await settle(dock.presentation)
        XCTAssertFalse(dock.session.terminalExpanded)
        XCTAssertGreaterThan(dock.preview.level.rawValue, NSWindow.Level.normal.rawValue)
        dock.applicationActivated(processIdentifier: -1)
        XCTAssertNil(dock.session.previewID)
        XCTAssertFalse(dock.preview.isVisible)
        XCTAssertTrue(dock.panel.isVisible)
        XCTAssertTrue(buffer(shell.terminal).contains("retained-after-app-switch"))
        dock.shutdown(); await model.shutdown()
    }

    @MainActor
    func testTerminalReopensWithMonitorUntilExplicitlyClosed() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let dock = MultiHostStripController(model: model)
        dock.panel.orderFrontRegardless()
        let a = model.servers[0].id
        let b = model.servers[1].id

        dock.openTerminal(for: a)
        try await settle(dock.presentation)
        XCTAssertTrue(dock.session.terminalExpanded)
        XCTAssertTrue(dock.session.terminalOpenHostIDs.contains(a))

        // Switching to server B opens monitor only, while remembering server A's terminal.
        dock.session.open(b)
        try await settle(dock.presentation)
        XCTAssertEqual(dock.session.previewID, b)
        XCTAssertFalse(dock.session.terminalExpanded)

        // Clicking server A again reopens monitor + terminal together.
        dock.session.open(a)
        try await settle(dock.presentation)
        XCTAssertEqual(dock.session.previewID, a)
        XCTAssertTrue(dock.session.terminalExpanded)

        // Dismissing preview window preserves terminal pairing for both hover and click.
        dock.session.dismiss()
        XCTAssertNil(dock.session.previewID)
        dock.session.hover(a, entered: true)
        try await Task.sleep(for: .milliseconds(300))
        dock.session.tick()
        try await settle(dock.presentation)
        XCTAssertEqual(dock.session.previewID, a)
        XCTAssertTrue(dock.session.terminalExpanded, "Hovering a host whose terminal was not explicitly closed must reopen terminal with monitor")

        // Clicking terminal on a freshly hovered host (without prior terminal) must open on first click even if keepOpen fires first.
        dock.session.dismiss()
        dock.session.hover(b, entered: true)
        try await Task.sleep(for: .milliseconds(300))
        dock.session.tick()
        XCTAssertEqual(dock.session.previewID, b)
        XCTAssertFalse(dock.session.terminalExpanded)
        dock.session.keepOpen()
        dock.session.setTerminalExpanded(true)
        try await settle(dock.presentation)
        XCTAssertTrue(dock.session.terminalExpanded)
        dock.collapseTerminal(for: b)
        try await settle(dock.presentation)

        // Explicitly closing terminal stops auto-opening it on future clicks/hovers.
        dock.session.open(a)
        try await settle(dock.presentation)
        dock.collapseTerminal(for: a)
        try await settle(dock.presentation)
        XCTAssertFalse(dock.session.terminalExpanded)
        XCTAssertFalse(dock.session.terminalOpenHostIDs.contains(a))

        dock.session.dismiss()
        dock.session.open(a)
        try await settle(dock.presentation)
        XCTAssertFalse(dock.session.terminalExpanded)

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
    func testHistoryStaysAnchoredDuringOutputAndReturningResumesFollowing() async throws {
        _ = NSApplication.shared
        let session = SSHTerminalSession(server: ServerDefinition(name: "scroll", host: "demo.invalid"),
            isDemo: true, presenter: AuthenticationPresenter())
        let terminal = session.terminal
        terminal.feed(text: (1...180).map { "log line \($0)\r\n" }.joined())
        terminal.scroll(toPosition: 0.4)
        try await Task.sleep(for: .milliseconds(30))
        let previousOffset = terminal.scrollbackDistance
        XCTAssertGreaterThan(previousOffset, 0)
        XCTAssertEqual(session.historyOffset, previousOffset)
        terminal.dataReceived(slice: Array((1...8).map { "new output \($0)\r\n" }.joined().utf8)[...])
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(terminal.scrollbackDistance, previousOffset + 8, "New logs must not steal the inspected viewport")
        XCTAssertTrue(session.hasNewOutput)
        session.returnToLatest()
        XCTAssertEqual(terminal.scrollbackDistance, 0)
        XCTAssertFalse(session.hasNewOutput)
        terminal.dataReceived(slice: Array("following again\r\n".utf8)[...])
        XCTAssertEqual(terminal.scrollbackDistance, 0)
    }

    @MainActor
    func testFontAndLineSpacingKeepAlternateScreenAndPTYGridConsistent() {
        _ = NSApplication.shared
        let session = SSHTerminalSession(server: ServerDefinition(name: "grid", host: "demo.invalid"),
            isDemo: true, presenter: AuthenticationPresenter())
        let terminal = session.terminal
        let originalRows = terminal.getTerminal().rows
        terminal.lineHeightMultiplier = 1.4
        XCTAssertLessThan(terminal.getTerminal().rows, originalRows)
        terminal.feed(text: "\u{1b}[?1049h\u{1b}[2J\u{1b}[Hfull-screen-stays")
        session.changeFont(by: 1)
        XCTAssertTrue(terminal.isAlternateScreen)
        XCTAssertTrue(buffer(terminal).contains("full-screen-stays"))
        XCTAssertEqual(terminal.scrollbackDistance, 0)
        XCTAssertEqual(Int(terminal.frame.height / terminal.rowHeight), terminal.getTerminal().rows)
        XCTAssertEqual(Int(terminal.getWindowSize().ws_row), session.rows)
        session.resetFont()
        XCTAssertEqual(session.fontSize, SSHTerminalAppearance.defaultFontSize)
        XCTAssertEqual(terminal.scrollerStyle, .overlay)
    }

    @MainActor
    func testStreamingOutputKeepsManualSelectionInANormalShell() {
        _ = NSApplication.shared
        let session = SSHTerminalSession(server: ServerDefinition(name: "selection", host: "demo.invalid"),
            isDemo: true, presenter: AuthenticationPresenter())
        session.terminal.feed(text: "copy this log line\r\n")
        session.terminal.selectAll()
        XCTAssertTrue(session.terminal.hasSelection)
        XCTAssertTrue(session.canCopy)
        session.terminal.dataReceived(slice: Array("new log arrived\r\n".utf8)[...])
        XCTAssertTrue(session.terminal.hasSelection, "Streaming logs must not erase a user's selection")
        session.terminal.selectNone()
        XCTAssertFalse(session.canCopy)
    }

    @MainActor
    func testFindFieldCountsAsTerminalInputFocus() {
        _ = NSApplication.shared
        let terminal = SSHShellView(frame: NSRect(x: 0, y: 0, width: 700, height: 340))
        let window = NSWindow(contentRect: terminal.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = terminal
        defer { window.close() }
        let field = NSTextField(frame: NSRect(x: 20, y: 20, width: 200, height: 24))
        terminal.addSubview(field)
        XCTAssertTrue(window.makeFirstResponder(field))
        XCTAssertTrue(terminal.ownsInputResponder, "Finding text must lock the same server as shell input")
        window.makeFirstResponder(nil)
        XCTAssertFalse(terminal.ownsInputResponder)
    }

    @MainActor
    func testDefaultBarCursorHasARealBlinkAnimationAfterFontChanges() throws {
        _ = NSApplication.shared
        let session = SSHTerminalSession(server: ServerDefinition(name: "cursor", host: "demo.invalid"),
            isDemo: true, presenter: AuthenticationPresenter())
        XCTAssertTrue(session.terminal.getTerminal().options.cursorStyle == .blinkBar)
        func blinkAnimation() -> CAAnimation? {
            session.terminal.subviews.compactMap { $0.layer?.animation(forKey: "opacity") }.first
        }
        let initial = try XCTUnwrap(blinkAnimation())
        XCTAssertGreaterThan(initial.duration, 0)
        XCTAssertTrue(initial.autoreverses)
        session.changeFont(by: 1)
        XCTAssertTrue(session.terminal.getTerminal().options.cursorStyle == .blinkBar)
        XCTAssertNotNil(blinkAnimation(), "Resizing the font must keep the caret blinking")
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

        // Steady-state 1 Hz metric frames must not spam AppModel.objectWillChange.
        var appInvalidations = 0
        let cancellable = model.objectWillChange.sink { _ in appInvalidations += 1 }
        defer { cancellable.cancel() }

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
        appInvalidations = 0

        // Subsequent 20 steady-state metric frames must trigger ZERO AppModel invalidations.
        for tick in 2...21 {
            state.apply(makeSnapshot(seq: Int64(tick), cpu: Double(tick)))
        }
        XCTAssertEqual(appInvalidations, 0, "Steady per-second metric frames must not broadcast global AppModel invalidations")

        // Genuine alert/connection transitions must still propagate immediately.
        state.alertMessage = "CPU 连续超过阈值"
        XCTAssertGreaterThan(appInvalidations, 0)
    }

    @MainActor
    func testSanitizedConfigurationArchiveRoundTripsAndDeduplicatesWithoutSecrets() throws {
        let source = AppModel(isDemo: true)
        let channel = SSHJumpChannel(name: "Office Bastion", host: "bastion.example.invalid", port: 2222, username: "ops")
        let jumpedServer = ServerDefinition(name: "db-internal", host: "10.20.0.8", port: 22, username: "postgres",
                                            authentication: .password, usesSSHConfig: false, jumpChannelID: channel.id)
        let archive = SSHMonConfigurationArchive(
            jumpChannels: [channel],
            servers: [jumpedServer],
            defaultPanelPreferences: source.defaultPanelPreferences,
            dockPreferences: source.dockPreferences
        )
        let data = try archive.encoded()
        let jsonText = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(jsonText.localizedCaseInsensitiveContains("secret"))

        let target = AppModel(isDemo: true)
        let firstImport = try target.importConfigurationData(data)
        XCTAssertEqual(firstImport.addedChannels, 1)
        XCTAssertEqual(firstImport.addedServers, 1)

        // Re-importing the exact same archive must deduplicate cleanly.
        let secondImport = try target.importConfigurationData(data)
        XCTAssertEqual(secondImport.addedChannels, 0)
        XCTAssertEqual(secondImport.addedServers, 0)
    }

    @MainActor
    func testInverseVideoRendersOpaquePillOverTransparentTerminalBacking() async throws {
        _ = NSApplication.shared
        let session = SSHTerminalSession(server: ServerDefinition(name: "inverse", host: "demo.invalid"),
                                         isDemo: true, presenter: AuthenticationPresenter())
        let terminal = session.terminal
        let window = NSWindow(contentRect: terminal.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.contentView = terminal
        defer { window.close() }

        terminal.feed(text: "\u{1b}[2J\u{1b}[H\u{1b}[7m        \u{1b}[0m\r\n        ")
        try await Task.sleep(for: .milliseconds(25))
        terminal.layoutSubtreeIfNeeded()

        let rep = try XCTUnwrap(terminal.bitmapImageRepForCachingDisplay(in: terminal.bounds))
        terminal.cacheDisplay(in: terminal.bounds, to: rep)

        // Row 0 col 2 (inside SGR 7 inverse video block) must be an opaque light pill, not transparent.
        let invX = Int(terminal.bounds.width * 0.03)
        let invY = Int(terminal.rowHeight * 0.5)
        let invertedColor = try XCTUnwrap(rep.colorAt(x: max(2, invX), y: max(2, invY))?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(invertedColor.alphaComponent, 0.95, "SGR 7 inverse background must be opaque")
        XCTAssertGreaterThan(invertedColor.redComponent, 0.75, "SGR 7 inverse background must swap to foreground light tone")

        // Row 2 (default un-inverted empty space) must stay transparent for HUD vibrance.
        let emptyY = Int(terminal.rowHeight * 2.5)
        let defaultColor = try XCTUnwrap(rep.colorAt(x: max(2, invX), y: emptyY)?.usingColorSpace(.sRGB))
        XCTAssertLessThan(defaultColor.alphaComponent, 0.05, "Un-inverted default background must remain transparent")
        XCTAssertEqual(terminal.appearance?.name, .darkAqua)
    }

    @MainActor
    func testContextMenuRespectsMouseReportingAndURLWhitelistBlocksUnsafeSchemes() throws {
        _ = NSApplication.shared
        let session = SSHTerminalSession(server: ServerDefinition(name: "menu", host: "demo.invalid"),
                                         isDemo: true, presenter: AuthenticationPresenter())
        let terminal = session.terminal
        let rightClick = try XCTUnwrap(NSEvent.mouseEvent(
            with: .rightMouseDown, location: NSPoint(x: 40, y: 40), modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))

        let menu = try XCTUnwrap(terminal.menu(for: rightClick))
        let titles = menu.items.map(\.title)
        XCTAssertTrue(titles.contains("复制"))
        XCTAssertTrue(titles.contains("粘贴…"))
        XCTAssertTrue(titles.contains("查找输出…"))
        XCTAssertTrue(titles.contains("清屏"))
        XCTAssertTrue(titles.contains("将 Option 作为 Meta 键"))

        // Enable mouse tracking (CSI ? 1000 h): plain right-click goes to TUI, Option+right-click opens menu.
        terminal.feed(text: "\u{1b}[?1000h")
        XCTAssertNil(terminal.menu(for: rightClick))
        let optionRightClick = try XCTUnwrap(NSEvent.mouseEvent(
            with: .rightMouseDown, location: NSPoint(x: 40, y: 40), modifierFlags: [.option],
            timestamp: 0, windowNumber: 0, context: nil, eventNumber: 2, clickCount: 1, pressure: 1))
        XCTAssertNotNil(terminal.menu(for: optionRightClick))

        XCTAssertTrue(SSHShellView.isAllowedLink("https://developer.apple.com/documentation"))
        XCTAssertTrue(SSHShellView.isAllowedLink("http://127.0.0.1:8080/metrics"))
        XCTAssertFalse(SSHShellView.isAllowedLink("file:///etc/passwd"))
        XCTAssertFalse(SSHShellView.isAllowedLink("ssh://root@10.0.0.1"))
        XCTAssertFalse(SSHShellView.isAllowedLink("sshmon://host/1234"))
        XCTAssertFalse(SSHShellView.isAllowedLink("javascript:alert(1)"))
    }

    @MainActor
    func testClearScreenErasesScrollbackAndPreservesAlternateScreenContent() {
        _ = NSApplication.shared
        let session = SSHTerminalSession(server: ServerDefinition(name: "clear", host: "demo.invalid"),
                                         isDemo: true, presenter: AuthenticationPresenter())
        let terminal = session.terminal
        terminal.feed(text: (1...140).map { "history line \($0)\r\n" }.joined())
        terminal.scroll(toPosition: 0.2)
        XCTAssertGreaterThan(terminal.scrollbackDistance, 0)

        session.clearScreen()
        XCTAssertEqual(terminal.scrollbackDistance, 0)
        XCTAssertFalse(buffer(terminal).contains("history line 1\n"))

        // Alternate screen (vim/htop/tmux) must not be locally blanked by clearScreen.
        terminal.feed(text: "\u{1b}[?1049h\u{1b}[2J\u{1b}[HTUI_SCREEN_ACTIVE")
        XCTAssertTrue(terminal.isAlternateScreen)
        session.clearScreen()
        XCTAssertTrue(buffer(terminal).contains("TUI_SCREEN_ACTIVE"))
    }

    @MainActor
    func testPinnedTerminalSurvivesAppSwitchAndDetachHandsOffExpandedSession() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let dock = MultiHostStripController(model: model)
        dock.panel.orderFrontRegardless()
        let id = model.servers[0].id
        dock.openTerminal(for: id)
        try await settle(dock.presentation)
        let shell = try XCTUnwrap(model.existingTerminalSession(for: id))
        shell.terminal.feed(text: "pinned-session-content")

        shell.isPinned = true
        dock.applicationActivated(processIdentifier: -1)
        dock.closeIfOutside()
        XCTAssertEqual(dock.session.previewID, id, "Pinned terminal must stay visible when switching apps to copy commands")
        XCTAssertTrue(dock.preview.isVisible)

        // Detaching while terminal is expanded must carry the expanded terminal into the detached panel.
        dock.session.detach(id)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertFalse(dock.preview.isVisible)
        XCTAssertTrue(model.detachedHostIDs.contains(id))
        XCTAssertTrue(shell.isPresented, "Detached panel must immediately present the handed-off terminal")
        XCTAssertNotEqual(shell.terminal.window, dock.preview)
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
    func testReturnTriggersReconnectWhenDisconnectedAndOSC7DirectoryIsSanitized() throws {
        _ = NSApplication.shared
        let session = SSHTerminalSession(server: ServerDefinition(name: "ops", host: "demo.invalid"),
                                         isDemo: true, presenter: AuthenticationPresenter())
        var reconnectCount = 0
        session.terminal.acceptsShellInput = false
        session.terminal.reconnectRequested = { reconnectCount += 1 }

        let returnKey = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
            isARepeat: false, keyCode: 36))
        session.terminal.keyDown(with: returnKey)
        XCTAssertEqual(reconnectCount, 1)

        session.hostCurrentDirectoryUpdate(source: session.terminal, directory: "file://prod-01/var/log/nginx\u{001b}[31m")
        XCTAssertEqual(session.remoteDirectory, "/var/log/nginx")

        session.terminal.bell(source: session.terminal)
        XCTAssertTrue(session.bellActive)
    }

    @MainActor
    func testAnimatedExpandPreSizesPTYWithoutMidStartupResizeOrOrphanZshPercent() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let dock = MultiHostStripController(model: model)
        defer { dock.shutdown() }
        dock.panel.orderFrontRegardless()
        let id = model.servers[0].id
        dock.session.open(id)

        // Expand terminal with animation; columns/rows must already match final geometry BEFORE animation settles.
        dock.openTerminal(for: id)
        let shell = try XCTUnwrap(model.existingTerminalSession(for: id))
        let preSettleCols = shell.columns
        let preSettleRows = shell.rows
        XCTAssertGreaterThan(preSettleCols, 60)
        XCTAssertGreaterThan(preSettleRows, 20)

        // Simulate Zsh PROMPT_SP (`%` + (cols - 1) spaces + `\r \r`) + p10k prompt arriving mid-animation!
        let promptSP = "\u{1b}[1m\u{1b}[7m%\u{1b}[27m\u{1b}[1m\u{1b}[0m"
            + String(repeating: " ", count: max(0, preSettleCols - 1))
            + "\r \r"
        shell.terminal.feed(text: promptSP + "deploy@prod ~/app \u{e0b0} ")

        try await settle(dock.presentation)
        dock.preview.contentView?.layoutSubtreeIfNeeded()
        shell.refreshDimensions()

        XCTAssertEqual(shell.columns, preSettleCols, "Columns must not jump when expand animation completes")
        XCTAssertEqual(shell.rows, preSettleRows, "Rows must not jump when expand animation completes")
        let topLine = shell.terminal.getTerminal().getLine(row: 0)?.translateToString(trimRight: true) ?? ""
        XCTAssertFalse(topLine.hasPrefix("%"), "Zsh PROMPT_SP must cleanly erase '%' without leaving an orphan '%' at row 0, got: \(topLine)")
        XCTAssertTrue(topLine.contains("deploy@prod ~/app"), "First prompt must remain intact on row 0 without duplication, got: \(topLine)")

        await model.shutdown()
    }

    @MainActor
    func testMonospaceFontCascadeExcludesProportionalNerdFontsAndRendersCLISpinnersCleanly() throws {
        _ = NSApplication.shared
        let session = SSHTerminalSession(
            server: ServerDefinition(name: "cli-render", host: "demo.invalid"),
            isDemo: true,
            presenter: AuthenticationPresenter()
        )
        XCTAssertTrue(session.terminal.clearsDefaultBackground)
        XCTAssertFalse(session.terminal.disableFullRedrawOnAnyChanges,
                       "Transparent terminal backing must composite full bounds via cached shaped glyph runs to avoid RGBA8Uint partial-tile artifacts")

        // Verify no proportional 2-cell Nerd Font families leak into options or cascade list
        let proportionalBlacklist: Set<String> = [
            "MesloLGS Nerd Font",
            "JetBrainsMono Nerd Font",
            "Hack Nerd Font",
            "FiraCode Nerd Font"
        ]
        for option in SSHTerminalAppearance.availableFontOptions() {
            XCTAssertFalse(proportionalBlacklist.contains(option.id), "Proportional Nerd Font \(option.id) must not be offered")
        }
        if let cascade = session.terminal.font.fontDescriptor.object(forKey: .cascadeList) as? [NSFontDescriptor] {
            for desc in cascade {
                if let fam = desc.object(forKey: .family) as? String {
                    XCTAssertFalse(proportionalBlacklist.contains(fam), "Proportional Nerd Font \(fam) must not enter cascade list")
                }
            }
        }

        // Verify patched Nerd Fonts (e.g. Hack Nerd Font Mono where glyph(withName:'W') == 0) compute valid cell widths
        for option in SSHTerminalAppearance.availableFontOptions() {
            session.selectFontFamily(option.id)
            XCTAssertGreaterThan(session.columns, 40, "Font \(option.id) produced invalid column count \(session.columns)")
        }
        session.selectFontFamily(SSHTerminalAppearance.autoFontID)

        // Simulate interactive CLI multi-line box + variation-selector spinner rewrites + synchronized output (?2026h/?2026l)
        let window = NSWindow(
            contentRect: NSRect(x: 80, y: 80, width: 680, height: 360),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = session.terminal
        session.terminal.frame = NSRect(x: 0, y: 0, width: 680, height: 360)
        session.terminal.feed(text: "\u{1b}[2J\u{1b}[H")
        session.terminal.feed(text: "╭─── CLI Agent ───╮\r\n")
        session.terminal.feed(text: "│ ✳️ 正在执行任务 │\r\n")
        session.terminal.feed(text: "╰─────────────────╯\r\n")
        window.displayIfNeeded()

        session.terminal.feed(text: "\u{1b}[?2026h\u{1b}[2A\r\u{1b}[2K│ ✔️ 任务已完成   │\r\n\u{1b}[1B\u{1b}[?2026l")
        window.displayIfNeeded()

        let row0 = session.terminal.getTerminal().getLine(row: 0)?.translateToString(trimRight: true, skipNullCellsFollowingWide: true) ?? ""
        let row1 = session.terminal.getTerminal().getLine(row: 1)?.translateToString(trimRight: true, skipNullCellsFollowingWide: true) ?? ""
        let row2 = session.terminal.getTerminal().getLine(row: 2)?.translateToString(trimRight: true, skipNullCellsFollowingWide: true) ?? ""
        XCTAssertEqual(row0, "╭─── CLI Agent ───╮")
        XCTAssertTrue(row1.contains("任务已完成") && !row1.contains("正在执行"), "Row 1 must cleanly overwrite spinner frame without duplicate text: \(row1)")
        XCTAssertEqual(row2, "╰─────────────────╯")
    }

    @MainActor
    func testChineseInputMethodMarkedTextAndWideCharacterCursorAlignmentInAICLI() async throws {
        _ = NSApplication.shared
        let session = SSHTerminalSession(
            server: ServerDefinition(name: "chinese-ime", host: "demo.invalid"),
            isDemo: true,
            presenter: AuthenticationPresenter()
        )
        let termView = session.terminal
        termView.frame = NSRect(x: 0, y: 0, width: 680, height: 320)

        // Simulate AI CLI input line with 8 Chinese characters (16 columns) + inverse-video visual cursor at col 18
        let window = NSWindow(
            contentRect: NSRect(x: 60, y: 60, width: 680, height: 320),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let hostView = NSView(frame: NSRect(x: 0, y: 0, width: 680, height: 320))
        hostView.wantsLayer = true
        hostView.layer?.backgroundColor = NSColor.black.cgColor
        window.contentView = hostView
        hostView.addSubview(termView)

        termView.feed(text: "\u{1b}[2J\u{1b}[H> 你好世界测试输入\u{1b}[7m \u{1b}[27m")
        try await Task.sleep(for: .milliseconds(25))
        window.displayIfNeeded()
        let rep = try XCTUnwrap(hostView.bitmapImageRepForCachingDisplay(in: hostView.bounds))
        hostView.cacheDisplay(in: hostView.bounds, to: rep)

        // Verify that the 8th Chinese character (columns 16..<18) actually renders ink immediately
        // before the visual cursor at column 18 (no cumulative 3pt/char gap before cursor).
        let cols = CGFloat(termView.getTerminal().cols)
        let approxCellWidth = floor(termView.bounds.width / max(1, cols))
        let lastChineseMinX = Int(16 * approxCellWidth)
        let cursorStartX = Int(18 * approxCellWidth)
        var foundInkRightBeforeCursor = false
        for x in max(0, lastChineseMinX)..<min(Int(hostView.bounds.width), cursorStartX) {
            for y in 2..<20 {
                if let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                   (c.redComponent + c.greenComponent + c.blueComponent) > 0.4 {
                    foundInkRightBeforeCursor = true
                    break
                }
            }
            if foundInkRightBeforeCursor { break }
        }
        XCTAssertTrue(foundInkRightBeforeCursor,
                      "Last Chinese character must render in columns 16..<18 directly adjacent to visual cursor at column 18 without leading gap")

        // Verify NSTextInputClient marked text lifecycle & Kitty keyboard safety during Chinese IME composition
        termView.acceptsShellInput = true
        termView.feed(text: "\u{1b}[>1u") // Enable Kitty keyboard enhancement mode (like Claude Code / Codex)
        XCTAssertFalse(termView.hasMarkedText())

        termView.setMarkedText("ni hao", selectedRange: NSRange(location: 6, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(termView.hasMarkedText())
        XCTAssertEqual(termView.markedRange(), NSRange(location: 0, length: 6))

        termView.unmarkText()
        XCTAssertFalse(termView.hasMarkedText())
        XCTAssertEqual(termView.markedRange().location, NSNotFound)

        // Committing NSAttributedString via insertText must clear marked state
        termView.setMarkedText(NSAttributedString(string: "zhong wen"), selectedRange: NSRange(location: 9, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(termView.hasMarkedText())
        termView.insertText(NSAttributedString(string: "中文"), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertFalse(termView.hasMarkedText())
    }

    @MainActor
    func testMultiTabSameServerCrossServerMonitorSyncAndMonitorCollapse() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let dock = MultiHostStripController(model: model)
        defer { dock.shutdown() }
        dock.panel.orderFrontRegardless()
        let hostA = model.servers[0].id
        let hostB = model.servers[1].id

        // 1. Open initial terminal on host A
        dock.openTerminal(for: hostA)
        try await settle(dock.presentation)
        let tabA1 = try XCTUnwrap(dock.presentation.terminal)
        tabA1.terminal.feed(text: "\r\nTAB_A1_OUTPUT\r\n")
        XCTAssertEqual(dock.presentation.openTabs.count, 1)
        XCTAssertEqual(tabA1.tabServerTitle, model.servers[0].displayName)
        XCTAssertTrue(dock.presentation.hostState === model.states[hostA])
        let initialHostingView = dock.preview.contentView?.subviews.last

        // 2. Open second terminal tab on the SAME server (Icon 1) -> no serial numbers, differentiated by execution content & status
        dock.session.addSameServerTerminalTab()
        try await settle(dock.presentation)
        let tabA2 = try XCTUnwrap(dock.presentation.terminal)
        XCTAssertFalse(tabA2 === tabA1, "Adding a same-server tab must create an independent terminal session")
        XCTAssertEqual(tabA2.server.id, hostA)
        XCTAssertEqual(dock.presentation.openTabs.count, 2)
        XCTAssertEqual(tabA1.tabServerTitle, model.servers[0].displayName, "Tab title must show clean server name without serial suffix")
        XCTAssertEqual(tabA2.tabServerTitle, model.servers[0].displayName, "Second tab on same server must also omit serial suffix")
        tabA2.showPreview()
        XCTAssertNil(tabA2.tabInlineContext, "Idle at ~ must keep iTerm2-style single-line tab clean with no filler text")
        tabA2.recordSubmittedCommandLine("deploy@production-01:~/app$ docker logs -f api-server")
        XCTAssertEqual(tabA2.tabActivityState, .runningCommand)
        XCTAssertEqual(tabA2.tabActivitySubtitle, "docker logs -f api-server")
        XCTAssertEqual(tabA2.tabInlineContext, "docker logs -f api-server")
        // Verify password prompts are never captured into tab subtitle
        tabA1.recordSubmittedCommandLine("[sudo] password for deploy: supersecret")
        XCTAssertEqual(tabA1.activeCommand, "")
        // Verify OSC 7 directory update clears completed foreground command back to idle directory state
        tabA2.hostCurrentDirectoryUpdate(source: tabA2.terminal, directory: "file://production-01/home/deploy/workspace")
        XCTAssertEqual(tabA2.tabActivityState, .idlePrompt)
        XCTAssertTrue(tabA2.tabActivitySubtitle.contains("workspace"), "Expected directory in idle subtitle, got: \(tabA2.tabActivitySubtitle)")
        XCTAssertEqual(tabA2.tabInlineContext, "~/workspace")
        // Verify TUI alternate screen + OSC title detection
        tabA2.terminal.feed(text: "\u{1b}[?1049h")
        tabA2.setTerminalTitle(source: tabA2.terminal, title: "deploy@production-01: vim /etc/nginx/nginx.conf")
        XCTAssertEqual(tabA2.tabActivityState, .interactiveTUI)
        XCTAssertEqual(tabA2.tabActivitySubtitle, "vim /etc/nginx/nginx.conf")
        tabA2.terminal.feed(text: "\u{1b}[?1049l")
        tabA2.setTerminalTitle(source: tabA2.terminal, title: "deploy@production-01: ~/workspace")
        XCTAssertEqual(tabA2.tabActivityState, .idlePrompt)

        tabA2.terminal.feed(text: "\r\nTAB_A2_OUTPUT\r\n")
        XCTAssertFalse(buffer(tabA1.terminal).contains("TAB_A2_OUTPUT"))
        XCTAssertTrue(buffer(tabA2.terminal).contains("TAB_A2_OUTPUT"))

        // 3. Open another server's terminal tab in the same workspace (Icon 2) -> left monitor syncs to host B
        dock.session.openServerTerminalTab(hostB)
        try await settle(dock.presentation)
        let tabB1 = try XCTUnwrap(dock.presentation.terminal)
        XCTAssertEqual(tabB1.server.id, hostB)
        XCTAssertEqual(dock.presentation.openTabs.count, 3)
        XCTAssertEqual(dock.session.previewID, hostB)
        XCTAssertTrue(dock.presentation.hostState === model.states[hostB],
                      "Opening/selecting host B's terminal tab must sync left monitor state to host B")
        XCTAssertTrue(dock.preview.contentView?.subviews.last === initialHostingView,
                      "Cross-server tab switch must update workspace in-place without recreating NSHostingView")
        tabB1.showPreview()
        tabB1.terminal.feed(text: "\r\nTAB_B1_OUTPUT\r\n")

        // 4. Switch back to tabA1 -> left monitor syncs back to host A
        dock.session.selectTerminalTab(tabA1.id)
        try await settle(dock.presentation)
        XCTAssertTrue(dock.presentation.terminal === tabA1)
        XCTAssertEqual(dock.session.previewID, hostA)
        XCTAssertTrue(dock.presentation.hostState === model.states[hostA],
                      "Selecting tabA1 must restore host A's monitor state on the left")
        XCTAssertTrue(buffer(tabA1.terminal).contains("TAB_A1_OUTPUT"))

        // 5. Collapse left monitor column -> outer window width stays fixed while terminal widens
        let outerWidthBeforeCollapse = dock.preview.frame.width
        let colsWithMonitor = tabA1.columns
        XCTAssertEqual(dock.presentation.monitorWidth, 240, accuracy: 0.5)
        XCTAssertFalse(dock.presentation.monitorCollapsed)

        dock.session.toggleMonitorCollapsed()
        try await settle(dock.presentation)
        dock.preview.contentView?.layoutSubtreeIfNeeded()
        tabA1.refreshDimensions()
        XCTAssertTrue(dock.presentation.monitorCollapsed)
        XCTAssertEqual(dock.presentation.monitorWidth, 0, accuracy: 0.5)
        XCTAssertEqual(dock.preview.frame.width, outerWidthBeforeCollapse, accuracy: 1,
                       "Pushing terminal leftward to hide monitor must preserve outer window width")
        XCTAssertGreaterThan(tabA1.columns, colsWithMonitor + 15,
                             "Hiding the 240pt monitor column must hand extra columns to the PTY")

        // Toggle again restores 240pt monitor column
        dock.session.toggleMonitorCollapsed()
        try await settle(dock.presentation)
        XCTAssertFalse(dock.presentation.monitorCollapsed)
        XCTAssertEqual(dock.presentation.monitorWidth, 240, accuracy: 0.5)

        // 6. Closing a tab via its 'x' disconnects & removes that tab, while collapsing the pane preserves active sessions
        dock.session.closeTerminalTab(tabB1.id)
        try await settle(dock.presentation)
        XCTAssertEqual(dock.presentation.openTabs.count, 2)
        XCTAssertEqual(model.sessions(for: hostB).count, 0,
                       "Closing a tab chip via its x button must disconnect and remove that session")

        dock.session.closeTerminalPane()
        try await settle(dock.presentation)
        XCTAssertFalse(dock.session.terminalExpanded)
        XCTAssertEqual(model.sessions(for: hostA).count, 2,
                       "Collapsing SSH terminal pane via top-right stow icon must preserve all started sessions in background")
        XCTAssertTrue(buffer(tabA1.terminal).contains("TAB_A1_OUTPUT"))
        XCTAssertTrue(buffer(tabA2.terminal).contains("TAB_A2_OUTPUT"))

        await model.shutdown()
    }

    @MainActor
    func testAICLISynchronizedOutputScrollbackClearAndTitleSpinnerStayStable() async throws {
        _ = NSApplication.shared
        let session = SSHTerminalSession(
            server: ServerDefinition(name: "ai-cli-host", host: "demo.invalid"),
            isDemo: true,
            presenter: AuthenticationPresenter()
        )
        session.terminal.frame = NSRect(x: 0, y: 0, width: 760, height: 420)
        session.refreshDimensions()

        // 1. Seed initial multi-line AI CLI screen
        session.terminal.feed(text: "\u{1b}[2J\u{1b}[HHeader Line\r\nResponse Line 1\r\nResponse Line 2\r\n> ")
        let term = session.terminal.getTerminal()

        // Split DEC 2026 synchronized rewrite across two chunks:
        // Chunk 1 begins sync (`?2026h`) and erases the entire screen — must NOT leak blank display state!
        session.terminal.feed(text: "\u{1b}[?2026h\u{1b}[H\u{1b}[2J")
        XCTAssertTrue(term.isSynchronizedOutputActive, "DEC 2026 synchronized mode must stay active across split chunks")

        // Chunk 2 writes the new frame and closes `?2026l`
        session.terminal.feed(text: "Header Line\r\nUpdated Token Stream\r\n> \r\n──────────\r\n? for shortcuts\u{1b}[3;3H\u{1b}[?2026l")
        XCTAssertFalse(term.isSynchronizedOutputActive)
        let row1 = term.getLine(row: 1)?.translateToString(trimRight: true) ?? ""
        XCTAssertEqual(row1, "Updated Token Stream")

        // 2. AI CLI `> ` prompt with footer rows below must NOT be mistaken for an idle shell prompt
        XCTAssertFalse(session.looksLikeIdlePromptBeforeCursor(),
                       "AI CLI input box `> ` with footer/status lines below cursor must not trigger idle-prompt reset")

        // 3. AI CLI Braille / star OSC title spinners must normalize without mutating activeCommand every tick
        session.setTerminalTitle(source: session.terminal, title: "⠋ Claude Code")
        XCTAssertEqual(session.activeCommand, "Claude Code")
        session.setTerminalTitle(source: session.terminal, title: "⠙ Claude Code")
        XCTAssertEqual(session.activeCommand, "Claude Code")
        session.setTerminalTitle(source: session.terminal, title: "✳ Working on task")
        XCTAssertEqual(session.activeCommand, "Working on task")

        // 4. `\e[3J` (Erase Scrollback, sent frequently by Claude Code / Gemini CLI) after scrolling up
        // must reset `userScrolling` so subsequent streaming lines follow the bottom instead of sticking at row 0.
        for idx in 0..<80 {
            session.terminal.feed(text: "scroll-line-\(idx)\r\n")
        }
        session.terminal.scrollUp(lines: 5)
        XCTAssertGreaterThan(session.terminal.scrollbackDistance, 0)

        session.terminal.feed(text: "\u{1b}[2J\u{1b}[3J\u{1b}[H")
        XCTAssertEqual(session.terminal.scrollbackDistance, 0, "CSI 3J must clear scrollback offset cleanly")

        for idx in 0..<60 {
            session.terminal.feed(text: "post-clear-\(idx)\r\n")
        }
        XCTAssertEqual(session.terminal.scrollbackDistance, 0,
                       "After CSI 3J clears scrollback, new AI CLI output must auto-follow latest lines instead of freezing viewport at top")
    }

    @MainActor
    func testTerminalProtocolCPRClampingXTVersionAndCaretSubviewStability() async throws {
        _ = NSApplication.shared
        let session = SSHTerminalSession(
            server: ServerDefinition(name: "protocol-invariants", host: "demo.invalid"),
            isDemo: true,
            presenter: AuthenticationPresenter()
        )
        let window = NSWindow(
            contentRect: NSRect(x: 60, y: 60, width: 720, height: 360),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = session.terminal
        defer { window.close() }

        session.terminal.frame = NSRect(x: 0, y: 0, width: 720, height: 360)
        session.refreshDimensions()
        let cols = session.columns
        XCTAssertGreaterThan(cols, 40)
        XCTAssertTrue(session.terminal.clearsDefaultBackground)
        XCTAssertFalse(session.terminal.disableFullRedrawOnAnyChanges)

        let spy = TerminalOutputSpy(forwardTo: session.terminal.terminalDelegate)
        session.terminal.terminalDelegate = spy
        defer { session.terminal.terminalDelegate = spy.forwardTo }

        let term = session.terminal.getTerminal()

        // 1. Drawing full-width `cols` characters leaves buffer.x == cols (pending wrap);
        // CSI 6 n (CPR) must clamp reported column to `cols` and NEVER report `cols + 1`.
        spy.sentPayloads.removeAll()
        session.terminal.feed(text: "\u{1b}[2J\u{1b}[H" + String(repeating: "─", count: cols) + "\u{1b}[6n")
        XCTAssertEqual(term.buffer.x, cols, "Full-width row must place internal cursor in pending-wrap state (buffer.x == cols)")
        let row1CPR = spy.sentPayloads.joined()
        XCTAssertEqual(row1CPR, "\u{1b}[1;\(cols)R",
                       "CSI 6n after full-width line must clamp column to \(cols), never \(cols + 1)")
        XCTAssertFalse(row1CPR.contains(";\(cols + 1)R"))

        spy.sentPayloads.removeAll()
        session.terminal.feed(text: "\u{1b}[4;1H" + String(repeating: "─", count: cols) + "\u{1b}[6n")
        XCTAssertEqual(spy.sentPayloads.joined(), "\u{1b}[4;\(cols)R")

        // 2. XTVERSION (`CSI > 0 q`) must respond with `DCS > | SwiftTerm(1.0) ST`.
        spy.sentPayloads.removeAll()
        session.terminal.feed(text: "\u{1b}[>0q")
        let xtVersionReply = spy.sentPayloads.joined()
        XCTAssertTrue(xtVersionReply.hasPrefix("\u{1b}P>|SwiftTerm"),
                      "XTVERSION query must return DCS > | SwiftTerm response, got: \(xtVersionReply.debugDescription)")
        XCTAssertEqual(xtVersionReply, "\u{1b}P>|SwiftTerm(1.0)\u{1b}\\")

        // 3. `\e[?25l` and `\e[?25h` must toggle cursor visibility without detaching caretView from subviews.
        session.terminal.feed(text: "\u{1b}[?25h")
        try await Task.sleep(for: .milliseconds(25))
        window.displayIfNeeded()
        let caretView = try XCTUnwrap(
            session.terminal.subviews.first { String(describing: type(of: $0)).contains("Caret") },
            "CaretView must remain mounted inside session.terminal.subviews"
        )
        let subviewCountBefore = session.terminal.subviews.count
        XCTAssertFalse(term.displayCursorHidden)
        XCTAssertFalse(caretView.isHidden)
        XCTAssertTrue(caretView.superview === session.terminal)

        session.terminal.feed(text: "\u{1b}[?25l")
        try await Task.sleep(for: .milliseconds(25))
        window.displayIfNeeded()
        XCTAssertTrue(term.displayCursorHidden)
        XCTAssertTrue(caretView.isHidden)
        XCTAssertTrue(caretView.superview === session.terminal,
                      "CSI ?25l must never detach caretView via removeFromSuperview()")
        XCTAssertTrue(session.terminal.subviews.contains { $0 === caretView })
        XCTAssertEqual(session.terminal.subviews.count, subviewCountBefore)

        session.terminal.feed(text: "\u{1b}[?25h")
        try await Task.sleep(for: .milliseconds(25))
        window.displayIfNeeded()
        XCTAssertFalse(term.displayCursorHidden)
        XCTAssertFalse(caretView.isHidden)
        XCTAssertTrue(caretView.superview === session.terminal,
                      "CSI ?25h must keep existing caretView mounted without subview churn")
        XCTAssertTrue(session.terminal.subviews.contains { $0 === caretView })
        XCTAssertEqual(session.terminal.subviews.count, subviewCountBefore)

        // Mid-frame `?25l` inside `?2026h` must keep `displayCursorHidden == false` until `?2026l` commits.
        session.terminal.feed(text: "\u{1b}[?2026h\u{1b}[?25l\u{1b}[HFrame")
        XCTAssertTrue(term.isSynchronizedOutputActive)
        XCTAssertFalse(term.displayCursorHidden, "Synchronized output must freeze displayCursorHidden until ?2026l")
        session.terminal.feed(text: "\u{1b}[?25h\u{1b}[?2026l")
        XCTAssertFalse(term.isSynchronizedOutputActive)
        XCTAssertFalse(term.displayCursorHidden)

        for _ in 0..<20 {
            session.terminal.feed(text: "\u{1b}[?2026h\u{1b}[?25l\u{1b}[HFrame\u{1b}[?25h\u{1b}[?2026l")
        }
        try await Task.sleep(for: .milliseconds(25))
        window.displayIfNeeded()
        XCTAssertFalse(term.displayCursorHidden)
        XCTAssertFalse(caretView.isHidden)
        XCTAssertTrue(caretView.superview === session.terminal)
        XCTAssertEqual(session.terminal.subviews.count, subviewCountBefore)
    }

    @MainActor
    func testSynchronizedOutputScrollbackHistoryIntegrityAndNormalScreenMouseModeTrackpadScroll() throws {
        _ = NSApplication.shared
        let session = SSHTerminalSession(
            server: ServerDefinition(name: "scrollback-integrity", host: "demo.invalid"),
            isDemo: true,
            presenter: AuthenticationPresenter()
        )
        let window = NSWindow(
            contentRect: NSRect(x: 60, y: 60, width: 760, height: 420),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = session.terminal
        defer { window.close() }

        session.terminal.frame = NSRect(x: 0, y: 0, width: 760, height: 420)
        session.refreshDimensions()

        let spy = TerminalOutputSpy(forwardTo: session.terminal.terminalDelegate)
        session.terminal.terminalDelegate = spy
        defer { session.terminal.terminalDelegate = spy.forwardTo }

        // 1. Seed 200 numbered lines (`History-Row-0` .. `History-Row-199`) into normal scrollback.
        session.terminal.feed(text: "\u{1b}[3J\u{1b}[2J\u{1b}[H")
        for idx in 0..<200 {
            session.terminal.feed(text: "History-Row-\(idx)\r\n")
        }
        XCTAssertEqual(session.terminal.scrollbackDistance, 0)

        // 2. Enter `?2026h` synchronized output and erase/rewrite the active viewport.
        let term = session.terminal.getTerminal()
        session.terminal.feed(text: "\u{1b}[?2026h\u{1b}[H\u{1b}[2JRewritten-Viewport-0\r\nRewritten-Viewport-1")
        XCTAssertTrue(term.isSynchronizedOutputActive)

        // 3. Scroll deep into history (`pageUp()` + `scrollUp(lines: 120)`, > 50 lines) WHILE `?2026h` is active.
        session.terminal.pageUp()
        session.terminal.scrollUp(lines: 120)
        XCTAssertGreaterThan(session.terminal.scrollbackDistance, 120)
        let yDispDuringSync = term.getTopVisibleRow()
        let expectedTopHistoryLine = "History-Row-\(yDispDuringSync)"

        // Verify `displayBuffer` at `yDisp` contains the exact intact `"History-Row-..."` text (never blank `makeEmpty` rows).
        XCTAssertEqual(
            try topVisibleDisplayBufferLine(session.terminal, in: window),
            expectedTopHistoryLine,
            "Scrolling > 120 lines during ?2026h must expose intact History-Row at yDisp in displayBuffer"
        )

        // Verify full `displayBuffer` scrollback (`0..<lines.count`) has zero blank holes during `?2026h`.
        session.terminal.selectAll()
        let fullDisplayTextDuringSync = session.terminal.getSelection() ?? ""
        session.terminal.selectNone()
        for sampleIdx in [0, 1, 15, 45, 90, yDispDuringSync, 160, 199] {
            XCTAssertTrue(
                fullDisplayTextDuringSync.contains("History-Row-\(sampleIdx)"),
                "displayBuffer snapshot during ?2026h must preserve History-Row-\(sampleIdx) without nil/blank holes"
            )
        }

        // Verify scrolling all the way to row 0 while `?2026h` is active also reads `"History-Row-0"`, then restore `yDispDuringSync`.
        session.terminal.scrollTo(row: 0)
        XCTAssertEqual(try topVisibleDisplayBufferLine(session.terminal, in: window), "History-Row-0")
        session.terminal.scrollTo(row: yDispDuringSync)

        // Verify actual CoreGraphics drawing of row 0 during `?2026h` produces visible glyph pixels (no blank/garbled frame).
        session.terminal.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(session.terminal.bitmapImageRepForCachingDisplay(in: session.terminal.bounds))
        session.terminal.cacheDisplay(in: session.terminal.bounds, to: rep)
        var renderedInkOnTopHistoryRow = false
        let scanMaxX = min(160, Int(session.terminal.bounds.width))
        let scanMaxY = max(3, Int(session.terminal.rowHeight))
        for x in 2..<scanMaxX {
            for y in 1..<scanMaxY {
                if let pixel = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                   pixel.alphaComponent > 0.25 {
                    renderedInkOnTopHistoryRow = true
                    break
                }
            }
            if renderedInkOnTopHistoryRow { break }
        }
        XCTAssertTrue(renderedInkOnTopHistoryRow, "Top scrolled history row must render visible glyph ink during ?2026h")

        // 4. Close `?2026l` and verify `yDisp` and `displayBuffer` history rows remain intact.
        session.terminal.feed(text: "\r\nRewritten-Viewport-2\u{1b}[?2026l")
        XCTAssertFalse(term.isSynchronizedOutputActive)
        XCTAssertEqual(term.getTopVisibleRow(), yDispDuringSync)
        XCTAssertEqual(
            try topVisibleDisplayBufferLine(session.terminal, in: window),
            expectedTopHistoryLine,
            "History row at yDisp must remain intact after ?2026l finishes"
        )
        let postSyncTopLine = term.getLine(row: 0)?.translateToString(trimRight: true) ?? ""
        XCTAssertEqual(postSyncTopLine, expectedTopHistoryLine)

        session.terminal.scrollTo(row: 0)
        XCTAssertEqual(try topVisibleDisplayBufferLine(session.terminal, in: window), "History-Row-0")

        // Return to latest and verify rewritten active screen is intact.
        session.returnToLatest()
        XCTAssertEqual(session.terminal.scrollbackDistance, 0)
        let latestRow0 = term.getLine(row: 0)?.translateToString(trimRight: true) ?? ""
        XCTAssertEqual(latestRow0, "Rewritten-Viewport-0")

        // 5. Verify normal-screen trackpad scrollback works even when `mouseMode` was left enabled!
        session.terminal.feed(text: "\u{1b}[?1000h\u{1b}[?1006h")
        XCTAssertFalse(session.terminal.isAlternateScreen)
        XCTAssertNotEqual(term.mouseMode, .off)
        spy.sentPayloads.removeAll()

        let cgScroll = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 1,
            wheel1: 180,
            wheel2: 0,
            wheel3: 0
        ))
        let trackpadWheelEvent = try XCTUnwrap(NSEvent(cgEvent: cgScroll))
        session.terminal.scrollWheel(with: trackpadWheelEvent)

        XCTAssertGreaterThan(
            session.terminal.scrollbackDistance,
            0,
            "Normal-screen trackpad scrollWheel must scroll local scrollback history even when mouseMode was left enabled"
        )
        XCTAssertTrue(
            spy.sentPayloads.isEmpty,
            "Normal-screen trackpad scrollback must not emit mouse-wheel escape sequences when !isAlternateScreen"
        )
    }

    @MainActor
    func testAICLIOrthogonalActivityStateMachineUnreadCompletionAndSilentBatchCommands() async throws {
        _ = NSApplication.shared
        let session = SSHTerminalSession(
            server: ServerDefinition(name: "ai-state-machine", host: "demo.invalid"),
            isDemo: true,
            presenter: AuthenticationPresenter()
        )
        XCTAssertEqual(session.tabActivityState, .unstarted)
        XCTAssertFalse(session.hasCompletedUnreadTask)

        session.isPresented = true
        session.showPreview()
        XCTAssertEqual(session.tabActivityState, .idlePrompt)
        XCTAssertEqual(session.activeCommand, "")
        XCTAssertFalse(session.hasCompletedUnreadTask)

        // 1. Launching `claude` (`✳ Claude Code` / `\u{2733}`) -> `.interactiveIdle` (NOT `.runningCommand`!)
        session.recordSubmittedCommandLine("deploy@ai-state-machine:~$ claude")
        XCTAssertEqual(session.tabActivityState, .interactiveIdle,
                       "Submitting interactive `claude` REPL must enter .interactiveIdle rather than batch .runningCommand")
        session.terminal.feed(text: "\u{1b}[>1u\u{1b}[?25l\u{1b}]0;\u{2733} Claude Code\u{07}")
        XCTAssertEqual(session.tabActivityState, .interactiveIdle,
                       "Idle Claude Code waiting for user prompt must be .interactiveIdle, never .runningCommand")
        XCTAssertEqual(session.activeCommand, "Claude Code")
        XCTAssertFalse(session.hasCompletedUnreadTask)

        // 2. Active AI turn (`◐ Refactor terminal` / `◑ Refactor terminal`) -> `.runningCommand`
        session.terminal.feed(text: "\u{1b}]0;◐ Refactor terminal\u{07}")
        XCTAssertEqual(session.tabActivityState, .runningCommand)
        XCTAssertEqual(session.activeCommand, "Refactor terminal")

        session.terminal.feed(text: "\u{1b}]0;◑ Refactor terminal\u{07}")
        XCTAssertEqual(session.tabActivityState, .runningCommand)
        XCTAssertEqual(session.activeCommand, "Refactor terminal")

        // 3. Turn completion (`✳ Refactor terminal`) on background tab (`isPresented = false`)
        // -> `.interactiveIdle` + `hasCompletedUnreadTask == true` -> `markRead()` clears `hasCompletedUnreadTask == false`.
        session.isPresented = false
        session.terminal.feed(text: "\u{1b}]0;✳ Refactor terminal\u{07}")
        XCTAssertEqual(session.tabActivityState, .interactiveIdle)
        XCTAssertEqual(session.activeCommand, "Refactor terminal")
        XCTAssertTrue(session.hasCompletedUnreadTask,
                      "Completing an active AI turn on an unpresented background tab must set hasCompletedUnreadTask")

        session.markRead()
        XCTAssertFalse(session.hasCompletedUnreadTask, "markRead() must clear hasCompletedUnreadTask")
        XCTAssertEqual(session.tabActivityState, .interactiveIdle)

        // Verify direct `setTerminalTitle` transition `"◐ Fix auth bug"` -> `"✳ Fix auth bug"` on background tab as well.
        session.setTerminalTitle(source: session.terminal, title: "◐ Fix auth bug")
        XCTAssertEqual(session.tabActivityState, .runningCommand)
        XCTAssertEqual(session.activeCommand, "Fix auth bug")
        session.setTerminalTitle(source: session.terminal, title: "◑ Fix auth bug")
        XCTAssertEqual(session.tabActivityState, .runningCommand)
        XCTAssertEqual(session.activeCommand, "Fix auth bug")
        session.setTerminalTitle(source: session.terminal, title: "✳ Fix auth bug")
        XCTAssertEqual(session.tabActivityState, .interactiveIdle)
        XCTAssertEqual(session.activeCommand, "Fix auth bug")
        XCTAssertTrue(session.hasCompletedUnreadTask)
        session.markRead()
        XCTAssertFalse(session.hasCompletedUnreadTask)

        // 4. Claude Code `/exit` (`\u{1b}[<u\u{1b}[?25h\u{1b}]0;\u{07}`) -> resets `activeCommand == ""` and `.idlePrompt`.
        session.isPresented = true
        session.terminal.feed(text: "\u{1b}[<u\u{1b}[?25h\u{1b}]0;\u{07}")
        XCTAssertEqual(session.activeCommand, "", "Exiting Claude Code with empty OSC 0 title when TUI modes are off must clear activeCommand")
        XCTAssertEqual(session.tabActivityState, .idlePrompt)

        // 5. Gemini CLI (`◇ Ready (sshmon)` vs `✦ Thinking`) -> `.interactiveIdle` vs `.runningCommand`.
        session.setTerminalTitle(source: session.terminal, title: "◇ Ready (sshmon)")
        XCTAssertEqual(session.tabActivityState, .interactiveIdle)

        session.setTerminalTitle(source: session.terminal, title: "✦ Thinking")
        XCTAssertEqual(session.tabActivityState, .runningCommand)

        session.isPresented = false
        session.setTerminalTitle(source: session.terminal, title: "◇ Ready (sshmon)")
        XCTAssertEqual(session.tabActivityState, .interactiveIdle)
        XCTAssertTrue(session.hasCompletedUnreadTask)
        session.markRead()
        XCTAssertFalse(session.hasCompletedUnreadTask)

        session.isPresented = true
        session.terminal.feed(text: "\u{1b}]0;\u{07}")
        XCTAssertEqual(session.activeCommand, "")
        XCTAssertEqual(session.tabActivityState, .idlePrompt)

        // 6. Silent shell batch command (`sleep 10`) -> stays `.runningCommand` until shell prompt / OSC 7 returns.
        session.recordSubmittedCommandLine("deploy@prod:~$ sleep 10")
        session.terminal.dataReceived(slice: Array("sleep 10\r\n".utf8)[...])
        XCTAssertEqual(session.tabActivityState, .runningCommand)
        XCTAssertEqual(session.activeCommand, "sleep 10")

        try await Task.sleep(for: .milliseconds(1_300))
        XCTAssertEqual(
            session.tabActivityState,
            .runningCommand,
            "Silent shell batch command (sleep 10) must stay .runningCommand even after output quiet window elapses"
        )
        XCTAssertEqual(session.activeCommand, "sleep 10")

        session.hostCurrentDirectoryUpdate(source: session.terminal, directory: "file://prod/home/deploy")
        XCTAssertEqual(session.activeCommand, "")
        XCTAssertEqual(session.tabActivityState, .idlePrompt)
    }

    @MainActor
    func testShiftKeyCombinationsAcrossKittyModifyOtherKeysStandardVTAndFocusRing() throws {
        _ = NSApplication.shared
        let session = SSHTerminalSession(
            server: ServerDefinition(name: "shift-keys", host: "demo.invalid"),
            isDemo: true,
            presenter: AuthenticationPresenter()
        )
        session.showPreview()
        let shell = session.terminal
        shell.acceptsShellInput = true

        let panel = FloatingMonitorPanel(
            contentRect: NSRect(x: 80, y: 80, width: 720, height: 360),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.autorecalculatesKeyViewLoop = false
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 720, height: 360))
        shell.frame = NSRect(x: 0, y: 0, width: 680, height: 320)
        let focusNeighbor = NSButton(frame: NSRect(x: 684, y: 8, width: 32, height: 24))
        container.addSubview(shell)
        container.addSubview(focusNeighbor)
        shell.nextKeyView = focusNeighbor
        focusNeighbor.nextKeyView = shell
        panel.contentView = container
        defer { panel.close() }

        XCTAssertTrue(panel.makeFirstResponder(shell))
        XCTAssertTrue(panel.firstResponder === shell)

        let spy = TerminalOutputSpy(forwardTo: shell.terminalDelegate)
        shell.terminalDelegate = spy
        defer { shell.terminalDelegate = spy.forwardTo }

        func makeKeyDown(
            characters: String,
            charactersIgnoringModifiers: String? = nil,
            keyCode: UInt16,
            flags: NSEvent.ModifierFlags
        ) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown,
                location: NSPoint(x: 20, y: 20),
                modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber,
                context: nil,
                characters: characters,
                charactersIgnoringModifiers: charactersIgnoringModifiers ?? characters,
                isARepeat: false,
                keyCode: keyCode
            ))
        }

        let term = shell.getTerminal()

        // 1. Standard VT mode (`keyboardEnhancementFlags.isEmpty`, `modifyOtherKeys == 0`)
        XCTAssertTrue(term.keyboardEnhancementFlags.isEmpty)
        XCTAssertEqual(term.modifyOtherKeys, 0)

        let standardShiftSpecs: [(label: String, scalar: String, keyCode: UInt16, flags: NSEvent.ModifierFlags, expected: String)] = [
            ("Shift+Up", "\u{F700}", 126, [.shift, .numericPad, .function], "\u{1b}[1;2A"),
            ("Shift+Down", "\u{F701}", 125, [.shift, .numericPad, .function], "\u{1b}[1;2B"),
            ("Shift+Right", "\u{F703}", 124, [.shift, .numericPad, .function], "\u{1b}[1;2C"),
            ("Shift+Left", "\u{F702}", 123, [.shift, .numericPad, .function], "\u{1b}[1;2D"),
            ("Shift+Home", "\u{F729}", 115, [.shift, .function], "\u{1b}[1;2H"),
            ("Shift+End", "\u{F72B}", 119, [.shift, .function], "\u{1b}[1;2F"),
            ("Shift+ForwardDelete", "\u{F728}", 117, [.shift, .function], "\u{1b}[3;2~"),
            ("Shift+F1", "\u{F704}", 122, [.shift, .function], "\u{1b}[1;2P")
        ]
        for spec in standardShiftSpecs {
            spy.sentPayloads.removeAll()
            let event = try makeKeyDown(characters: spec.scalar, keyCode: spec.keyCode, flags: spec.flags)
            shell.keyDown(with: event)
            XCTAssertEqual(
                spy.sentPayloads.joined(),
                spec.expected,
                "\(spec.label) in standard VT mode must emit \(spec.expected.debugDescription), got \(spy.sentPayloads.joined().debugDescription)"
            )
        }

        // Shift+Tab routed through `panel.sendEvent`: focus must stay on `shell` and emit `\e[Z`
        spy.sentPayloads.removeAll()
        let shiftTabStandard = try makeKeyDown(
            characters: "\u{19}",
            charactersIgnoringModifiers: "\u{19}",
            keyCode: 48,
            flags: [.shift]
        )
        panel.sendEvent(shiftTabStandard)
        XCTAssertTrue(panel.firstResponder === shell, "Shift+Tab must not steal focus away from SSHShellView")
        XCTAssertEqual(spy.sentPayloads.joined(), "\u{1b}[Z")

        // 2. Kitty Keyboard Protocol `.disambiguate` (`\e[>1u`) & `.reportAllKeys` (`\e[>11u`)
        shell.feed(text: "\u{1b}[>1u\r\ndeploy@shift-keys:~$ npm run build")
        XCTAssertEqual(session.tabActivityState, .idlePrompt)

        spy.sentPayloads.removeAll()
        let shiftReturnKitty = try makeKeyDown(
            characters: "\r",
            charactersIgnoringModifiers: "\r",
            keyCode: 36,
            flags: [.shift]
        )
        shell.keyDown(with: shiftReturnKitty)
        XCTAssertEqual(spy.sentPayloads.joined(), "\u{1b}[13;2u", "Shift+Return under Kitty >1u must send CSI 13;2u, not CR")
        XCTAssertNotEqual(
            session.tabActivityState,
            .runningCommand,
            "Shift+Return multi-line newline must not mark session as .runningCommand"
        )

        spy.sentPayloads.removeAll()
        let plainReturnKitty = try makeKeyDown(
            characters: "\r",
            charactersIgnoringModifiers: "\r",
            keyCode: 36,
            flags: []
        )
        shell.keyDown(with: plainReturnKitty)
        XCTAssertEqual(Array(spy.sentPayloads.joined().utf8), [0x0d], "Plain Return under Kitty >1u must still send raw CR (0x0d)")
        session.hostCurrentDirectoryUpdate(source: shell, directory: "file://shift-keys/home/deploy")

        spy.sentPayloads.removeAll()
        let shiftTabKitty = try makeKeyDown(
            characters: "\u{19}",
            charactersIgnoringModifiers: "\u{19}",
            keyCode: 48,
            flags: [.shift]
        )
        panel.sendEvent(shiftTabKitty)
        XCTAssertTrue(panel.firstResponder === shell)
        XCTAssertEqual(spy.sentPayloads.joined(), "\u{1b}[9;2u", "Shift+Tab under Kitty >1u must emit CSI 9;2u")

        // Kitty `.reportAllKeys` (`\e[>11u`, without `.reportText`): Chinese IME full-width punctuation must send raw UTF-8, never `\e[0u`
        shell.feed(text: "\u{1b}[>11u")
        spy.sentPayloads.removeAll()
        shell.insertText("！", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(spy.sentPayloads.joined(), "！")
        XCTAssertFalse(spy.sentPayloads.joined().contains("\u{1b}[0u"))

        spy.sentPayloads.removeAll()
        shell.insertText("……", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(spy.sentPayloads.joined(), "……")
        XCTAssertFalse(spy.sentPayloads.joined().contains("\u{1b}[0u"))

        // Pop both Kitty pushes back to standard mode
        shell.feed(text: "\u{1b}[<u\u{1b}[<u")
        XCTAssertTrue(term.keyboardEnhancementFlags.isEmpty)

        // 3. xterm `modifyOtherKeys` (`\e[>4;2m` & `\e[?4m`)
        shell.feed(text: "\u{1b}[>4;2m")
        XCTAssertEqual(term.modifyOtherKeys, 2)

        spy.sentPayloads.removeAll()
        shell.feed(text: "\u{1b}[?4m")
        XCTAssertEqual(spy.sentPayloads.joined(), "\u{1b}[>4;2m")

        spy.sentPayloads.removeAll()
        let shiftReturnModifyOtherKeys = try makeKeyDown(
            characters: "\r",
            charactersIgnoringModifiers: "\r",
            keyCode: 36,
            flags: [.shift]
        )
        shell.keyDown(with: shiftReturnModifyOtherKeys)
        XCTAssertEqual(spy.sentPayloads.joined(), "\u{1b}[27;2;13~")
        XCTAssertNotEqual(session.tabActivityState, .runningCommand)

        shell.feed(text: "\u{1b}[>4;0m")
        XCTAssertEqual(term.modifyOtherKeys, 0)

        // 4. `Cmd + Shift + =` (`⌘+` Font Zoom)
        var observedFontDelta: CGFloat?
        let previousFontAdjustment = shell.fontAdjustment
        shell.fontAdjustment = { delta in
            observedFontDelta = delta
            previousFontAdjustment?(delta)
        }
        defer { shell.fontAdjustment = previousFontAdjustment }

        let cmdShiftEquals = try makeKeyDown(
            characters: "+",
            charactersIgnoringModifiers: "=",
            keyCode: 24,
            flags: [.command, .shift]
        )
        XCTAssertTrue(shell.performKeyEquivalent(with: cmdShiftEquals))
        XCTAssertEqual(observedFontDelta, 1)
    }

    @MainActor
    func testHiddenCursorInteractiveTypingZeroDelayAndServerFreeDynamicTabLabel() async throws {
        _ = NSApplication.shared
        let presenter = AuthenticationPresenter()
        let serverA = ServerDefinition(
            name: "production-shenzhen-node-01",
            host: "10.0.0.8",
            username: "deploy"
        )
        let session = SSHTerminalSession(
            instanceNumber: 1,
            server: serverA,
            isDemo: true,
            presenter: presenter
        )
        let tab2 = SSHTerminalSession(
            instanceNumber: 2,
            server: serverA,
            isDemo: true,
            presenter: presenter
        )
        let shell = session.terminal
        shell.frame = NSRect(x: 0, y: 0, width: 720, height: 360)
        session.refreshDimensions()
        shell.acceptsShellInput = true

        // 1. Hidden cursor (`\e[?25l`, as in Claude Code / Ink) + recent user typing -> synchronous zero-delay flush
        shell.feed(text: "\u{1b}[2J\u{1b}[H\u{1b}[?25l> ")
        XCTAssertTrue(shell.getTerminal().cursorHidden)
        try await Task.sleep(for: .milliseconds(12))

        shell.send(data: Array("a".utf8)[...])
        XCTAssertGreaterThan(shell.getTerminal().lastUserInputNanoseconds, 0)
        shell.feed(text: "a")
        XCTAssertFalse(
            shell.pendingDisplay,
            "Interactive echo while cursor is hidden must flush synchronously on the main thread without waiting on a 10–26ms timer"
        )

        // 2. DEC 2026 synchronized frame containing `\e[2K` -> synchronous flush on `\e[?2026l` (not trapped by `pendingFrameHasErase`)
        try await Task.sleep(for: .milliseconds(12))
        shell.feed(text: "\u{1b}[?2026h\r\u{1b}[2K> ab\u{1b}[?2026l")
        XCTAssertFalse(shell.getTerminal().isSynchronizedOutputActive)
        XCTAssertFalse(
            shell.pendingDisplay,
            "Completed DEC 2026 sync frame with CSI 2K line erase must flush immediately on ?2026l without pendingFrameHasErase deferral"
        )

        // 3. Dynamic server-free tab chip labels (`tabDisplayLabel`)
        let unstartedSingle = session.tabDisplayLabel(
            ordinal: 1,
            sameServerCount: 1,
            isWorkspaceServer: true,
            hasMultipleServersInBar: false
        )
        XCTAssertNil(unstartedSingle.serverPrefix, "Same-server tab must never repeat server.displayName")
        XCTAssertNil(unstartedSingle.badge)
        XCTAssertEqual(unstartedSingle.primary, "终端")

        session.showPreview()
        tab2.showPreview()
        shell.acceptsShellInput = true

        let homeSingle = session.tabDisplayLabel(
            ordinal: 1,
            sameServerCount: 1,
            isWorkspaceServer: true,
            hasMultipleServersInBar: false
        )
        XCTAssertNil(homeSingle.serverPrefix)
        XCTAssertNil(homeSingle.badge)
        XCTAssertEqual(homeSingle.primary, "终端 · ~")

        let homeMulti1 = session.tabDisplayLabel(
            ordinal: 1,
            sameServerCount: 2,
            isWorkspaceServer: true,
            hasMultipleServersInBar: false
        )
        let homeMulti2 = tab2.tabDisplayLabel(
            ordinal: 2,
            sameServerCount: 2,
            isWorkspaceServer: true,
            hasMultipleServersInBar: false
        )
        XCTAssertNil(homeMulti1.serverPrefix)
        XCTAssertEqual(homeMulti1.badge, "#1")
        XCTAssertEqual(homeMulti1.primary, "~")
        XCTAssertNil(homeMulti2.serverPrefix)
        XCTAssertEqual(homeMulti2.badge, "#2")
        XCTAssertEqual(homeMulti2.primary, "~")

        // Directory context (`~/data/sshmon`)
        session.hostCurrentDirectoryUpdate(source: shell, directory: "file://prod/home/deploy/data/sshmon")
        let dirLabel = session.tabDisplayLabel(
            ordinal: 1,
            sameServerCount: 2,
            isWorkspaceServer: true,
            hasMultipleServersInBar: false
        )
        XCTAssertNil(dirLabel.serverPrefix)
        XCTAssertEqual(dirLabel.badge, "#1")
        XCTAssertEqual(dirLabel.primary, "~/data/sshmon")
        XCTAssertFalse(dirLabel.isMonospaced)

        // AI CLI OSC 0 title (including >28 chars up to 42 chars) & shell command
        session.setTerminalTitle(source: shell, title: "✳ 修复终端延迟与上档键组合")
        XCTAssertEqual(session.activeCommand, "修复终端延迟与上档键组合")
        let cjkTitleLabel = session.tabDisplayLabel(
            ordinal: 1,
            sameServerCount: 2,
            isWorkspaceServer: true,
            hasMultipleServersInBar: false
        )
        XCTAssertNil(cjkTitleLabel.serverPrefix)
        XCTAssertEqual(cjkTitleLabel.badge, "#1")
        XCTAssertEqual(cjkTitleLabel.primary, "修复终端延迟与上档键组合")
        XCTAssertFalse(cjkTitleLabel.isMonospaced)

        let longTitle39 = "Refactor terminal latency and shift-tab"
        XCTAssertEqual(longTitle39.count, 39)
        session.setTerminalTitle(source: shell, title: "✳ \(longTitle39)")
        XCTAssertEqual(session.activeCommand, longTitle39, "Titles up to 42 chars must not be truncated at 28 chars")
        XCTAssertEqual(
            session.tabDisplayLabel(ordinal: 1, sameServerCount: 1, isWorkspaceServer: true, hasMultipleServersInBar: false).primary,
            longTitle39
        )

        let overlongTitle50 = String(repeating: "x", count: 50)
        session.setTerminalTitle(source: shell, title: "✳ \(overlongTitle50)")
        XCTAssertEqual(session.activeCommand.count, 42)

        tab2.recordSubmittedCommandLine("deploy@prod:~/data/sshmon$ npm run dev")
        let cmdLabel = tab2.tabDisplayLabel(
            ordinal: 2,
            sameServerCount: 2,
            isWorkspaceServer: true,
            hasMultipleServersInBar: false
        )
        XCTAssertNil(cmdLabel.serverPrefix)
        XCTAssertEqual(cmdLabel.badge, "#2")
        XCTAssertEqual(cmdLabel.primary, "npm run dev")
        XCTAssertTrue(cmdLabel.isMonospaced)

        // Compact max-10-char `serverPrefix` ONLY when `!isWorkspaceServer && hasMultipleServersInBar`
        let nonWorkspaceSingleBar = tab2.tabDisplayLabel(
            ordinal: 1,
            sameServerCount: 1,
            isWorkspaceServer: false,
            hasMultipleServersInBar: false
        )
        XCTAssertNil(nonWorkspaceSingleBar.serverPrefix, "Single-server bar must never show serverPrefix")

        let crossServerLabel = tab2.tabDisplayLabel(
            ordinal: 1,
            sameServerCount: 1,
            isWorkspaceServer: false,
            hasMultipleServersInBar: true
        )
        XCTAssertEqual(crossServerLabel.serverPrefix, "production")
        XCTAssertEqual(crossServerLabel.serverPrefix?.count, 10)
        XCTAssertEqual(crossServerLabel.primary, "npm run dev")
    }

    @MainActor
    func testAICLITabTitleSurvivesZshPreexecOSC2AndOSC1AndNeverShowsBarePath() throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "mac", host: "demo.invalid", username: "deploy")
        let session = SSHTerminalSession(
            server: server,
            isDemo: true,
            presenter: AuthenticationPresenter()
        )
        session.showPreview()
        let shell = session.terminal

        // 1. User at ~/data/ios/sshmon submits `claude`; immediate (< 50ms) Oh-My-Zsh preexec OSC 2 + OSC 7
        // must NOT wipe `activeCommand` or revert tab label to a bare path.
        session.hostCurrentDirectoryUpdate(source: shell, directory: "file://mac/Users/deploy/data/ios/sshmon")
        session.recordSubmittedCommandLine("deploy@mac:~/data/ios/sshmon % claude")
        XCTAssertEqual(session.activeCommand, "claude")
        XCTAssertEqual(session.foregroundMode, .interactiveCLI)
        XCTAssertEqual(session.tabActivityState, .interactiveIdle)

        shell.feed(text: "\u{1b}]2;deploy@mac:~/data/ios/sshmon\u{07}")
        session.hostCurrentDirectoryUpdate(source: shell, directory: "file://mac/Users/deploy/data/ios/sshmon")
        XCTAssertFalse(session.activeCommand.isEmpty, "Immediate Zsh preexec OSC 2 / OSC 7 must not clear activeCommand")
        XCTAssertEqual(session.activeCommand, "claude")
        let postPreexecLabel = session.tabDisplayLabel(
            ordinal: 1,
            sameServerCount: 1,
            isWorkspaceServer: true,
            hasMultipleServersInBar: false
        )
        XCTAssertEqual(postPreexecLabel.primary, "claude")
        XCTAssertNotEqual(postPreexecLabel.primary, "~/ios/sshmon")
        XCTAssertNotEqual(postPreexecLabel.primary, "~/data/ios/sshmon")

        // 2. Combined Zsh title `<path> — <command>` extracts the foreground command.
        session.setTerminalTitle(source: shell, title: "~/data/ios/sshmon — codex")
        XCTAssertEqual(session.activeCommand, "codex")
        XCTAssertEqual(
            session.tabDisplayLabel(
                ordinal: 1,
                sameServerCount: 1,
                isWorkspaceServer: true,
                hasMultipleServersInBar: false
            ).primary,
            "codex"
        )

        // 3. OSC 1 icon/tab name (`\e]1;gemini\a`) survives subsequent directory-only OSC 2 while Kitty keyboard `\e[>1u` is active.
        shell.feed(text: "\u{1b}[>1u")
        shell.feed(text: "\u{1b}]1;gemini\u{07}")
        XCTAssertEqual(session.activeCommand, "gemini")
        shell.feed(text: "\u{1b}]2;~/data/ios/sshmon\u{07}")
        XCTAssertEqual(session.activeCommand, "gemini")
        XCTAssertEqual(
            session.tabDisplayLabel(
                ordinal: 1,
                sameServerCount: 1,
                isWorkspaceServer: true,
                hasMultipleServersInBar: false
            ).primary,
            "gemini"
        )

        // 4. Fallback when Kitty keyboard protocol (`\e[>1u`) is active even with empty `activeCommand`:
        // must start with "AI" rather than showing a bare path.
        let fallbackSession = SSHTerminalSession(
            server: server,
            isDemo: true,
            presenter: AuthenticationPresenter()
        )
        fallbackSession.showPreview()
        fallbackSession.hostCurrentDirectoryUpdate(
            source: fallbackSession.terminal,
            directory: "file://mac/Users/deploy/data/ios/sshmon"
        )
        fallbackSession.terminal.feed(text: "\u{1b}[>1u")
        XCTAssertTrue(fallbackSession.activeCommand.isEmpty)
        XCTAssertFalse(fallbackSession.terminal.getTerminal().keyboardEnhancementFlags.isEmpty)
        let fallbackLabel = fallbackSession.tabDisplayLabel(
            ordinal: 1,
            sameServerCount: 1,
            isWorkspaceServer: true,
            hasMultipleServersInBar: false
        )
        XCTAssertTrue(
            fallbackLabel.primary.hasPrefix("AI"),
            "Expected AI fallback label when Kitty keyboard protocol is active, got: \(fallbackLabel.primary)"
        )
        XCTAssertEqual(fallbackLabel.primary, "AI · sshmon")
    }

    @MainActor
    func testOpenTabInCurrentDirectoryContextMenuPartialDirtyRectAndLiveLatency() async throws {
        _ = NSApplication.shared

        // 1. Safe initial-directory command builder
        XCTAssertNil(SSHTerminalSession.buildInitialDirectoryCommand(""))
        XCTAssertNil(SSHTerminalSession.buildInitialDirectoryCommand("~"))
        XCTAssertEqual(
            SSHTerminalSession.buildInitialDirectoryCommand("~/data/ios/sshmon"),
            #"cd -- "$HOME"/'data/ios/sshmon'"#
        )
        XCTAssertEqual(
            SSHTerminalSession.buildInitialDirectoryCommand("/var/log/my app's logs"),
            #"cd -- '/var/log/my app'\''s logs'"#
        )

        // 2. Open new tab in current directory via MultiHostStripController
        let model = AppModel(isDemo: true)
        let dock = MultiHostStripController(model: model)
        var dockNeedsShutdown = true
        defer {
            if dockNeedsShutdown { dock.shutdown() }
        }
        dock.panel.orderFrontRegardless()
        let hostA = model.servers[0].id

        dock.openTerminal(for: hostA)
        try await settle(dock.presentation)
        let tab1 = try XCTUnwrap(dock.presentation.terminal)
        tab1.showPreview()
        tab1.hostCurrentDirectoryUpdate(
            source: tab1.terminal,
            directory: "file://prod/home/deploy/projects/api"
        )
        XCTAssertNotNil(tab1.currentWorkingDirectoryForNewTab)

        dock.session.openTabInCurrentDirectory(from: tab1.id)
        try await settle(dock.presentation)
        let tab2 = try XCTUnwrap(dock.presentation.terminal)
        XCTAssertFalse(tab2 === tab1, "Opening tab in current directory must create and select a new tab")
        XCTAssertEqual(tab2.server.id, hostA)
        XCTAssertEqual(dock.presentation.openTabs.count, 2)
        XCTAssertEqual(
            tab2.tabDisplayLabel(
                ordinal: 2,
                sameServerCount: 2,
                isWorkspaceServer: true,
                hasMultipleServersInBar: false
            ).primary,
            "~/projects/api"
        )

        // 3. Context menu (`SSHShellView.menu(for:)`) items and callbacks
        do {
            var didRequestNewTabInDir = false
            var didInvokeConnectionAction = false
            tab1.terminal.newTabInCurrentDirectoryRequested = { didRequestNewTabInDir = true }
            tab1.terminal.connectionMenuAction = { ("断开 SSH", { didInvokeConnectionAction = true }) }
            defer {
                tab1.terminal.newTabInCurrentDirectoryRequested = nil
                tab1.terminal.connectionMenuAction = nil
            }

            let rightClick = try XCTUnwrap(NSEvent.mouseEvent(
                with: .rightMouseDown,
                location: NSPoint(x: 40, y: 40),
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1
            ))
            let menu = try XCTUnwrap(tab1.terminal.menu(for: rightClick))
            let titles = menu.items.map(\.title)
            XCTAssertTrue(titles.contains("在当前路径新开标签页"), "Expected 在当前路径新开标签页 in menu: \(titles)")
            XCTAssertTrue(titles.contains("断开 SSH"), "Expected 断开 SSH in menu: \(titles)")

            if let newTabItem = menu.items.first(where: { $0.title == "在当前路径新开标签页" }),
               let action = newTabItem.action {
                XCTAssertTrue(NSApp.sendAction(action, to: newTabItem.target, from: newTabItem))
                XCTAssertTrue(didRequestNewTabInDir)
            } else {
                XCTFail("Missing actionable 在当前路径新开标签页 menu item")
            }

            if let disconnectItem = menu.items.first(where: { $0.title == "断开 SSH" }),
               let action = disconnectItem.action {
                XCTAssertTrue(NSApp.sendAction(action, to: disconnectItem.target, from: disconnectItem))
                XCTAssertTrue(didInvokeConnectionAction)
            } else {
                XCTFail("Missing actionable 断开 SSH menu item")
            }

            tab1.terminal.connectionMenuAction = { ("重新连接", {}) }
            let reconnectMenu = try XCTUnwrap(tab1.terminal.menu(for: rightClick))
            XCTAssertTrue(reconnectMenu.items.map(\.title).contains("重新连接"))
        }

        // 4. Simulated live RTT latency publication (Demo preview seeds 18ms for SSH)
        XCTAssertEqual(tab1.latencyMilliseconds, 18)
        tab1.setSimulatedLatencyForTesting(14)
        XCTAssertEqual(tab1.latencyMilliseconds, 14)
        tab1.setSimulatedLatencyForTesting(nil)
        XCTAssertNil(tab1.latencyMilliseconds)

        // 5. Transparent terminal partial-dirty-rect rendering integrity
        dock.shutdown()
        dockNeedsShutdown = false

        let renderWindow = NSWindow(
            contentRect: NSRect(x: 80, y: 80, width: 720, height: 380),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        renderWindow.isReleasedWhenClosed = false
        renderWindow.isOpaque = false
        renderWindow.backgroundColor = .clear
        tab1.terminal.removeFromSuperview()
        tab1.terminal.frame = NSRect(x: 0, y: 0, width: 720, height: 380)
        renderWindow.contentView = tab1.terminal
        defer { renderWindow.close() }
        tab1.refreshDimensions()
        XCTAssertGreaterThan(tab1.rows, 12)

        let initialRows = (0..<10).map { "Row-\($0)" }.joined(separator: "\r\n")
        tab1.terminal.feed(text: "\u{1b}[3J\u{1b}[2J\u{1b}[H" + initialRows)
        try await Task.sleep(for: .milliseconds(35))
        tab1.terminal.layoutSubtreeIfNeeded()
        renderWindow.displayIfNeeded()

        // Single-character update on 0-based row 9 (1-based ANSI row 10, col 6 -> 'Row-9' becomes 'Row-9!')
        tab1.terminal.feed(text: "\u{1b}[10;6H!")
        try await Task.sleep(for: .milliseconds(35))
        tab1.terminal.layoutSubtreeIfNeeded()
        renderWindow.displayIfNeeded()

        let term = tab1.terminal.getTerminal()
        XCTAssertEqual(term.getLine(row: 0)?.translateToString(trimRight: true), "Row-0")
        XCTAssertEqual(term.getLine(row: 9)?.translateToString(trimRight: true), "Row-9!")

        let rep = try XCTUnwrap(tab1.terminal.bitmapImageRepForCachingDisplay(in: tab1.terminal.bounds))
        tab1.terminal.cacheDisplay(in: tab1.terminal.bounds, to: rep)

        let scaleX = CGFloat(rep.pixelsWide) / max(1, tab1.terminal.bounds.width)
        let scaleY = CGFloat(rep.pixelsHigh) / max(1, tab1.terminal.bounds.height)
        func rowHasGlyphInk(_ row: Int) -> Bool {
            let minY = max(0, Int(floor(CGFloat(row) * tab1.terminal.rowHeight * scaleY)) + 1)
            let maxY = min(rep.pixelsHigh, Int(ceil(CGFloat(row + 1) * tab1.terminal.rowHeight * scaleY)) - 1)
            let maxX = min(rep.pixelsWide, Int(ceil(140 * scaleX)))
            guard minY < maxY, maxX > 2 else { return false }
            for y in minY..<maxY {
                for x in 2..<maxX {
                    if let pixel = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                       pixel.alphaComponent > 0.25 {
                        return true
                    }
                }
            }
            return false
        }

        XCTAssertTrue(rowHasGlyphInk(0), "Row 0 glyph ink must stay intact after partial dirty-rect update on row 9")
        XCTAssertTrue(rowHasGlyphInk(9), "Row 9 glyph ink must render cleanly after single-character update")
        XCTAssertFalse(rowHasGlyphInk(12), "Blank row 12 on transparent terminal must remain uncorrupted")

        await model.shutdown()
    }

    @MainActor
    private func topVisibleDisplayBufferLine(_ terminal: SSHShellView, in window: NSWindow) throws -> String {
        let topPoint = NSPoint(x: 16, y: terminal.frame.height - max(2, terminal.rowHeight * 0.5))
        let tripleClick = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: topPoint,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 3,
            pressure: 1
        ))
        let savedReporting = terminal.allowMouseReporting
        terminal.allowMouseReporting = false
        defer {
            terminal.allowMouseReporting = savedReporting
            terminal.selectNone()
        }
        terminal.mouseDown(with: tripleClick)
        return (terminal.getSelection() ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @MainActor private func settle(_ presentation: ServerDetailPresentation) async throws {
        for _ in 0..<80 {
            if !presentation.isAnimating { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Window/column transition did not settle")
    }

    @MainActor private func buffer(_ terminal: TerminalView) -> String {
        String(decoding: terminal.getTerminal().getBufferAsData(), as: UTF8.self)
    }
}

private final class TerminalOutputSpy: TerminalViewDelegate {
    weak var forwardTo: (any TerminalViewDelegate)?
    var sentPayloads: [String] = []

    init(forwardTo: (any TerminalViewDelegate)? = nil) {
        self.forwardTo = forwardTo
    }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        forwardTo?.sizeChanged(source: source, newCols: newCols, newRows: newRows)
    }

    func setTerminalTitle(source: TerminalView, title: String) {
        forwardTo?.setTerminalTitle(source: source, title: title)
    }

    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        forwardTo?.hostCurrentDirectoryUpdate(source: source, directory: directory)
    }

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        sentPayloads.append(String(decoding: data, as: UTF8.self))
        forwardTo?.send(source: source, data: data)
    }

    func scrolled(source: TerminalView, position: Double) {
        forwardTo?.scrolled(source: source, position: position)
    }

    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        forwardTo?.requestOpenLink(source: source, link: link, params: params)
    }

    func bell(source: TerminalView) {
        forwardTo?.bell(source: source)
    }

    func clipboardCopy(source: TerminalView, content: Data) {
        forwardTo?.clipboardCopy(source: source, content: content)
    }

    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {
        forwardTo?.iTermContent(source: source, content: content)
    }

    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {
        forwardTo?.rangeChanged(source: source, startY: startY, endY: endY)
    }
}
