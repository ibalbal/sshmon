import AppKit
import XCTest
import SSHMonCore
@testable import SSHMonSSHMac
@testable import SSHMonApp
@testable import SwiftTerm

@MainActor
final class TerminalRowCacheIdentityTests: XCTestCase {
    func testScrolledLinesHaveDistinctCacheKeys() {
        let term = TerminalStateGuard(options: TerminalOptions(cols: 80, rows: 24, scrollback: 1000))
        for i in 0..<200 { feedIntoStateGuard(term, text: String(format: "line-%04d\r\n", i)) }
        let rows = term.readContent { terminal in
            let lines = terminal.buffer.lines
            return (0..<lines.count).map { index in
                let line = lines[index]
                return ("\(line.cacheIdentity.hashValue)#\(line.renderVersion)", line.translateToString(trimRight: true))
            }
        }
        var seen: [String: String] = [:], collisions: [String] = []
        for (key, text) in rows {
            guard !text.isEmpty else { continue }
            if let other = seen[key], other != text { collisions.append("\(other) <-> \(text)") }
            seen[key] = text
        }
        XCTAssertTrue(collisions.isEmpty, "\(collisions.prefix(5))")
    }

    func testCopyAndClearAllocateFreshIdentity() {
        let original = BufferLine(cols: 40)
        original.isWrapped = true
        let initialID = original.cacheIdentity
        let cloned = BufferLine(from: original)
        XCTAssertNotEqual(cloned.cacheIdentity, initialID, "BufferLine(from:) must allocate a distinct cacheIdentity")

        original.clear(with: CharData.defaultAttr)
        XCTAssertNotEqual(original.cacheIdentity, initialID, "BufferLine.clear(with:) must allocate a distinct cacheIdentity")
    }

    func testReflowWiderPreservesWrappedScrollbackLines() {
        let term = TerminalStateGuard(options: TerminalOptions(cols: 40, rows: 10, scrollback: 1000))

        // Line 0 is intentionally short ("hi"), followed by many >40-char wrapped lines in scrollback.
        feedIntoStateGuard(term, text: "hi\r\n")
        for i in 0..<30 {
            let payload = String(format: "ROW-%02d:ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-END", i)
            feedIntoStateGuard(term, text: payload + "\r\n")
        }

        // Widening triggers `Buffer.reflowWider` -> `getLinesToRemove`.
        term.withLock { $0.resize(cols: 80, rows: 10) }
        let joinedLines = term.readContent { terminal in
            let lines = terminal.buffer.lines
            return (0..<lines.count).map { lines[$0].translateToString(trimRight: true) }
        }
        let allText = joinedLines.joined(separator: "\n")
        for i in 0..<25 {
            let expected = String(format: "ROW-%02d:ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-END", i)
            XCTAssertTrue(
                allText.contains(expected),
                "Widening scrollback must preserve wrapped line \(i) intact without overwriting columns (expected \(expected))"
            )
        }
    }

    func testScrolledUpDEC2026PreservesCacheIdentityAndNarrowDirtyRange() throws {
        let term = TerminalStateGuard(options: TerminalOptions(cols: 80, rows: 12, scrollback: 500))
        for i in 0..<300 {
            feedIntoStateGuard(term, text: String(format: "\u{1b}[41mLINE-%04d-FILL-BACKGROUND\u{1b}[0m\r\n", i))
        }

        let targetYDisp = 20
        term.withLock { $0.setViewYDisp(targetYDisp) }
        let historyIDBefore = term.readContent { $0.buffer.lines[targetYDisp].cacheIdentity }
        let activeIDBefore = term.readContent { $0.buffer.lines[$0.buffer.yBase].cacheIdentity }

        // Cross-feed DEC 2026 frame while scrolled deep into history must preserve cache identities
        feedIntoStateGuard(term, text: "\u{1b}[?2026h\u{1b}[H\u{1b}[2KActive-Mutated")
        XCTAssertTrue(term.synchronizedOutputDeadline != nil)
        XCTAssertEqual(term.readContent { $0.displayBuffer.lines[targetYDisp].cacheIdentity }, historyIDBefore)
        XCTAssertEqual(term.readContent { $0.displayBuffer.lines[$0.buffer.yBase].cacheIdentity }, activeIDBefore)
        feedIntoStateGuard(term, text: "\u{1b}[?2026l")

        // Single-chunk DEC 2026 single-row edit at latest viewport must NOT force a full-screen 0..<rows update range
        _ = term.scroll(.toBottom)
        feedIntoStateGuard(term, text: "\u{1b}[2;1H")
        let range = try XCTUnwrap(term.withLock {
            $0.clearUpdateRange()
            $0.feed(text: "\u{1b}[?2026h\r\u{1b}[2KTypedChar\u{1b}[?2026l")
            return $0.getUpdateRange()
        })
        XCTAssertEqual(range.startY, 1)
        XCTAssertEqual(range.endY, 1, "Self-contained same-feed DEC 2026 edit should preserve narrow dirty row range")
    }
}
