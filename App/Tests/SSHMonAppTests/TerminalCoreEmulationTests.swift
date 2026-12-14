import AppKit
import Observation
import QuartzCore
import XCTest
@testable import SwiftTerm
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class TerminalCoreEmulationTests: SSHTerminalTestCase {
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
        let session = SSHTerminalSession(server: ServerDefinition(name: "preview", host: "demo.invalid"), isDemo: true, appearanceStore: makeTestAppearanceStore())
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
    func testHistoryStaysAnchoredDuringOutputAndReturningResumesFollowing() async throws {
        _ = NSApplication.shared
        let session = SSHTerminalSession(server: ServerDefinition(name: "scroll", host: "demo.invalid"),
            isDemo: true,
            appearanceStore: makeTestAppearanceStore())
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
            isDemo: true,
            appearanceStore: makeTestAppearanceStore())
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
            isDemo: true,
            appearanceStore: makeTestAppearanceStore())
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

    private final class VisibleTestWindow: NSWindow {
        override var occlusionState: NSWindow.OcclusionState { .visible }
    }

    @MainActor
    func testDefaultBarCursorHasARealBlinkAnimationAfterFontChanges() throws {
        _ = NSApplication.shared
        let session = SSHTerminalSession(server: ServerDefinition(name: "cursor", host: "demo.invalid"),
            isDemo: true,
            appearanceStore: makeTestAppearanceStore())
        XCTAssertTrue(session.terminal.getTerminal().options.cursorStyle == .blinkBar)
        func blinkAnimation() -> CAAnimation? {
            session.terminal.subviews.compactMap { $0.layer?.animation(forKey: "opacity") }.first
        }
        // Detached caret views intentionally suppress CoreAnimation blinking until mounted in a visible window.
        XCTAssertNil(blinkAnimation(), "Detached caret must suppress blinking until mounted in a visible window")

        let window = VisibleTestWindow(
            contentRect: NSRect(x: 40, y: 40, width: 640, height: 360),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.orderFrontRegardless()
        session.terminal.caretViewTracksFocus = false
        session.terminal.frame = NSRect(x: 0, y: 0, width: 640, height: 360)
        window.contentView = session.terminal
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))

        let initial = try XCTUnwrap(blinkAnimation() as? CAKeyframeAnimation)
        XCTAssertGreaterThan(initial.duration, 0)
        XCTAssertEqual(initial.repeatCount, .infinity)
        session.changeFont(by: 1)
        XCTAssertTrue(session.terminal.getTerminal().options.cursorStyle == .blinkBar)
        let afterFontChange = try XCTUnwrap(
            blinkAnimation() as? CAKeyframeAnimation,
            "Resizing the font must keep the caret blinking"
        )
        XCTAssertGreaterThan(afterFontChange.duration, 0)
        XCTAssertEqual(afterFontChange.repeatCount, .infinity)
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
                                         isDemo: true,
                                         appearanceStore: makeTestAppearanceStore())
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

        // Row 2 (default un-inverted empty space) must render the solid opaque terminal background without flicker.
        let emptyY = Int(terminal.rowHeight * 2.5)
        let defaultColor = try XCTUnwrap(rep.colorAt(x: max(2, invX), y: emptyY)?.usingColorSpace(.sRGB))
        let expectedBg = try XCTUnwrap(terminal.nativeBackgroundColor.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(defaultColor.alphaComponent, 0.95, "Opaque terminal backing must fill default cells solidly")
        XCTAssertLessThan(
            abs(defaultColor.redComponent - expectedBg.redComponent)
                + abs(defaultColor.greenComponent - expectedBg.greenComponent)
                + abs(defaultColor.blueComponent - expectedBg.blueComponent),
            0.08,
            "Un-inverted default cell must match nativeBackgroundColor"
        )
        XCTAssertEqual(terminal.appearance?.name, .darkAqua)
    }

    @MainActor
    func testContextMenuRespectsMouseReportingAndURLWhitelistBlocksUnsafeSchemes() throws {
        _ = NSApplication.shared
        let session = SSHTerminalSession(server: ServerDefinition(name: "menu", host: "demo.invalid"),
                                         isDemo: true,
                                         appearanceStore: makeTestAppearanceStore())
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

        // By default (1A), right-click ALWAYS opens the native context menu even when mouse tracking is enabled.
        terminal.feed(text: "\u{1b}[?1049h\u{1b}[?1000h")
        XCTAssertNotNil(terminal.menu(for: rightClick))

        // When user explicitly opts into right-click mouse reporting, plain right-click goes to TUI,
        // while Shift+Right-Click or Option+Right-Click still opens the context menu.
        session.toggleAllowRightClickMouseReporting()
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
    func testClearScreenErasesScrollbackAndPreservesAlternateScreenContent() {
        _ = NSApplication.shared
        let session = SSHTerminalSession(server: ServerDefinition(name: "clear", host: "demo.invalid"),
                                         isDemo: true,
                                         appearanceStore: makeTestAppearanceStore())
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
    func testReturnTriggersReconnectWhenDisconnectedAndOSC7DirectoryIsSanitized() throws {
        _ = NSApplication.shared
        let session = SSHTerminalSession(server: ServerDefinition(name: "ops", host: "demo.invalid"),
                                         isDemo: true,
                                         appearanceStore: makeTestAppearanceStore())
        var reconnectCount = 0
        session.terminal.acceptsShellInput = false
        session.terminal.reconnectRequested = { reconnectCount += 1 }

        let returnKey = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
            isARepeat: false, keyCode: 36))
        session.terminal.keyDown(with: returnKey)
        XCTAssertEqual(reconnectCount, 0)
        session.terminal.canReconnectProvider = { true }
        session.terminal.keyDown(with: returnKey)
        XCTAssertEqual(reconnectCount, 1)

        session.hostCurrentDirectoryUpdate(source: session.terminal, directory: "file://prod-01/var/log/nginx\u{001b}[31m")
        XCTAssertEqual(session.remoteDirectory, "/var/log/nginx")

        session.terminal.bell(source: session.terminal)
        XCTAssertTrue(session.bellActive)
    }

    @MainActor
    func testMonospaceFontCascadeExcludesProportionalNerdFontsAndRendersCLISpinnersCleanly() throws {
        _ = NSApplication.shared
        let session = SSHTerminalSession(
            server: ServerDefinition(name: "cli-render", host: "demo.invalid"),
            isDemo: true,
            appearanceStore: makeTestAppearanceStore()
        )
        XCTAssertFalse(session.terminal.clearsDefaultBackground)
        XCTAssertTrue(session.terminal.disableFullRedrawOnAnyChanges,
                      "Opaque terminal backing must keep partial dirty-rect fast path enabled for flicker-free iTerm2-grade rendering")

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
}
