import AppKit
import Foundation
@testable import SSHMonCore
@testable import SwiftTerm
import XCTest
@testable import SSHMonApp

extension TerminalSplitAndPasteSanitizationTests {
    private final class MockMenuItem: NSObject, NSValidatedUserInterfaceItem {
        let action: Selector?
        let tag: Int

        init(action: Selector?, tag: Int = 0) {
            self.action = action
            self.tag = tag
        }
    }

    func testResponderChainSelectorsContextMenuAlignmentAndRemovalOfMetalToggle() async throws {
        _ = NSApplication.shared
        let driver = RecordingMacTerminalSessionDriver(writable: false)
        let shell = SSHShellView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        shell.clipboard = TestInMemoryClipboard()
        shell.bind(driver: driver)

        var actionsFired: [String] = []
        shell.splitRightRequested = { actionsFired.append("splitRight") }
        shell.splitDownRequested = { actionsFired.append("splitDown") }
        shell.closeSplitPaneRequested = { actionsFired.append("closeSplit") }
        shell.closeTabRequested = { actionsFired.append("closeTab") }
        shell.sessionCommands = {
            [MacSessionCommand(.detach) { actionsFired.append("detach") },
             MacSessionCommand(.forgetHistory) { actionsFired.append("forget") }]
        }
        shell.clearRequested = { actionsFired.append("clear") }
        shell.fontAdjustment = { actionsFired.append("zoom:\(Int($0))") }
        shell.resetFontRequested = { actionsFired.append("zoomReset") }
        shell.canSplitProvider = { true }
        shell.hasSplitsProvider = { true }

        XCTAssertTrue(shell.validateUserInterfaceItem(MockMenuItem(action: #selector(SSHShellView.sshmonSplitRight(_:)))))
        XCTAssertTrue(shell.validateUserInterfaceItem(MockMenuItem(action: #selector(SSHShellView.sshmonSplitDown(_:)))))
        XCTAssertTrue(shell.validateUserInterfaceItem(MockMenuItem(action: #selector(SSHShellView.sshmonClearScrollback(_:)))))
        XCTAssertTrue(shell.validateUserInterfaceItem(MockMenuItem(action: #selector(SSHShellView.sshmonZoomIn(_:)))))
        XCTAssertTrue(shell.validateUserInterfaceItem(MockMenuItem(action: #selector(SSHShellView.sshmonZoomOut(_:)))))
        XCTAssertTrue(shell.validateUserInterfaceItem(MockMenuItem(action: #selector(SSHShellView.sshmonZoomReset(_:)))))
        let reconnect = NSMenuItem(title: "接回", action: #selector(SSHShellView.sshmonReconnectSession(_:)), keyEquivalent: "r")
        XCTAssertFalse(shell.validateUserInterfaceItem(reconnect))
        let lifecycle = shell.sessionCommands
        shell.sessionCommands = { [MacSessionCommand(.reconnectNew) { actionsFired.append("new") }] }
        XCTAssertTrue(shell.validateUserInterfaceItem(reconnect))
        XCTAssertEqual(reconnect.title, AppLanguageStore.shared.tr("新建 Shell"))
        shell.sshmonReconnectSession(reconnect)
        shell.sessionCommands = lifecycle
        XCTAssertTrue(shell.validateUserInterfaceItem(MockMenuItem(action: #selector(SSHShellView.sshmonRequestControl(_:)))))

        shell.sshmonZoomIn(nil)
        shell.sshmonZoomOut(nil)
        shell.sshmonZoomReset(nil)
        shell.sshmonSplitRight(nil)
        shell.sshmonSplitDown(nil)
        for command in shell.sessionCommands() {
            let item = command.item()
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
        }
        shell.sshmonRequestControl(nil)

        try await waitUntilMainActor("requestControl invoked on driver") { driver.requestControlCount == 1 }
        XCTAssertEqual(actionsFired, ["new", "zoom:1", "zoom:-1", "zoomReset", "splitRight", "splitDown", "detach", "forget"])

        let click = try XCTUnwrap(NSEvent.mouseEvent(
            with: .rightMouseDown,
            location: NSPoint(x: 20, y: 20),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        ))
        let menu = try XCTUnwrap(shell.menu(for: click))
        let titles = menu.items.map(\.title)
        XCTAssertTrue(titles.contains("向右分屏"))
        XCTAssertTrue(titles.contains("向下分屏"))
        XCTAssertTrue(titles.contains("关闭当前分屏"))
        XCTAssertTrue(titles.contains("申请控制权"))
        XCTAssertTrue(titles.contains("分离会话（保留后台运行）"))
        XCTAssertTrue(titles.contains("忘记会话…"))
        XCTAssertFalse(titles.contains(where: { $0.contains("Metal") }), "Legacy Metal renderer toggle must be deleted")
    }
}
