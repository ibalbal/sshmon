import AppKit
import Observation
import XCTest
@testable import SwiftTerm
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class TerminalKeyboardAndTypingTests: SSHTerminalTestCase {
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
}
