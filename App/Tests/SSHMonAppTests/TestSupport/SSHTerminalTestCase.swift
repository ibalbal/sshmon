import AppKit
import SSHMonCore
import XCTest
@testable import SwiftTerm
@testable import SSHMonApp

/// Shared helpers for the terminal XCTestCase suites split out of the former `SSHTerminalTests`.
/// Contains no test methods itself, so XCTest runs zero cases for this base class.
class SSHTerminalTestCase: XCTestCase {
    @MainActor
    func topVisibleDisplayBufferLine(_ terminal: SSHShellView, in window: NSWindow) async throws -> String {
        let topPoint = NSPoint(x: 16, y: terminal.frame.height - max(2, terminal.rowHeight * 0.5))
        let tripleClick = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: topPoint,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 3,
            pressure: 1
        ))
        let savedReporting = terminal.allowMouseReporting
        terminal.allowMouseReporting = false
        defer {
            terminal.allowMouseReporting = savedReporting
            terminal.selectNone()
        }
        terminal.mouseDown(with: tripleClick)
        let text = await terminal.driver?.selectedText() ?? ""
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @MainActor func settle(_ presentation: ServerDetailPresentation) async throws {
        for _ in 0..<80 {
            if !presentation.isAnimating { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Window/column transition did not settle")
    }

    @MainActor func buffer(_ terminal: SSHShellView) async -> String {
        guard let driver = terminal.driver else { return "" }
        return await driver.screenText(range: TerminalTextRange(startRow: 0, startCol: 0, endRow: Int.max, endCol: Int.max))
    }
}
