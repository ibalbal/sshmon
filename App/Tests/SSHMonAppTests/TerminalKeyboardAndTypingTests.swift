import AppKit
import Foundation
@testable import SSHMonCore
@testable import SwiftTerm
import XCTest
@testable import SSHMonApp

@MainActor
final class TerminalKeyboardAndTypingTests: XCTestCase {
    private func makeKittyShell() async throws -> (SSHShellView, TerminalSessionCore, ControlledTerminalPTYTransport) {
        let (core, transport, _, _, tempDir) = try await makeRealCoreForInputTests()
        addTeardownBlock {
            await core.detach()
            removeTemporaryDirectory(tempDir)
        }
        let shell = SSHShellView(frame: NSRect(x: 0, y: 0, width: 640, height: 240))
        shell.bind(driver: core)
        transport.emitOutput("\u{1b}[>3u" + String(repeating: "history\r\n", count: 100))
        try await waitUntilMainActor("Kitty history ready") { core.state.scroll.bottomLine > 50 }
        await core.waitUntilParserIdle()
        transport.resetWrites()
        return (shell, core, transport)
    }

    private func functionKey(
        _ type: NSEvent.EventType, scalar: Int, code: UInt16,
        flags: NSEvent.ModifierFlags, repeating: Bool = false
    ) throws -> NSEvent {
        let text = String(try XCTUnwrap(UnicodeScalar(scalar)))
        return try XCTUnwrap(NSEvent.keyEvent(
            with: type, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
            context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: repeating, keyCode: code
        ))
    }

    func testLocalPageUpRepeatAfterShiftReleaseStaysInHistory() async throws {
        let (shell, core, transport) = try await makeKittyShell()
        let shifted: NSEvent.ModifierFlags = [.shift, .function]
        shell.keyDown(with: try functionKey(.keyDown, scalar: NSPageUpFunctionKey, code: 116, flags: shifted))
        let firstPage = core.state.scroll
        XCTAssertTrue(firstPage.isUserScrolling)
        shell.keyDown(with: try functionKey(.keyDown, scalar: NSPageUpFunctionKey, code: 116, flags: shifted, repeating: true))
        let reading = core.state.scroll
        XCTAssertLessThan(reading.topLine, firstPage.topLine)

        // Shift is now up, but the physical PageUp press still belongs to local scrollback.
        shell.keyDown(with: try functionKey(.keyDown, scalar: NSPageUpFunctionKey, code: 116, flags: .function, repeating: true))
        shell.keyUp(with: try functionKey(.keyUp, scalar: NSPageUpFunctionKey, code: 116, flags: .function))
        await core.waitUntilParserIdle()
        XCTAssertEqual(core.state.scroll, reading)
        XCTAssertEqual(transport.writtenPayloads, [])
    }

    func testRemoteArrowReleaseDuringIMEPreeditReachesKitty() async throws {
        let (shell, core, transport) = try await makeKittyShell()
        let flags: NSEvent.ModifierFlags = [.numericPad, .function]
        shell.keyDown(with: try functionKey(.keyDown, scalar: NSUpArrowFunctionKey, code: 126, flags: flags))
        shell.keyDown(with: try functionKey(.keyDown, scalar: NSUpArrowFunctionKey, code: 126, flags: flags, repeating: true))
        shell.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0),
                            replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(shell.hasMarkedText())
        shell.keyUp(with: try functionKey(.keyUp, scalar: NSUpArrowFunctionKey, code: 126, flags: flags))
        await core.waitUntilParserIdle()
        XCTAssertEqual(transport.writtenPayloads.map { String(decoding: $0, as: UTF8.self) },
                       ["\u{1b}[A", "\u{1b}[1;1:2A", "\u{1b}[1;1:3A"])
        XCTAssertTrue(shell.hasMarkedText())
    }

    func testShiftKeyCombinationsAcrossKittyModifyOtherKeysStandardVTAndFocusRing() async throws {
        _ = NSApplication.shared
        let (core, transport, _, _, tempDir) = try await makeRealCoreForInputTests()
        defer {
            Task { await core.detach() }
            removeTemporaryDirectory(tempDir)
        }

        let host = StubMacTerminalSurfaceHost(frame: NSRect(x: 0, y: 0, width: 680, height: 320))
        let shell = SSHShellView(frame: NSRect(x: 0, y: 0, width: 680, height: 320))
        shell.bind(driver: core, surfaceHost: host)

        let window = NSWindow(
            contentRect: NSRect(x: 80, y: 80, width: 720, height: 360),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.autorecalculatesKeyViewLoop = false
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 720, height: 360))
        let focusNeighbor = NSButton(frame: NSRect(x: 684, y: 8, width: 32, height: 24))
        container.addSubview(shell)
        container.addSubview(focusNeighbor)
        shell.nextKeyView = focusNeighbor
        focusNeighbor.nextKeyView = shell
        window.contentView = container
        defer { window.close() }

        XCTAssertTrue(window.makeFirstResponder(shell))
        XCTAssertTrue(window.firstResponder === shell)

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
                windowNumber: window.windowNumber,
                context: nil,
                characters: characters,
                charactersIgnoringModifiers: charactersIgnoringModifiers ?? characters,
                isARepeat: false,
                keyCode: keyCode
            ))
        }

        func drainSentString() async -> String {
            await core.waitUntilParserIdle()
            let joined = transport.writtenPayloads.map { String(decoding: $0, as: UTF8.self) }.joined()
            transport.resetWrites()
            return joined
        }

        transport.resetWrites()

        // 1. Standard VT mode Shift+function keys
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
            let event = try makeKeyDown(characters: spec.scalar, keyCode: spec.keyCode, flags: spec.flags)
            shell.keyDown(with: event)
            let sent = await drainSentString()
            XCTAssertEqual(sent, spec.expected, "\(spec.label) standard VT mismatch")
        }

        // Shift+Tab via performKeyEquivalent keeps focus on shell and emits \e[Z.
        let shiftTabStandard = try makeKeyDown(characters: "\u{19}", charactersIgnoringModifiers: "\u{19}", keyCode: 48, flags: [.shift])
        XCTAssertTrue(shell.performKeyEquivalent(with: shiftTabStandard))
        XCTAssertTrue(window.firstResponder === shell, "Shift+Tab must not steal focus away from SSHShellView")
        let shiftTabSent = await drainSentString()
        XCTAssertEqual(shiftTabSent, "\u{1b}[Z")

        // 2. Kitty Keyboard Protocol `.disambiguate` (`\e[>1u`)
        transport.emitOutput("\u{1b}[>1u")
        try await transport.waitForOutput(in: core)
        transport.resetWrites()

        let shiftReturnKitty = try makeKeyDown(characters: "\r", keyCode: 36, flags: [.shift])
        shell.keyDown(with: shiftReturnKitty)
        let kittyShiftReturn = await drainSentString()
        XCTAssertEqual(kittyShiftReturn, "\u{1b}[13;2u")

        let plainReturnKitty = try makeKeyDown(characters: "\r", keyCode: 36, flags: [])
        shell.keyDown(with: plainReturnKitty)
        let kittyPlainReturn = await drainSentString()
        XCTAssertEqual(Array(kittyPlainReturn.utf8), [0x0D])

        XCTAssertTrue(shell.performKeyEquivalent(with: shiftTabStandard))
        let kittyShiftTab = await drainSentString()
        XCTAssertEqual(kittyShiftTab, "\u{1b}[9;2u")

        // Kitty `.reportAllKeys` (`\e[>11u`): Chinese IME full-width punctuation sends raw UTF-8, never `\e[0u`.
        transport.emitOutput("\u{1b}[>11u")
        try await transport.waitForOutput(in: core)
        transport.resetWrites()

        shell.insertText("！", replacementRange: NSRange(location: NSNotFound, length: 0))
        let bangSent = await drainSentString()
        XCTAssertEqual(bangSent, "！")
        XCTAssertFalse(bangSent.contains("\u{1b}[0u"))

        shell.insertText("……", replacementRange: NSRange(location: NSNotFound, length: 0))
        let ellipsisSent = await drainSentString()
        XCTAssertEqual(ellipsisSent, "……")
        XCTAssertFalse(ellipsisSent.contains("\u{1b}[0u"))

        // Pop both Kitty pushes back to legacy mode.
        transport.emitOutput("\u{1b}[<u\u{1b}[<u")
        try await transport.waitForOutput(in: core)

        // 3. xterm `modifyOtherKeys` (`\e[>4;2m`)
        transport.emitOutput("\u{1b}[>4;2m")
        try await transport.waitForOutput(in: core)
        transport.resetWrites()

        shell.keyDown(with: shiftReturnKitty)
        let mokShiftReturn = await drainSentString()
        XCTAssertEqual(mokShiftReturn, "\u{1b}[27;2;13~")

        transport.emitOutput("\u{1b}[>4;0m")
        try await transport.waitForOutput(in: core)

        // 4. `Cmd + Shift + =` font zoom
        var observedFontDelta: CGFloat?
        shell.fontAdjustment = { observedFontDelta = $0 }
        let cmdShiftEquals = try makeKeyDown(characters: "+", charactersIgnoringModifiers: "=", keyCode: 24, flags: [.command, .shift])
        XCTAssertTrue(shell.performKeyEquivalent(with: cmdShiftEquals))
        XCTAssertEqual(observedFontDelta, 1)
    }

    func testHiddenCursorAndDEC2026SyncModeReflectCoreModesWithoutLiveTerminalAccess() async throws {
        _ = NSApplication.shared
        let (core, transport, _, _, tempDir) = try await makeRealCoreForInputTests()
        defer {
            Task { await core.detach() }
            removeTemporaryDirectory(tempDir)
        }

        let shell = SSHShellView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        shell.bind(driver: core)

        transport.emitOutput("\u{1b}[?25l> ")
        try await waitUntilMainActor("cursorHidden projected") { shell.isCursorHidden }
        XCTAssertTrue(shell.isCursorHidden)

        transport.emitOutput("\u{1b}[?2026h\r\u{1b}[2K> ab\u{1b}[?2026l")
        try await transport.waitForOutput(in: core)
        XCTAssertFalse(core.state.modes.synchronizedOutput)
    }
}
