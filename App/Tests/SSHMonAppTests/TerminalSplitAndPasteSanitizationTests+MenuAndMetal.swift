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
        shell.detachSessionRequested = { actionsFired.append("detach") }
        shell.forgetSessionRequested = { actionsFired.append("forget") }
        shell.clearRequested = { actionsFired.append("clear") }
        shell.fontAdjustment = { actionsFired.append("zoom:\(Int($0))") }
        shell.resetFontRequested = { actionsFired.append("zoomReset") }
        shell.reconnectRequested = { actionsFired.append("reconnect") }
        shell.canReconnectProvider = { true }
        shell.canSplitProvider = { true }
        shell.hasSplitsProvider = { true }

        XCTAssertTrue(shell.validateUserInterfaceItem(MockMenuItem(action: #selector(SSHShellView.sshmonSplitRight(_:)))))
        XCTAssertTrue(shell.validateUserInterfaceItem(MockMenuItem(action: #selector(SSHShellView.sshmonSplitDown(_:)))))
        XCTAssertTrue(shell.validateUserInterfaceItem(MockMenuItem(action: #selector(SSHShellView.sshmonClearScrollback(_:)))))
        XCTAssertTrue(shell.validateUserInterfaceItem(MockMenuItem(action: #selector(SSHShellView.sshmonZoomIn(_:)))))
        XCTAssertTrue(shell.validateUserInterfaceItem(MockMenuItem(action: #selector(SSHShellView.sshmonZoomOut(_:)))))
        XCTAssertTrue(shell.validateUserInterfaceItem(MockMenuItem(action: #selector(SSHShellView.sshmonZoomReset(_:)))))
        XCTAssertTrue(shell.validateUserInterfaceItem(MockMenuItem(action: #selector(SSHShellView.sshmonReconnectSession(_:)))))
        XCTAssertTrue(shell.validateUserInterfaceItem(MockMenuItem(action: #selector(SSHShellView.sshmonDetachSession(_:)))))
        XCTAssertTrue(shell.validateUserInterfaceItem(MockMenuItem(action: #selector(SSHShellView.sshmonForgetSession(_:)))))
        XCTAssertTrue(shell.validateUserInterfaceItem(MockMenuItem(action: #selector(SSHShellView.sshmonRequestControl(_:)))))

        shell.sshmonZoomIn(nil)
        shell.sshmonZoomOut(nil)
        shell.sshmonZoomReset(nil)
        shell.sshmonSplitRight(nil)
        shell.sshmonSplitDown(nil)
        shell.sshmonDetachSession(nil)
        shell.sshmonForgetSession(nil)
        shell.sshmonRequestControl(nil)

        try await waitUntilMainActor("requestControl invoked on driver") { driver.requestControlCount == 1 }
        XCTAssertEqual(actionsFired, ["zoom:1", "zoom:-1", "zoomReset", "splitRight", "splitDown", "detach", "forget"])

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
