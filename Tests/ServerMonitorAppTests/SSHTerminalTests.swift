import AppKit
import XCTest
import SwiftTerm
@testable import ServerMonitorApp
import ServerMonitorCore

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
        let second = try XCTUnwrap(model.existingTerminalSession(for: b))
        XCTAssertFalse(second.hasStarted, "Hovering/switching to an unopened host must not authenticate")
        XCTAssertFalse(second.terminal.process.running)
        XCTAssertFalse(first.isPresented)
        XCTAssertTrue(dock.session.terminalExpanded)
        dock.session.open(a)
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
    func testSwitchingToAnotherApplicationDismissesExpandedDetailsAndRetainsShell() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let dock = MultiHostStripController(model: model)
        dock.panel.orderFrontRegardless()
        let id = model.servers[0].id
        dock.openTerminal(for: id)
        try await settle(dock.presentation)
        let shell = try XCTUnwrap(model.existingTerminalSession(for: id))
        shell.terminal.feed(text: "retained-after-dismiss")
        dock.applicationActivated(processIdentifier: ProcessInfo.processInfo.processIdentifier)
        XCTAssertNotNil(dock.session.previewID, "Returning to our own native auth window must keep details")
        dock.applicationActivated(processIdentifier: -1)
        XCTAssertNil(dock.session.previewID)
        XCTAssertFalse(dock.preview.isVisible)
        XCTAssertTrue(dock.panel.isVisible)
        XCTAssertTrue(buffer(shell.terminal).contains("retained-after-dismiss"))
        dock.shutdown(); await model.shutdown()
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
