import AppKit
import Foundation
@testable import SSHMonCore
import SSHMonTestSupport
@testable import SwiftTerm
import XCTest
@testable import SSHMonApp

@MainActor
final class TerminalCopyAndWorkspaceTests: XCTestCase {
    func testCommandCCopyDoesNotWipeSelectionAndCopiesViaDriver() async throws {
        _ = NSApplication.shared
        let host = StubMacTerminalSurfaceHost(frame: NSRect(x: 0, y: 0, width: 720, height: 360))
        let selectedRange = TerminalSelectionRange(startRow: 0, startCol: 0, endRow: 0, endCol: 23)
        host.latestPresentedSnapshot = MacTerminalSnapshotFixture.makeSnapshot(
            lines: ["HELLO_SSHMON_COPY_TOKEN", "second line"],
            selection: selectedRange
        )
        let driver = RecordingMacTerminalSessionDriver()
        driver.selectedTextResult = "HELLO_SSHMON_COPY_TOKEN"

        let clipboard = TestInMemoryClipboard()
        var copiedFeedbackCount = 0
        let shell = SSHShellView(frame: NSRect(x: 0, y: 0, width: 720, height: 360))
        shell.clipboard = clipboard
        shell.clipboardCopiedFeedback = { copiedFeedbackCount += 1 }
        shell.bind(driver: driver, surfaceHost: host)

        let window = NSWindow(
            contentRect: shell.frame,
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = shell
        window.makeFirstResponder(shell)
        defer { window.close() }

        XCTAssertTrue(shell.hasSelection)

        // Command-modified keyDown must NOT clear active selection before ⌘C copies.
        let cmdC = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "c",
            charactersIgnoringModifiers: "c",
            isARepeat: false,
            keyCode: 8
        ))
        shell.keyDown(with: cmdC)
        XCTAssertFalse(driver.selectionRequests.contains(.clear), "Command-modified keyDown must preserve active selection")

        let copied = await shell.copySelectionToClipboard()
        XCTAssertTrue(copied)
        XCTAssertEqual(clipboard.string(forType: .string), "HELLO_SSHMON_COPY_TOKEN")
        XCTAssertEqual(copiedFeedbackCount, 1)
    }

    func testCopyOnSelectAutoCopiesOnMouseUpAndRespectsToggle() async throws {
        _ = NSApplication.shared
        let host = StubMacTerminalSurfaceHost(frame: NSRect(x: 0, y: 0, width: 720, height: 360))
        host.latestPresentedSnapshot = MacTerminalSnapshotFixture.makeSnapshot(lines: ["COPY_ON_SELECT_TARGET"])
        let driver = RecordingMacTerminalSessionDriver()
        driver.selectedTextResult = "COPY_ON_SELECT"

        let clipboard = TestInMemoryClipboard()
        let shell = SSHShellView(frame: NSRect(x: 0, y: 0, width: 720, height: 360))
        shell.clipboard = clipboard
        shell.copyOnSelectEnabled = true
        shell.bind(driver: driver, surfaceHost: host)

        let window = NSWindow(contentRect: shell.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = shell
        defer { window.close() }

        let rowY = shell.bounds.height - 8
        let down = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: 4, y: rowY), modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 10, clickCount: 1, pressure: 1))
        let drag = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDragged, location: NSPoint(x: 112, y: rowY), modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 11, clickCount: 1, pressure: 1))
        let up = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseUp, location: NSPoint(x: 112, y: rowY), modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 12, clickCount: 1, pressure: 0))

        shell.mouseDown(with: down)
        XCTAssertTrue(window.firstResponder === shell)
        shell.mouseDragged(with: drag)
        shell.mouseUp(with: up)

        try await waitUntilMainActor("auto-copy completed") {
            clipboard.string(forType: .string) == "COPY_ON_SELECT"
        }

        // Disable copy-on-select -> pasteboard stays untouched.
        shell.copyOnSelectEnabled = false
        clipboard.setString("SENTINEL_UNTOUCHED", forType: .string)
        shell.mouseDown(with: down)
        shell.mouseDragged(with: drag)
        shell.mouseUp(with: up)
        XCTAssertEqual(clipboard.string(forType: .string), "SENTINEL_UNTOUCHED")
    }

    func testNormalScreenSelectionIgnoresStaleMouseModeAndOptionBypassesAlternateScreenMouseMode() throws {
        _ = NSApplication.shared
        let host = StubMacTerminalSurfaceHost(frame: NSRect(x: 0, y: 0, width: 720, height: 360))
        host.latestPresentedSnapshot = MacTerminalSnapshotFixture.makeSnapshot(lines: ["CLAUDE_CODE_NORMAL_SCREEN_TEXT"])
        let driver = RecordingMacTerminalSessionDriver()
        driver.state.modes = TerminalModeSnapshot(alternateScreen: false, mouseReportingEnabled: true)

        let shell = SSHShellView(frame: NSRect(x: 0, y: 0, width: 720, height: 360))
        shell.copyOnSelectEnabled = false
        shell.bind(driver: driver, surfaceHost: host)

        let window = NSWindow(contentRect: shell.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = shell
        defer { window.close() }

        let rowY = shell.bounds.height - 8
        let down = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: 4, y: rowY), modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 20, clickCount: 1, pressure: 1))
        let drag = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDragged, location: NSPoint(x: 160, y: rowY), modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 21, clickCount: 1, pressure: 1))
        let up = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseUp, location: NSPoint(x: 160, y: rowY), modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 22, clickCount: 1, pressure: 0))

        shell.mouseDown(with: down)
        shell.mouseDragged(with: drag)
        shell.mouseUp(with: up)
        XCTAssertEqual(driver.anchoredSelections.count, 1, "Normal screen drag must create anchored selection even when mouse mode is on")

        // Alternate screen + Option-drag bypasses remote mouse reporting and selects locally.
        driver.state.modes = TerminalModeSnapshot(alternateScreen: true, mouseReportingEnabled: true)
        let optDown = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: 4, y: rowY), modifierFlags: [.option], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 30, clickCount: 1, pressure: 1))
        let optDrag = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDragged, location: NSPoint(x: 160, y: rowY), modifierFlags: [.option], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 31, clickCount: 1, pressure: 1))
        let optUp = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseUp, location: NSPoint(x: 160, y: rowY), modifierFlags: [.option], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 32, clickCount: 1, pressure: 0))

        shell.mouseDown(with: optDown)
        shell.mouseDragged(with: optDrag)
        shell.mouseUp(with: optUp)
        XCTAssertEqual(driver.anchoredSelections.count, 2)
        let sentMouseCount = driver.sentInputs.filter {
            if case .mouse = $0 { return true }
            return false
        }.count
        XCTAssertEqual(sentMouseCount, 0)
    }

    func testSafeWriteOnlyOSC52PolicyAndEndToEndCoreCallback() async throws {
        _ = NSApplication.shared
        let clipboard = TestInMemoryClipboard()
        let shell = SSHShellView(frame: NSRect(x: 0, y: 0, width: 720, height: 360))
        shell.clipboard = clipboard
        shell.osc52Policy = .allow

        shell.handleOSC52ClipboardCopy(content: Data("OSC52_FROM_CLAUDE".utf8))
        XCTAssertEqual(clipboard.string(forType: .string), "OSC52_FROM_CLAUDE")

        // Oversized payload (> 1 MiB) is rejected safely.
        let oversized = Data(repeating: 0x41, count: SSHShellView.maxOSC52ClipboardBytes + 1)
        shell.handleOSC52ClipboardCopy(content: oversized)
        XCTAssertEqual(clipboard.string(forType: .string), "OSC52_FROM_CLAUDE")

        // Blocking OSC 52 stops clipboard writes.
        shell.osc52Policy = .block
        shell.handleOSC52ClipboardCopy(content: Data("SHOULD_NOT_WRITE".utf8))
        XCTAssertEqual(clipboard.string(forType: .string), "OSC52_FROM_CLAUDE")

        // End-to-end real TerminalSessionCore OSC 52 callback:
        // Default `.confirmToast` stages confirmation without silently touching clipboard;
        // explicit `.allow` writes clipboard while read query '?' remains unconditionally rejected.
        let (promptStream, promptContinuation) = AsyncStream<String>.makeStream()
        shell.osc52ConfirmRequested = { text, _ in promptContinuation.yield(text) }
        let (osc52Stream, osc52Continuation) = AsyncStream<TerminalClipboardRequest>.makeStream()
        let osc52Task = Task { @MainActor in
            for await req in osc52Stream {
                shell.handleOSC52ClipboardCopy(req)
            }
        }
        defer {
            promptContinuation.finish()
            osc52Continuation.finish()
            osc52Task.cancel()
        }
        var callbacks = TerminalSessionPlatformCallbacks()
        callbacks.clipboardCopy = { req in
            osc52Continuation.yield(req)
        }
        let (core, transport, appearance, _, tempDir) = try await makeRealCoreForInputTests(callbacks: callbacks)
        defer {
            Task { await core.detach() }
            removeTemporaryDirectory(tempDir)
        }
        XCTAssertEqual(appearance.osc52Policy, .confirmToast)
        shell.osc52Policy = appearance.osc52Policy
        shell.bind(driver: core)

        let b64Default = Data("NEEDS_CONFIRM_BY_DEFAULT".utf8).base64EncodedString()
        transport.emitOutput("\u{1b}]52;c;\(b64Default)\u{07}")
        let staged = try await nextAirTTYTestEvent(promptStream, "default OSC 52 staged confirmation")
        XCTAssertEqual(staged, "NEEDS_CONFIRM_BY_DEFAULT")
        XCTAssertEqual(clipboard.string(forType: .string), "OSC52_FROM_CLAUDE", "Default confirmToast must never silently overwrite clipboard")

        // Explicit user opt-in to `.allow` writes directly.
        appearance.osc52Policy = .allow
        shell.osc52Policy = .allow
        shell.engineConfigRevision &+= 1
        let allowConfig = SSHTerminalAppearance.presentationBuilder.engineConfiguration(
            revision: shell.engineConfigRevision,
            layout: shell.currentLayout,
            input: shell.appearanceInput
        )
        _ = await core.applyConfiguration(allowConfig)

        let b64One = Data("HELLO_OSC52_STANDARD".utf8).base64EncodedString()
        transport.emitOutput("\u{1b}]52;c;\(b64One)\u{07}")
        try await waitUntilMainActor("OSC 52 standard") { clipboard.string(forType: .string) == "HELLO_OSC52_STANDARD" }

        let b64Two = Data("HELLO_OSC52_EMPTY_TARGET".utf8).base64EncodedString()
        transport.emitOutput("\u{1b}]52;;\(b64Two)\u{1b}\\")
        try await waitUntilMainActor("OSC 52 empty target") { clipboard.string(forType: .string) == "HELLO_OSC52_EMPTY_TARGET" }

        transport.emitOutput("\u{1b}]52;c;?\u{07}")
        try await transport.waitForOutput(in: core)
        XCTAssertEqual(clipboard.string(forType: .string), "HELLO_OSC52_EMPTY_TARGET")
    }

    func testRightClickContextMenuAvailableInMouseModeWithLinkAndLifecycleActions() throws {
        _ = NSApplication.shared
        let host = StubMacTerminalSurfaceHost(frame: NSRect(x: 0, y: 0, width: 720, height: 360))
        host.latestPresentedSnapshot = MacTerminalSnapshotFixture.makeSnapshot(
            lines: ["https://example.com/docs"]
        )
        let driver = RecordingMacTerminalSessionDriver(writable: false)
        driver.state.modes = TerminalModeSnapshot(alternateScreen: false, mouseReportingEnabled: true)

        let shell = SSHShellView(frame: NSRect(x: 0, y: 0, width: 720, height: 360))
        shell.clipboard = TestInMemoryClipboard()
        shell.openSFTPRequested = {}
        shell.sessionCommands = { [MacSessionCommand(.detach) {}, MacSessionCommand(.forgetHistory) {}] }
        shell.bind(driver: driver, surfaceHost: host)

        let window = NSWindow(contentRect: shell.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = shell
        defer { window.close() }

        let rowY = shell.bounds.height - 8
        let rightClick = try XCTUnwrap(NSEvent.mouseEvent(
            with: .rightMouseDown,
            location: NSPoint(x: 40, y: rowY),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 99,
            clickCount: 1,
            pressure: 1
        ))

        let menu = try XCTUnwrap(shell.menu(for: rightClick))
        let titles = menu.items.map(\.title)
        XCTAssertTrue(titles.contains("打开链接"))
        XCTAssertTrue(titles.contains("复制链接地址"))
        XCTAssertTrue(titles.contains("复制"))
        XCTAssertTrue(titles.contains("粘贴"))
        XCTAssertTrue(titles.contains("全选"))
        XCTAssertTrue(titles.contains("重置终端状态"))
        XCTAssertTrue(titles.contains("打开 SFTP 文件管理"))
        XCTAssertTrue(titles.contains("申请控制权"))
        XCTAssertTrue(titles.contains("分离会话（保留后台运行）"))
        XCTAssertTrue(titles.contains("忘记会话…"))
        XCTAssertFalse(titles.contains(where: { $0.contains("Metal") }), "Old Metal renderer toggle must be removed from context menu")
    }
}
