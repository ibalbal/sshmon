import AppKit
import XCTest
import SSHMonCore
@testable import SSHMonApp
@testable import SwiftTerm

@MainActor
final class TerminalRowCacheIdentityTests: XCTestCase {
    private final class InvalidationRecordingTerminalView: TerminalView {
        var recordedInvalidRects: [NSRect] = []

        override func setNeedsDisplay(_ invalidRect: NSRect) {
            recordedInvalidRects.append(invalidRect)
            super.setNeedsDisplay(invalidRect)
        }
    }

    func testScrolledLinesHaveDistinctCacheKeys() {
        _ = NSApplication.shared
        let view = SSHShellView(frame: NSRect(x: 0, y: 0, width: 700, height: 340))
        for i in 0..<200 { view.feed(text: String(format: "line-%04d\r\n", i)) }
        let buffer = view.getTerminal().buffer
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

        // Verify captureCommittedViewport() preserves line identities across displayBuffer
        _ = NSApplication.shared
        let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
        view.feed(text: "alpha\r\nbeta\r\n")
        view.updateDisplay(notifyAccessibility: false)
        guard let committed = view.committedViewport else {
            return XCTFail("Expected committedViewport snapshot")
        }
        let displayBuffer = view.getTerminal().displayBuffer
        for offset in 0..<min(2, committed.lines.count) {
            XCTAssertEqual(
                committed.lines[offset].cacheIdentity,
                displayBuffer.lines[committed.yDisp + offset].cacheIdentity
            )
        }
    }

    func testHistoryScrollbackPartialUpdateCoversShiftedViewportRow() {
        _ = NSApplication.shared
        let view = InvalidationRecordingTerminalView(frame: NSRect(x: 0, y: 0, width: 700, height: 400))
        for i in 0..<50 {
            view.feed(text: String(format: "hist-%03d\r\n", i))
        }
        view.updateDisplay(notifyAccessibility: false)

        let terminal = view.getTerminal()
        let scrollbackRows = 6
        let targetYDisp = max(0, terminal.buffer.yBase - scrollbackRows)
        XCTAssertLessThan(targetYDisp, terminal.buffer.yBase)
        view.scrollTo(row: targetYDisp)

        // Place cursor at active row 2 first and flush so subsequent in-place write only dirties active row 2..2
        // (not the bottom row), while active row 2 is displayed at viewport row `2 + 6 = 8`.
        let activeRow = 2
        terminal.feed(text: "\u{1b}[\(activeRow + 1);1H")
        view.updateDisplay(notifyAccessibility: false)
        XCTAssertEqual(terminal.displayBuffer.yDisp, targetYDisp)

        let viewportRow = activeRow + (terminal.displayBuffer.yBase - terminal.displayBuffer.yDisp)
        XCTAssertLessThan(viewportRow, terminal.rows)

        view.recordedInvalidRects.removeAll()
        terminal.feed(text: "UPDATED_IN_PLACE")
        view.updateDisplay(notifyAccessibility: false)

        let expectedLineOriginY = view.bounds.height - CGFloat(viewportRow + 1) * view.rowHeight
        let targetRowBand = NSRect(x: 0, y: expectedLineOriginY, width: view.bounds.width, height: view.rowHeight)
        let covered = view.recordedInvalidRects.contains { $0.contains(targetRowBand.intersection(view.bounds)) }
        XCTAssertTrue(covered, "Expected invalidated rects \(view.recordedInvalidRects) to cover shifted viewport row band \(targetRowBand)")
    }

    func testCancelledStreamQuietTaskDeferDoesNotClearReplacementTaskReference() async throws {
        _ = NSApplication.shared
        let session = SSHTerminalSession(
            instanceNumber: 1,
            server: ServerDefinition(name: "test-mac", host: "demo.invalid"),
            isDemo: true,
            presenter: AuthenticationPresenter()
        )
        let largeChunk = String(repeating: "x", count: 800) + "\r\n"

        // 1. Trigger first streamQuietTask
        session.terminal.feed(text: largeChunk)
        session.terminal.outputActivityReceived?(largeChunk.utf8.count, false)
        XCTAssertNotNil(session.streamQuietTask)

        // 2. Immediately cancel via OSC 133 prompt reset and start a replacement streamQuietTask
        // BEFORE the cancelled task's defer runs on the MainActor executor
        session.terminal.getTerminal().feed(text: "\u{1b}]133;A\u{07}")
        XCTAssertNil(session.streamQuietTask)

        session.terminal.feed(text: largeChunk)
        session.terminal.outputActivityReceived?(largeChunk.utf8.count, false)
        XCTAssertNotNil(session.streamQuietTask, "Replacement streamQuietTask must be created")

        // 3. Yield to MainActor so the first cancelled task wakes from Task.sleep and executes its defer block
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertNotNil(session.streamQuietTask, "Cancelled streamQuietTask defer must NOT wipe out the replacement task")
        session.stop()
    }
}
