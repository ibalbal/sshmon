import AppKit
import XCTest
import SSHMonCore
@testable import SSHMonSSHMac
@testable import SSHMonApp
@testable import SwiftTerm

private final class RowCacheDummyTerminalDelegate: TerminalDelegate {
    func send(source: Terminal, data: ArraySlice<UInt8>) {}
}

@MainActor
final class TerminalRowCacheIdentityTests: XCTestCase {
    func testScrolledLinesHaveDistinctCacheKeys() {
        let term = Terminal(delegate: RowCacheDummyTerminalDelegate(), options: TerminalOptions(cols: 80, rows: 24, scrollback: 1000))
        for i in 0..<200 { term.feed(text: String(format: "line-%04d\r\n", i)) }
        let buffer = term.buffer
        var seen: [String: String] = [:], collisions: [String] = []
        for idx in 0..<buffer.lines.count {
            let line = buffer.lines[idx]
            let text = line.translateToString(trimRight: true)
            guard !text.isEmpty else { continue }
            let key = "\(line.cacheIdentity.hashValue)#\(line.renderVersion)"
            if let other = seen[key], other != text { collisions.append("\(other) <-> \(text)") }
            seen[key] = text
        }
        XCTAssertTrue(collisions.isEmpty, "\(collisions.prefix(5))")
    }

    func testSnapshotPreservesIdentityWhileCopyAndClearAllocateFreshIdentity() {
        let original = BufferLine(cols: 40)
        original.isWrapped = true
        let initialID = original.cacheIdentity
        let initialVersion = original.renderVersion

        let snapshot = BufferLine(snapshotOf: original)
        XCTAssertEqual(snapshot.cacheIdentity, initialID, "Committed viewport snapshot must share cacheIdentity")
        XCTAssertEqual(snapshot.renderVersion, initialVersion)

        let cloned = BufferLine(from: original)
        XCTAssertNotEqual(cloned.cacheIdentity, initialID, "BufferLine(from:) must allocate a distinct cacheIdentity")

        original.clear(with: CharData.defaultAttr)
        XCTAssertNotEqual(original.cacheIdentity, initialID, "BufferLine.clear(with:) must allocate a distinct cacheIdentity")
    }

    func testReflowWiderPreservesWrappedScrollbackLines() {
        let term = Terminal(delegate: RowCacheDummyTerminalDelegate(), options: TerminalOptions(cols: 40, rows: 10, scrollback: 1000))

        // Line 0 is intentionally short ("hi"), followed by many >40-char wrapped lines in scrollback.
        term.feed(text: "hi\r\n")
        for i in 0..<30 {
            let payload = String(format: "ROW-%02d:ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-END", i)
            term.feed(text: payload + "\r\n")
        }

        // Widening triggers `Buffer.reflowWider` -> `getLinesToRemove`.
        term.resize(cols: 80, rows: 10)
        let buffer = term.buffer
        var joinedLines: [String] = []
        for idx in 0..<buffer.lines.count {
            joinedLines.append(buffer.lines[idx].translateToString(trimRight: true))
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
        let term = Terminal(delegate: RowCacheDummyTerminalDelegate(), options: TerminalOptions(cols: 80, rows: 12, scrollback: 500))
        for i in 0..<300 {
            term.feed(text: String(format: "\u{1b}[41mLINE-%04d-FILL-BACKGROUND\u{1b}[0m\r\n", i))
        }

        let targetYDisp = 20
        term.buffer.yDisp = targetYDisp
        let historyIDBefore = term.buffer.lines[targetYDisp].cacheIdentity
        let activeIDBefore = term.buffer.lines[term.buffer.yBase].cacheIdentity

        // Cross-feed DEC 2026 frame while scrolled deep into history must preserve cache identities
        term.feed(text: "\u{1b}[?2026h\u{1b}[H\u{1b}[2KActive-Mutated")
        XCTAssertTrue(term.isSynchronizedOutputActive)
        XCTAssertEqual(term.displayBuffer.lines[targetYDisp].cacheIdentity, historyIDBefore)
        XCTAssertEqual(term.displayBuffer.lines[term.buffer.yBase].cacheIdentity, activeIDBefore)
        term.feed(text: "\u{1b}[?2026l")

        // Single-chunk DEC 2026 single-row edit at latest viewport must NOT force a full-screen 0..<rows update range
        term.buffer.yDisp = term.buffer.yBase
        term.feed(text: "\u{1b}[2;1H")
        term.clearUpdateRange()
        term.feed(text: "\u{1b}[?2026h\r\u{1b}[2KTypedChar\u{1b}[?2026l")
        let range = try XCTUnwrap(term.getUpdateRange())
        XCTAssertEqual(range.startY, 1)
        XCTAssertEqual(range.endY, 1, "Self-contained same-feed DEC 2026 edit should preserve narrow dirty row range")
    }
}
