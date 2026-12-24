import AppKit
import Foundation
@testable import SSHMonCore
@testable import SwiftTerm
import XCTest
@testable import SSHMonApp

@MainActor
final class TerminalTabsAndInputMethodTests: XCTestCase {
    func testChineseInputMethodMarkedTextLifecycleAndKittySafety() async throws {
        _ = NSApplication.shared
        let (core, transport, _, _, tempDir) = try await makeRealCoreForInputTests()
        defer {
            Task { await core.detach() }
            removeTemporaryDirectory(tempDir)
        }

        let host = StubMacTerminalSurfaceHost(frame: NSRect(x: 0, y: 0, width: 680, height: 320))
        let anchorRect = TerminalRect(x: 144, y: 0, width: 8, height: 16)
        host.latestPresentedSnapshot = MacTerminalSnapshotFixture.makeSnapshot(
            lines: ["> 你好世界测试输入 "],
            inputAnchor: TerminalInputAnchor(col: 18, bufferRow: 0, viewportRow: 0, isPendingWrap: false, isCursorVisible: false),
            insertionPointRect: anchorRect
        )

        let shell = SSHShellView(frame: NSRect(x: 0, y: 0, width: 680, height: 320))
        shell.bind(driver: core, surfaceHost: host)

        let window = NSWindow(
            contentRect: NSRect(x: 60, y: 60, width: 680, height: 320),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = shell
        defer { window.close() }

        // Enable Kitty keyboard mode and verify marked text stays purely in presentation until commit.
        transport.emitOutput("\u{1b}[>1u")
        try await transport.waitForOutput(in: core)
        transport.resetWrites()

        XCTAssertFalse(shell.hasMarkedText())
        shell.setMarkedText("ni hao", selectedRange: NSRange(location: 6, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(shell.hasMarkedText())
        XCTAssertEqual(shell.markedRange(), NSRange(location: 0, length: 6))
        XCTAssertEqual(host.latestIMEComposition?.text, "ni hao")
        await core.waitUntilParserIdle()
        XCTAssertTrue(transport.writtenPayloads.isEmpty)

        shell.unmarkText()
        XCTAssertFalse(shell.hasMarkedText())
        XCTAssertEqual(shell.markedRange().location, NSNotFound)
        XCTAssertNil(host.latestIMEComposition)

        // Committing NSAttributedString via insertText clears marked state and writes UTF-8 once.
        shell.setMarkedText(NSAttributedString(string: "zhong wen"), selectedRange: NSRange(location: 9, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(shell.hasMarkedText())
        shell.insertText(NSAttributedString(string: "中文"), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertFalse(shell.hasMarkedText())
        XCTAssertNil(host.latestIMEComposition)

        await core.waitUntilParserIdle()
        let committed = transport.writtenPayloads.map { String(decoding: $0, as: UTF8.self) }.joined()
        XCTAssertEqual(committed, "中文")

        // Verify characterIndex(for:) resolves against TerminalPresentedSnapshot without live Terminal.
        let topRowLocal = NSPoint(x: 20, y: shell.bounds.height - 8)
        let screenPoint = window.convertPoint(toScreen: shell.convert(topRowLocal, to: nil))
        let utf16Idx = shell.characterIndex(for: screenPoint)
        XCTAssertNotEqual(utf16Idx, NSNotFound)
    }

    func testContextMenuTabAndConnectionActionsInvokeWiredCallbacks() throws {
        _ = NSApplication.shared
        let driver = RecordingMacTerminalSessionDriver()
        let shell = SSHShellView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        shell.clipboard = TestInMemoryClipboard()
        shell.bind(driver: driver)

        var didRequestNewTabInDir = false
        var didInvokeConnectionAction = false
        shell.newTabInCurrentDirectoryRequested = { didRequestNewTabInDir = true }
        shell.connectionMenuAction = { ("断开 SSH", { didInvokeConnectionAction = true }) }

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
        let menu = try XCTUnwrap(shell.menu(for: rightClick))
        let titles = menu.items.map(\.title)
        XCTAssertTrue(titles.contains("在当前路径新开标签页"))
        XCTAssertTrue(titles.contains("断开 SSH"))

        let newTabItem = try XCTUnwrap(menu.items.first(where: { $0.title == "在当前路径新开标签页" }))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(newTabItem.action), to: newTabItem.target, from: newTabItem))
        XCTAssertTrue(didRequestNewTabInDir)

        let disconnectItem = try XCTUnwrap(menu.items.first(where: { $0.title == "断开 SSH" }))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(disconnectItem.action), to: disconnectItem.target, from: disconnectItem))
        XCTAssertTrue(didInvokeConnectionAction)

        shell.connectionMenuAction = { ("重新连接", {}) }
        let reconnectMenu = try XCTUnwrap(shell.menu(for: rightClick))
        XCTAssertTrue(reconnectMenu.items.map(\.title).contains("重新连接"))
    }
}
