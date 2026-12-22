import AppKit
import Carbon.HIToolbox
import Foundation
@testable import SSHMonCore
@testable import SwiftTerm
import XCTest
@testable import SSHMonApp

@MainActor
final class MacTerminalParityCoverageTests: XCTestCase {

    // MARK: - 1. Complete Shortcut Parity (Tabs, Palette, Broadcast, Option-as-Meta, Find, Clear, Prompts, Reconnect)

    func testAllKeyboardShortcutsOptionAsMetaShiftPagingAndDisconnectedReconnect() async throws {
        _ = NSApplication.shared
        let host = StubMacTerminalSurfaceHost(frame: NSRect(x: 0, y: 0, width: 720, height: 360))
        let driver = RecordingMacTerminalSessionDriver()
        driver.state.scroll = TerminalScrollState(
            topLine: 30,
            bottomLine: 30,
            isUserScrolling: false,
            unseenLinesBelow: 0,
            scrollbackLimit: 10_000
        )
        let block1 = SemanticCommandBlock(
            id: 1, phase: .finished, promptRowRange: 10...10, promptStartCol: 0,
            commandRowRange: 10...10, commandStartCol: 2, outputRowRange: 11...11,
            commandText: "ls", exitCode: 0, startTime: Date(), endTime: Date()
        )
        let block2 = SemanticCommandBlock(
            id: 2, phase: .finished, promptRowRange: 20...20, promptStartCol: 0,
            commandRowRange: 20...20, commandStartCol: 2, outputRowRange: 21...21,
            commandText: "pwd", exitCode: 0, startTime: Date(), endTime: Date()
        )
        driver.state.semanticRevision = 1
        driver.semanticSnapshotResult = TerminalSemanticSnapshot(
            sessionID: driver.id, revision: 1, bufferGeneration: 1, reflowGeneration: 0,
            historyTrimBaseline: 0, blocks: [block1, block2]
        )
        driver.commandOutputHandler = { _, _, _ in "/workspace" }

        let clipboard = TestInMemoryClipboard()
        let shell = SSHShellView(frame: NSRect(x: 0, y: 0, width: 720, height: 360))
        shell.clipboard = clipboard
        shell.bind(driver: driver, surfaceHost: host)
        await shell.refreshSemanticSnapshot()

        let window = NSWindow(contentRect: shell.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = shell
        XCTAssertTrue(window.makeFirstResponder(shell))
        defer { window.close() }

        var events: [String] = []
        shell.switchTabByDeltaRequested = { events.append("tabDelta:\($0)") }
        shell.selectTabIndexRequested = { events.append("tabIdx:\($0)") }
        shell.openCommandPaletteRequested = { events.append("palette") }
        shell.toggleBroadcastInputRequested = { events.append("broadcast") }
        shell.toggleOptionAsMetaRequested = { events.append("optMeta") }
        shell.newTabRequested = { events.append("newTab") }
        shell.clearRequested = { events.append("clear") }
        shell.fontAdjustment = { events.append("font:\(Int($0))") }
        shell.resetFontRequested = { events.append("fontReset") }
        shell.reconnectRequested = { events.append("reconnect") }
        shell.canReconnectProvider = { true }

        func key(_ chars: String, ignoring: String? = nil, code: UInt16, mods: NSEvent.ModifierFlags) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: mods, timestamp: 0,
                windowNumber: window.windowNumber, context: nil,
                characters: chars, charactersIgnoringModifiers: ignoring ?? chars,
                isARepeat: false, keyCode: code
            ))
        }

        // Tab step shortcuts: Ctrl+Tab, Ctrl+Shift+Tab, ⇧⌘[, ⇧⌘], ⌘3, ⌘T, ⌘O, ⇧⌘P, ⌥⌘I, ⌥⌘O, ⌘K, ⌘-, ⌘0, ⌘F, ⌘G, ⇧⌘G
        XCTAssertTrue(shell.performKeyEquivalent(with: try key("\t", code: UInt16(kVK_Tab), mods: [.control])))
        XCTAssertTrue(shell.performKeyEquivalent(with: try key("\t", code: UInt16(kVK_Tab), mods: [.control, .shift])))
        XCTAssertTrue(shell.performKeyEquivalent(with: try key("{", ignoring: "[", code: 33, mods: [.command, .shift])))
        XCTAssertTrue(shell.performKeyEquivalent(with: try key("}", ignoring: "]", code: 30, mods: [.command, .shift])))
        XCTAssertTrue(shell.performKeyEquivalent(with: try key("3", code: 20, mods: [.command])))
        XCTAssertTrue(shell.performKeyEquivalent(with: try key("t", code: 17, mods: [.command])))
        XCTAssertTrue(shell.performKeyEquivalent(with: try key("o", code: 31, mods: [.command])))
        XCTAssertTrue(shell.performKeyEquivalent(with: try key("P", code: 35, mods: [.command, .shift])))
        XCTAssertTrue(shell.performKeyEquivalent(with: try key("i", code: 34, mods: [.command, .option])))
        XCTAssertTrue(shell.performKeyEquivalent(with: try key("o", code: 31, mods: [.command, .option])))
        XCTAssertTrue(shell.performKeyEquivalent(with: try key("k", code: 40, mods: [.command])))
        XCTAssertTrue(shell.performKeyEquivalent(with: try key("-", code: 27, mods: [.command])))
        XCTAssertTrue(shell.performKeyEquivalent(with: try key("_", ignoring: "-", code: 27, mods: [.command, .shift])))
        XCTAssertTrue(shell.performKeyEquivalent(with: try key("0", code: 29, mods: [.command])))
        XCTAssertTrue(shell.performKeyEquivalent(with: try key("f", code: 3, mods: [.command])))
        XCTAssertEqual(host.findBarVisibilityHistory.last, true)

        XCTAssertEqual(events, [
            "tabDelta:1", "tabDelta:-1", "tabDelta:-1", "tabDelta:1",
            "tabIdx:3", "newTab", "palette", "palette", "broadcast",
            "optMeta", "clear", "font:-1", "font:-1", "fontReset"
        ])

        // Prompt jumps (⇧⌘↑ / ⇧⌘↓) and ⌥⇧⌘C copy last command output.
        XCTAssertTrue(shell.performKeyEquivalent(with: try key("", ignoring: String(UnicodeScalar(NSUpArrowFunctionKey)!), code: UInt16(kVK_UpArrow), mods: [.command, .shift])))
        XCTAssertEqual(driver.state.scroll.topLine, 20)
        XCTAssertTrue(shell.performKeyEquivalent(with: try key("", ignoring: String(UnicodeScalar(NSUpArrowFunctionKey)!), code: UInt16(kVK_UpArrow), mods: [.command, .shift])))
        XCTAssertEqual(driver.state.scroll.topLine, 10)
        XCTAssertTrue(shell.performKeyEquivalent(with: try key("", ignoring: String(UnicodeScalar(NSDownArrowFunctionKey)!), code: UInt16(kVK_DownArrow), mods: [.command, .shift])))
        XCTAssertEqual(driver.state.scroll.topLine, 20)
        XCTAssertTrue(shell.performKeyEquivalent(with: try key("", ignoring: String(UnicodeScalar(NSDownArrowFunctionKey)!), code: UInt16(kVK_DownArrow), mods: [.command, .shift])))
        XCTAssertEqual(driver.state.scroll.topLine, 30)

        XCTAssertTrue(shell.performKeyEquivalent(with: try key("C", ignoring: "c", code: 8, mods: [.command, .option, .shift])))
        try await waitUntilMainActor("⌥⇧⌘C copied last command output") {
            clipboard.string(forType: .string) == "/workspace"
        }

        // Shift+PageUp / Shift+PageDown local scroll.
        shell.keyDown(with: try key(String(UnicodeScalar(NSPageUpFunctionKey)!), code: UInt16(kVK_PageUp), mods: [.shift]))
        XCTAssertEqual(driver.state.scroll.topLine, 6)
        shell.keyDown(with: try key(String(UnicodeScalar(NSPageDownFunctionKey)!), code: UInt16(kVK_PageDown), mods: [.shift]))
        XCTAssertEqual(driver.state.scroll.topLine, 30)

        // Esc dismisses open search.
        _ = await shell.performSearch(TerminalSearchQuery(text: "foo"))
        XCTAssertNotNil(shell.currentSearchQuery)
        shell.keyDown(with: try key("\u{1b}", code: UInt16(kVK_Escape), mods: []))
        XCTAssertEqual(host.findBarVisibilityHistory.last, false)

        // Option-as-Meta sends Alt modifier on keyDown.
        shell.optionAsMetaKey = true
        shell.keyDown(with: try key("ƒ", ignoring: "f", code: 3, mods: [.option]))
        let altKeyEvent = driver.sentInputs.compactMap { input -> TerminalKeyEvent? in
            if case .key(let k) = input { return k }
            return nil
        }.last
        XCTAssertEqual(altKeyEvent?.modifiers.contains(.alt), true)

        // Disconnected Enter triggers reconnect.
        driver.state.controlRole = .observer
        driver.state.controlState = AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: "Other")
        shell.keyDown(with: try key("\r", code: UInt16(kVK_Return), mods: []))
        XCTAssertEqual(events.last, "reconnect")
    }

    // MARK: - 2. Right-Click Forwarding, Middle-Click, Hover Links, Localhost/File Menus & Sticky Banner

    func testMouseForwardingLinkContextMenusStickyBannerAndOSC52ConfirmToast() async throws {
        _ = NSApplication.shared
        let host = StubMacTerminalSurfaceHost(frame: NSRect(x: 0, y: 0, width: 640, height: 192))
        host.latestPresentedSnapshot = MacTerminalSnapshotFixture.makeSnapshot(
            lines: [
                "Server http://localhost:3000/api",
                "Error App/macOS/Main.swift:42:8",
                "Wiki https://en.wikipedia.org/wiki/Swift_(programming_language)."
            ],
            columns: 80,
            rows: 6,
            cellWidth: 8.0,
            cellHeight: 16.0
        )

        let driver = RecordingMacTerminalSessionDriver()
        let clipboard = TestInMemoryClipboard()
        let shell = SSHShellView(frame: NSRect(x: 0, y: 0, width: 640, height: 192))
        shell.clipboard = clipboard
        shell.currentDirectoryProvider = { "/repo" }
        var quickLookPath: String?
        var directLocalhostURL: URL?
        var osc52Prompt: (String, Int)?
        shell.openRemoteFileInQuickLookRequested = { quickLookPath = $0 }
        shell.openLocalhostDirectRequested = { directLocalhostURL = $0 }
        shell.osc52ConfirmRequested = { osc52Prompt = ($0, $1) }
        shell.bind(driver: driver, surfaceHost: host)

        let window = NSWindow(contentRect: shell.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = shell
        defer { window.close() }

        // Localhost context menu items & direct open.
        let localhostClick = try XCTUnwrap(NSEvent.mouseEvent(
            with: .rightMouseDown, location: NSPoint(x: 90, y: shell.bounds.height - 8),
            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, eventNumber: 1, clickCount: 1, pressure: 1
        ))
        let localhostMenu = try XCTUnwrap(shell.menu(for: localhostClick))
        XCTAssertTrue(localhostMenu.items.contains(where: { $0.title.contains("一键端口转发") }))
        let directItem = try XCTUnwrap(localhostMenu.items.first(where: { $0.title == "直接在本机打开链接" }))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(directItem.action), to: directItem.target, from: directItem))
        XCTAssertEqual(directLocalhostURL?.absoluteString, "http://localhost:3000/api")

        // File path context menu items & QuickLook.
        let fileClick = try XCTUnwrap(NSEvent.mouseEvent(
            with: .rightMouseDown, location: NSPoint(x: 90, y: shell.bounds.height - 24),
            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, eventNumber: 2, clickCount: 1, pressure: 1
        ))
        let fileMenu = try XCTUnwrap(shell.menu(for: fileClick))
        XCTAssertTrue(fileMenu.items.contains(where: { $0.title.contains(":42") }))
        let qlItem = try XCTUnwrap(fileMenu.items.first(where: { $0.title == "快速预览远程文件" }))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(qlItem.action), to: qlItem.target, from: qlItem))
        XCTAssertEqual(quickLookPath, "/repo/App/macOS/Main.swift")

        // Balanced parentheses URL resolution & mouseMoved hover highlight.
        let wikiPoint = NSPoint(x: 120, y: shell.bounds.height - 40)
        let hoverEvent = try XCTUnwrap(NSEvent.mouseEvent(
            with: .mouseMoved, location: wikiPoint, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 3, clickCount: 0, pressure: 0
        ))
        shell.mouseMoved(with: hoverEvent)
        XCTAssertEqual(shell.hoveredLink?.url, "https://en.wikipedia.org/wiki/Swift_(programming_language)")

        // Right-click forwarding in alt-screen mouse mode (Shift bypasses to context menu) + middle click.
        driver.state.modes = TerminalModeSnapshot(alternateScreen: true, mouseReportingEnabled: true, mouseButtonMotionEnabled: true)
        shell.allowMouseReporting = true
        shell.allowRightClickMouseReporting = true
        let remoteRight = try XCTUnwrap(NSEvent.mouseEvent(
            with: .rightMouseDown, location: NSPoint(x: 20, y: shell.bounds.height - 8),
            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, eventNumber: 4, clickCount: 1, pressure: 1
        ))
        XCTAssertNil(shell.menu(for: remoteRight))
        shell.rightMouseDown(with: remoteRight)
        let shiftRight = try XCTUnwrap(NSEvent.mouseEvent(
            with: .rightMouseDown, location: NSPoint(x: 20, y: shell.bounds.height - 8),
            modifierFlags: [.shift], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, eventNumber: 5, clickCount: 1, pressure: 1
        ))
        XCTAssertNotNil(shell.menu(for: shiftRight))

        let middleDown = try XCTUnwrap(NSEvent.mouseEvent(
            with: .otherMouseDown, location: NSPoint(x: 20, y: shell.bounds.height - 8),
            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, eventNumber: 6, clickCount: 1, pressure: 1
        ))
        let middleUp = try XCTUnwrap(NSEvent.mouseEvent(
            with: .otherMouseUp, location: NSPoint(x: 20, y: shell.bounds.height - 8),
            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, eventNumber: 7, clickCount: 1, pressure: 0
        ))
        shell.otherMouseDown(with: middleDown)
        shell.otherMouseUp(with: middleUp)
        let sentMouse = driver.sentInputs.compactMap { input -> TerminalMouseEvent? in
            if case .mouse(let m) = input { return m }
            return nil
        }
        XCTAssertTrue(sentMouse.contains(where: { $0.button == .right && $0.action == .press }))
        XCTAssertTrue(sentMouse.contains(where: { $0.button == .middle && $0.action == .press }))
        XCTAssertTrue(sentMouse.contains(where: { $0.button == .middle && $0.action == .release }))

        // OSC 52 confirmToast routes to osc52ConfirmRequested without touching clipboard.
        shell.osc52Policy = .confirmToast
        shell.handleOSC52ClipboardCopy(content: Data("confirm-me".utf8))
        XCTAssertEqual(osc52Prompt?.0, "confirm-me")
        XCTAssertEqual(osc52Prompt?.1, 10)
        XCTAssertNil(clipboard.string(forType: .string))

        // Sticky command banner & resetTerminalModesPreservingHistory.
        driver.state.modes = TerminalModeSnapshot(alternateScreen: false)
        driver.state.scroll = TerminalScrollState(topLine: 5, bottomLine: 30, isUserScrolling: true, unseenLinesBelow: 0, scrollbackLimit: 10_000)
        driver.state.semanticRevision = 9
        driver.semanticSnapshotResult = TerminalSemanticSnapshot(
            sessionID: driver.id, revision: 9, bufferGeneration: 1, reflowGeneration: 0, historyTrimBaseline: 0,
            blocks: [
                SemanticCommandBlock(
                    id: 77, phase: .running, promptRowRange: 2...2, promptStartCol: 0,
                    commandRowRange: 2...2, commandStartCol: 2, outputRowRange: 3...10,
                    commandText: "cargo test", exitCode: nil, startTime: Date().addingTimeInterval(-3.2), endTime: nil
                )
            ]
        )
        await shell.refreshSemanticSnapshot(force: true)
        let banner = try XCTUnwrap(shell.resolveStickyCommandBanner())
        XCTAssertEqual(banner.blockID, 77)
        XCTAssertEqual(banner.commandText, "cargo test")
        XCTAssertTrue(banner.isRunning)

        shell.resetTerminalModesPreservingHistory()
        XCTAssertEqual(driver.resetTerminalModesCount, 1)
    }

    // MARK: - 3. Visual Bell, Duration Formatting, Preferences & Container Multi-Window Reclaim

    func testVisualBellDurationFormattingAppearancePreferencesAndContainerReclaim() {
        _ = NSApplication.shared
        // Visual bell respects toggle.
        let shell = SSHShellView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        shell.visualBellEnabled = false
        shell.triggerVisualBellFlash()
        XCTAssertFalse(shell.isVisualBellFlashing)
        shell.visualBellEnabled = true
        shell.triggerVisualBellFlash()
        XCTAssertTrue(shell.isVisualBellFlashing)
        shell.visualBellTask?.cancel()

        // SemanticCommandGutterView duration formatting parity.
        XCTAssertNil(SemanticCommandGutterView.formatDuration(0.02))
        XCTAssertEqual(SemanticCommandGutterView.formatDuration(0.25), "250ms")
        XCTAssertEqual(SemanticCommandGutterView.formatDuration(2.4), "2.4s")
        XCTAssertEqual(SemanticCommandGutterView.formatDuration(125), "2m 5s")
        XCTAssertEqual(SemanticCommandGutterView.formatDuration(120), "2m")

        // SSHTerminalAppearance preferences & normalization parity.
        let suiteName = "com.airtty.tests.parity.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        SSHTerminalAppearance.savePreferredOptionAsMeta(true, defaults: defaults)
        SSHTerminalAppearance.savePreferredConfirmMultilinePaste(false, defaults: defaults)
        SSHTerminalAppearance.savePreferredCopyOnSelect(false, defaults: defaults)
        SSHTerminalAppearance.savePreferredAllowMouseReporting(false, defaults: defaults)
        SSHTerminalAppearance.savePreferredRightClickMouseReporting(true, defaults: defaults)
        SSHTerminalAppearance.savePreferredShellIntegrationAutoInject(true, defaults: defaults)
        XCTAssertTrue(SSHTerminalAppearance.preferredOptionAsMeta(defaults: defaults))
        XCTAssertFalse(SSHTerminalAppearance.preferredConfirmMultilinePaste(defaults: defaults))
        XCTAssertFalse(SSHTerminalAppearance.preferredCopyOnSelect(defaults: defaults))
        XCTAssertFalse(SSHTerminalAppearance.preferredAllowMouseReporting(defaults: defaults))
        XCTAssertTrue(SSHTerminalAppearance.preferredRightClickMouseReporting(defaults: defaults))
        XCTAssertTrue(SSHTerminalAppearance.preferredShellIntegrationAutoInject(defaults: defaults))
        XCTAssertEqual(SSHTerminalAppearance.normalizedFontFamily("MesloLGS Nerd Font"), "MesloLGS NF")
        XCTAssertEqual(SSHTerminalAppearance.clampScrollbackLimit(500), 1_000)
        XCTAssertEqual(SSHTerminalAppearance.clampScrollbackLimit(999_999), 100_000)

        let (demoStore, demoSuite) = SSHTerminalAppearance.makeEphemeralDemoStore()
        XCTAssertEqual(demoStore.scrollbackLines, 10_000)
        SSHTerminalAppearance.discardEphemeralDemoStore(suiteName: demoSuite)

        // TerminalContainer reclaim & detach parity.
        let containerA = TerminalContainer(terminal: shell)
        let containerB = TerminalContainer(terminal: shell)
        XCTAssertTrue(shell.superview === containerB)
        containerB.detachIfOwned()
        XCTAssertNil(shell.superview)
        XCTAssertTrue(containerA.shouldClaimTerminal(shell))
        TerminalContainer.requestReclaimIfNeeded(in: containerA)
        XCTAssertTrue(containerA.needsLayout)
    }
}
