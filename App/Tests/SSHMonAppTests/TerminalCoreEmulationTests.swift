import AppKit
import Observation
import QuartzCore
import SSHMonTestSupport
import XCTest
@testable import SwiftTerm
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class TerminalCoreEmulationTests: SSHTerminalTestCase {
    @MainActor
    private func makeLiveSession(
        name: String,
        frame: NSRect = NSRect(x: 0, y: 0, width: 700, height: 340)
    ) async throws -> (session: SSHTerminalSession, pty: FakePTYHandle, core: TerminalSessionCore) {
        let route = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 5, observedAt: .now)
        let service = FakeConnectionService(defaultRoute: route)
        let session = SSHTerminalSession(
            server: ServerDefinition(name: name, host: "127.0.0.1"),
            isDemo: false,
            connectionService: service,
            appearanceStore: makeTestAppearanceStore()
        )
        session.shellIntegrationAutoInject = false
        session.terminal.frame = frame
        session.refreshDimensions()
        let pty = try await openAirTTYTestTerminal(session, using: service, route: route)
        let core = try XCTUnwrap(session.core)
        return (session, pty, core)
    }

    @MainActor
    func testKittyLocalPageUpKeepsHistoryAndSendsNoOrphanRelease() async throws {
        let (session, pty, core) = try await makeLiveSession(name: "kitty-page")
        defer { session.stop() }
        let shell = session.terminal
        pty.emitOutput("\u{1b}[>3u" + (1...100).map { "row \($0)\r\n" }.joined())
        _ = try await waitForAirTTYTerminalOutput(session, containing: "row 100")
        let page = String(try XCTUnwrap(UnicodeScalar(NSPageUpFunctionKey)))
        func event(_ type: NSEvent.EventType, flags: NSEvent.ModifierFlags) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                context: nil, characters: page, charactersIgnoringModifiers: page, isARepeat: false, keyCode: 116
            ))
        }
        let start = pty.writtenData.count
        shell.keyDown(with: try event(.keyDown, flags: [.shift, .function]))
        let reading = core.state.scroll
        XCTAssertTrue(reading.isUserScrolling)
        shell.keyUp(with: try event(.keyUp, flags: [.shift, .function]))
        await core.waitUntilParserIdle()
        XCTAssertEqual(core.state.scroll, reading)
        XCTAssertEqual(pty.writtenData.count, start)

        // The same physical key without Shift belongs to the remote application.
        shell.keyDown(with: try event(.keyDown, flags: [.function]))
        shell.keyUp(with: try event(.keyUp, flags: [.function]))
        await core.waitUntilParserIdle()
        XCTAssertEqual(pty.writtenData.dropFirst(start).map { String(decoding: $0, as: UTF8.self) },
                       ["\u{1b}[5~", "\u{1b}[5;1:3~"])
    }

    @MainActor
    func testSingleClickAndCopyKeepHistoryPosition() async throws {
        let (session, pty, core) = try await makeLiveSession(name: "history-copy")
        defer { session.stop() }
        pty.emitOutput((1...100).map { "row \($0)\r\n" }.joined())
        _ = try await waitForAirTTYTerminalOutput(session, containing: "row 100")
        core.scroll(.toLine(0))
        let reading = core.state.scroll
        XCTAssertTrue(reading.isUserScrolling)
        let shell = session.terminal
        let host = StubMacTerminalSurfaceHost(frame: shell.bounds)
        host.latestPresentedSnapshot = MacTerminalSnapshotFixture.makeSnapshot(lines: ["row 1"])
        shell.surfaceHost = host
        let clipboard = TestInMemoryClipboard()
        shell.clipboard = clipboard
        shell.selectAll(nil)
        shell.copy(nil)
        try await waitForAirTTYTerminalState("selected history copied") { clipboard.writeCount == 1 }
        XCTAssertTrue(try XCTUnwrap(clipboard.string(forType: .string)).hasPrefix("row 1"))
        XCTAssertEqual(core.state.scroll, reading)

        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let click = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: 12, y: shell.bounds.height - 8), modifierFlags: [],
                timestamp: 0, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
            ))
            if type == .leftMouseDown { shell.mouseDown(with: click) } else { shell.mouseUp(with: click) }
        }
        let selected = await core.selectedText()
        XCTAssertNil(selected)
        XCTAssertEqual(core.state.scroll, reading)
    }

    @MainActor
    func testRealPTYRoundTripAndTerminalSize() async throws {
        _ = NSApplication.shared
        let (session, pty, core) = try await makeLiveSession(name: "roundtrip")
        defer { session.stop() }

        pty.emitOutput("\u{1b}[32mPTY_READY\u{1b}[0m\r\n")
        let ready = try await waitForAirTTYTerminalOutput(session, containing: "PTY_READY")
        XCTAssertTrue(ready.contains("PTY_READY"), ready)
        XCTAssertGreaterThan(session.columns, 40)
        XCTAssertGreaterThan(session.rows, 10)

        let (writes, writeReceipt) = AsyncStream<Data>.makeStream()
        pty.setWriteAction { writeReceipt.yield($0) }
        core.send(.text("sshmon-roundtrip\r"))
        try await nextAirTTYTestEvent(writes, "roundtrip input reached PTY", timeout: .seconds(3), matching: { chunk -> Void? in
            chunk == Data("sshmon-roundtrip\r".utf8) ? () : nil
        })
        pty.emitOutput("INPUT=sshmon-roundtrip\r\n")
        let echoed = try await waitForAirTTYTerminalOutput(session, containing: "INPUT=sshmon-roundtrip")
        XCTAssertTrue(echoed.contains("INPUT=sshmon-roundtrip"), echoed)
    }

    @MainActor
    func testEmulatorSupportsAlternateScreenAndCursorPositioning() async throws {
        _ = NSApplication.shared
        let (session, pty, _) = try await makeLiveSession(name: "alt-screen")
        defer { session.stop() }

        pty.emitOutput("normal-screen")
        _ = try await waitForAirTTYTerminalOutput(session, containing: "normal-screen")

        pty.emitOutput("\u{1b}[?1049h\u{1b}[2J\u{1b}[Hfull-screen-program")
        let altText = try await waitForAirTTYTerminalOutput(session, containing: "full-screen-program")
        XCTAssertTrue(altText.contains("full-screen-program"))
        XCTAssertFalse(altText.contains("normal-screen"))

        pty.emitOutput("\u{1b}[?1049l")
        let restoredText = try await waitForAirTTYTerminalOutput(session, containing: "normal-screen")
        XCTAssertTrue(restoredText.contains("normal-screen"))
        XCTAssertFalse(restoredText.contains("full-screen-program"))
    }

    @MainActor
    func testDemoNeverStartsAShellAndDoesNotDuplicateOutput() async throws {
        _ = NSApplication.shared
        let session = SSHTerminalSession(
            server: ServerDefinition(name: "preview", host: "demo.invalid"),
            isDemo: true,
            appearanceStore: makeTestAppearanceStore()
        )
        defer { session.stop() }
        session.start()
        session.showPreview()
        let first = try await waitForAirTTYTerminalOutput(session, containing: "uptime")
        let firstCore = session.core
        session.showPreview()
        XCTAssertTrue(session.core === firstCore, "Repeated showPreview() must reuse existing Demo core without duplicating output")
        let second = await buffer(session.terminal)
        XCTAssertEqual(second, first)
        XCTAssertEqual(session.statusText, "DEMO · 仅预览")
        XCTAssertEqual(session.checkpointStatus.eligibility, .disabled)
    }

    @MainActor
    func testHistoryStaysAnchoredDuringOutputAndReturningResumesFollowing() async throws {
        _ = NSApplication.shared
        let (session, pty, core) = try await makeLiveSession(name: "scroll")
        defer { session.stop() }
        let terminal = session.terminal

        pty.emitOutput((1...180).map { "log line \($0)\r\n" }.joined())
        _ = try await waitForAirTTYTerminalOutput(session, containing: "log line 180")
        try await waitForAirTTYTerminalState("scrollback published to main actor") {
            core.state.scroll.bottomLine > 0
        }
        let targetLine = max(1, Int(Double(core.state.scroll.bottomLine) * 0.4))
        core.scroll(.toLine(targetLine))
        XCTAssertEqual(core.historyOutputCount, 0)
        let previousOffset = terminal.scrollbackDistance
        XCTAssertGreaterThan(previousOffset, 0)

        pty.emitOutput((1...8).map { "new output \($0)\r\n" }.joined())
        _ = try await waitForAirTTYTerminalOutput(session, containing: "new output 8")
        try await waitForAirTTYTerminalState("scrollback distance updated") {
            terminal.scrollbackDistance == previousOffset + 8
        }
        XCTAssertEqual(terminal.scrollbackDistance, previousOffset + 8, "New logs must not steal the inspected viewport")

        XCTAssertEqual(core.historyOutputCount, 8)
        session.returnToLatest()
        XCTAssertEqual(terminal.scrollbackDistance, 0)
        XCTAssertNil(core.historyOutputCount)
        pty.emitOutput("following again\r\n")
        _ = try await waitForAirTTYTerminalOutput(session, containing: "following again")
        XCTAssertEqual(terminal.scrollbackDistance, 0)
    }

    @MainActor
    func testFontAndLineSpacingKeepAlternateScreenAndPTYGridConsistent() async throws {
        _ = NSApplication.shared
        let (session, pty, _) = try await makeLiveSession(name: "grid")
        defer { session.stop() }
        let terminal = session.terminal; let originalRows = session.rows
        func triggerAndAckHostResize(_ label: String, _ trigger: () -> Void) async throws {
            let (stream, cont) = AsyncStream<TerminalSize>.makeStream()
            defer { cont.finish() }
            pty.setResizeAction { cont.yield($0) }
            trigger()
            let target = TerminalSize(cols: terminal.currentLayout.columns, rows: terminal.currentLayout.rows)
            if pty.resizedSizes.last != target {
                try await withAirTTYTestDeadline(label) { for await next in stream where next == target { break } }
            }
            XCTAssertEqual(pty.resizedSizes.last, target, label)
            pty.emitEvent(.outputSize(cols: target.cols, rows: target.rows, atOffset: 0))
            try await waitForAirTTYTerminalState(label) { session.rows == target.rows }
        }
        try await triggerAndAckHostResize("line-spacing host resize") {
            session.appearanceStore.lineHeightMultiplier = 1.4
            session.refreshDimensions()
        }
        XCTAssertLessThan(session.rows, originalRows)

        pty.emitOutput("\u{1b}[?1049h\u{1b}[2J\u{1b}[Hfull-screen-stays")
        _ = try await waitForAirTTYTerminalOutput(session, containing: "full-screen-stays")
        try await waitForAirTTYTerminalState("alt-screen published") { terminal.isAlternateScreen }
        try await triggerAndAckHostResize("font-change host resize") { session.changeFont(by: 1) }
        XCTAssertTrue(terminal.isAlternateScreen)
        let altText = await buffer(terminal)
        XCTAssertTrue(altText.contains("full-screen-stays"))
        XCTAssertEqual(terminal.scrollbackDistance, 0)
        XCTAssertEqual(terminal.currentLayout.rows, session.rows)
        session.resetFont()
        XCTAssertEqual(session.fontSize, SSHTerminalAppearance.defaultFontSize)
    }

    @MainActor
    func testStreamingOutputKeepsManualSelectionInANormalShell() async throws {
        _ = NSApplication.shared
        let (session, pty, _) = try await makeLiveSession(name: "selection")
        defer { session.stop() }
        pty.emitOutput("copy this log line\r\n")
        _ = try await waitForAirTTYTerminalOutput(session, containing: "copy this log line")
        session.terminal.selectAll(nil)
        XCTAssertTrue(session.host.overlay.canCopy)
        pty.emitOutput("new log arrived\r\n")
        _ = try await waitForAirTTYTerminalOutput(session, containing: "new log arrived")
        let selected = await session.core?.selectedText()
        XCTAssertNotNil(selected, "Streaming logs must not erase a user's selection")
        session.terminal.selectNone()
        XCTAssertFalse(session.host.overlay.canCopy)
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
    func testCursorStylePreferenceSurvivesFontChangesOnMetalSurface() {
        _ = NSApplication.shared
        let store = makeTestAppearanceStore()
        store.cursorStyle = .blinkBar
        let session = SSHTerminalSession(
            server: ServerDefinition(name: "cursor", host: "demo.invalid"),
            isDemo: true,
            appearanceStore: store
        )
        defer { session.stop() }
        XCTAssertEqual(session.cursorStyle, .blinkBar)
        XCTAssertEqual(session.terminal.appearanceInput.cursorStyle, .blinkBar)
        session.changeFont(by: 1)
        XCTAssertEqual(session.cursorStyle, .blinkBar)
        XCTAssertEqual(session.terminal.appearanceInput.cursorStyle, .blinkBar)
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
    func testInverseVideoAndOpaqueMetalTerminalBackingPreserveAppearance() async throws {
        _ = NSApplication.shared
        let savedAppearance = AppAppearanceStore.shared.value
        defer { AppAppearanceStore.shared.set(savedAppearance) }
        AppAppearanceStore.shared.set(.dark)
        let (session, pty, _) = try await makeLiveSession(name: "inverse")
        defer { session.stop() }
        let terminal = session.terminal
        XCTAssertTrue(terminal.isOpaque, "Opaque terminal backing must stay solid to prevent flicker")
        XCTAssertTrue(session.surfaceView.isOpaque)
        XCTAssertEqual(terminal.appearance?.name, .darkAqua)

        pty.emitOutput("\u{1b}[2J\u{1b}[H\u{1b}[7mINVERSE_PILL\u{1b}[0m\r\nNORMAL_LINE")
        let text = try await waitForAirTTYTerminalOutput(session, containing: "NORMAL_LINE")
        XCTAssertTrue(text.contains("INVERSE_PILL"))
        let expectedBg = try XCTUnwrap(terminal.canvasBackgroundColor.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(expectedBg.alphaComponent, 0.99)
    }

    @MainActor
    func testContextMenuRespectsMouseReportingAndURLWhitelistBlocksUnsafeSchemes() async throws {
        _ = NSApplication.shared
        let (session, pty, core) = try await makeLiveSession(name: "menu")
        defer { session.stop() }
        session.useInMemoryClipboardForTesting()
        let terminal = session.terminal
        let rightClick = try XCTUnwrap(NSEvent.mouseEvent(
            with: .rightMouseDown, location: NSPoint(x: 40, y: 40), modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))

        let menu = try XCTUnwrap(terminal.menu(for: rightClick))
        let titles = menu.items.map(\.title)
        XCTAssertTrue(titles.contains("复制"))
        XCTAssertTrue(titles.contains("粘贴"))
        XCTAssertTrue(titles.contains("查找输出…"))
        XCTAssertTrue(titles.contains("清屏"))
        XCTAssertTrue(titles.contains("将 Option 作为 Meta 键"))

        // By default, right-click ALWAYS opens the native context menu even when mouse tracking is enabled.
        pty.emitOutput("\u{1b}[?1049h\u{1b}[?1000h")
        try await waitForAirTTYTerminalState("alt-screen + mouse reporting active") {
            core.state.modes.alternateScreen && core.state.modes.mouseReportingEnabled
        }
        XCTAssertNotNil(terminal.menu(for: rightClick))

        // When user explicitly opts into right-click mouse reporting, plain right-click goes to TUI,
        // while Shift+Right-Click or Option+Right-Click still opens the context menu.
        session.host.toggleAllowRightClickMouseReporting()
        XCTAssertNil(terminal.menu(for: rightClick))
        let shiftRightClick = try XCTUnwrap(NSEvent.mouseEvent(
            with: .rightMouseDown, location: NSPoint(x: 40, y: 40), modifierFlags: [.shift],
            timestamp: 0, windowNumber: 0, context: nil, eventNumber: 2, clickCount: 1, pressure: 1))
        XCTAssertNotNil(terminal.menu(for: shiftRightClick))
        let optionRightClick = try XCTUnwrap(NSEvent.mouseEvent(
            with: .rightMouseDown, location: NSPoint(x: 40, y: 40), modifierFlags: [.option],
            timestamp: 0, windowNumber: 0, context: nil, eventNumber: 3, clickCount: 1, pressure: 1))
        XCTAssertNotNil(terminal.menu(for: optionRightClick))

        XCTAssertTrue(SSHShellView.isAllowedLink("https://developer.apple.com/documentation"))
        XCTAssertTrue(SSHShellView.isAllowedLink("http://127.0.0.1:8080/metrics"))
        XCTAssertFalse(SSHShellView.isAllowedLink("file:///etc/passwd"))
        XCTAssertFalse(SSHShellView.isAllowedLink("ssh://root@10.0.0.1"))
        XCTAssertFalse(SSHShellView.isAllowedLink("airtty://host/1234"))
        XCTAssertFalse(SSHShellView.isAllowedLink("sshmon://host/1234"))
        XCTAssertFalse(SSHShellView.isAllowedLink("javascript:alert(1)"))
    }

    @MainActor
    func testClearScreenErasesScrollbackAndPreservesAlternateScreenContent() async throws {
        _ = NSApplication.shared
        let (session, pty, core) = try await makeLiveSession(name: "clear")
        defer { session.stop() }
        let terminal = session.terminal

        pty.emitOutput((1...140).map { "history line \($0)\r\n" }.joined())
        _ = try await waitForAirTTYTerminalOutput(session, containing: "history line 140")
        try await waitForAirTTYTerminalState("scrollback published to main actor") {
            core.state.scroll.bottomLine > 0
        }
        core.scroll(.toLine(max(1, Int(Double(core.state.scroll.bottomLine) * 0.2))))
        XCTAssertGreaterThan(terminal.scrollbackDistance, 0)

        session.clearScreen()
        await core.waitUntilParserIdle()
        XCTAssertEqual(terminal.scrollbackDistance, 0)
        let afterClear = await buffer(terminal)
        XCTAssertFalse(afterClear.contains("history line 1\n"))

        // Alternate screen (vim/htop/tmux) must not be locally blanked by clearScreen.
        pty.emitOutput("\u{1b}[?1049h\u{1b}[2J\u{1b}[HTUI_SCREEN_ACTIVE")
        _ = try await waitForAirTTYTerminalOutput(session, containing: "TUI_SCREEN_ACTIVE")
        try await waitForAirTTYTerminalState("alt-screen published") { terminal.isAlternateScreen }
        XCTAssertTrue(terminal.isAlternateScreen)
        session.clearScreen()
        await core.waitUntilParserIdle()
        let altText = await buffer(terminal)
        XCTAssertTrue(altText.contains("TUI_SCREEN_ACTIVE"))
    }

    @MainActor
    func testReturnTriggersReconnectWhenDisconnectedAndOSC7DirectoryIsSanitized() async throws {
        _ = NSApplication.shared
        let session = SSHTerminalSession(
            server: ServerDefinition(name: "ops", host: "127.0.0.1"),
            isDemo: false,
            appearanceStore: makeTestAppearanceStore()
        )
        defer { session.stop() }
        var reconnectCount = 0
        XCTAssertFalse(session.terminal.acceptsShellInput)
        session.terminal.sessionCommands = { [MacSessionCommand(.reconnectNew) { reconnectCount += 1 }] }

        let returnKey = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
            isARepeat: false, keyCode: 36))
        session.terminal.keyDown(with: returnKey)
        XCTAssertEqual(reconnectCount, 0)
        session.terminal.sessionCommands = { [MacSessionCommand(.attach) { reconnectCount += 1 }] }
        session.terminal.keyDown(with: returnKey)
        XCTAssertEqual(reconnectCount, 1)

        // OSC 7 directory sanitization via real TerminalSessionCore + DirectoryTracker
        let (liveSession, pty, _) = try await makeLiveSession(name: "ops-osc7")
        defer { liveSession.stop() }
        pty.emitOutput("\u{1b}]7;file://prod-01/var/log/nginx\u{001b}[31m\u{07}")
        try await waitForAirTTYTerminalState("sanitized OSC 7 cwd") {
            liveSession.remoteDirectory == "/var/log/nginx"
        }

        pty.emitOutput("\u{07}")
        try await waitForAirTTYTerminalState("bell active") { liveSession.bellActive }
    }

    @MainActor
    func testMonospaceFontCascadeExcludesProportionalNerdFontsAndRendersCLISpinnersCleanly() async throws {
        _ = NSApplication.shared
        let (session, pty, _) = try await makeLiveSession(
            name: "cli-render",
            frame: NSRect(x: 0, y: 0, width: 680, height: 360)
        )
        defer { session.stop() }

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
        let resolvedFont = SSHTerminalAppearance.resolvedFont(family: session.fontFamily, size: session.fontSize)
        if let cascade = resolvedFont.fontDescriptor.object(forKey: .cascadeList) as? [NSFontDescriptor] {
            for desc in cascade {
                if let fam = desc.object(forKey: .family) as? String {
                    XCTAssertFalse(proportionalBlacklist.contains(fam), "Proportional Nerd Font \(fam) must not enter cascade list")
                }
            }
        }

        // Verify patched Nerd Fonts compute valid cell widths
        for option in SSHTerminalAppearance.availableFontOptions() {
            session.selectFontFamily(option.id)
            XCTAssertGreaterThan(session.columns, 40, "Font \(option.id) produced invalid column count \(session.columns)")
        }
        session.selectFontFamily(SSHTerminalAppearance.autoFontID)

        // Simulate interactive CLI multi-line box + variation-selector spinner rewrites + synchronized output
        pty.emitOutput(
            "\u{1b}[2J\u{1b}[H"
            + "╭─── CLI Agent ───╮\r\n"
            + "│ ✳️ 正在执行任务 │\r\n"
            + "╰─────────────────╯\r\n"
        )
        _ = try await waitForAirTTYTerminalOutput(session, containing: "正在执行任务")

        pty.emitOutput("\u{1b}[?2026h\u{1b}[2A\r\u{1b}[2K│ ✔️ 任务已完成   │\r\n\u{1b}[1B\u{1b}[?2026l")
        let screen = try await waitForAirTTYTerminalOutput(session, containing: "任务已完成")
        XCTAssertTrue(screen.contains("╭─── CLI Agent ───╮"))
        XCTAssertTrue(screen.contains("任务已完成") && !screen.contains("正在执行"), "Row 1 must cleanly overwrite spinner frame: \(screen)")
        XCTAssertTrue(screen.contains("╰─────────────────╯"))
    }
}
