import AppKit
import XCTest
import SSHMonCore
@testable import SSHMonSSHMac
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
            appearanceStore: makeTestAppearanceStore()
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

    func testReflowWiderPreservesWrappedScrollbackLines() {
        _ = NSApplication.shared
        let view = SSHShellView(frame: NSRect(x: 0, y: 0, width: 340, height: 220))
        let term = view.getTerminal()
        term.resize(cols: 40, rows: 10)

        // Line 0 is intentionally short ("hi"), followed by many >40-char wrapped lines in scrollback.
        view.feed(text: "hi\r\n")
        for i in 0..<30 {
            let payload = String(format: "ROW-%02d:ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-END", i)
            view.feed(text: payload + "\r\n")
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

    func testScrolledUpDEC2026PreservesCacheIdentityAndViewportBounds() throws {
        _ = NSApplication.shared
        // Choose height that leaves a visible remainder strip at the bottom (not an exact multiple of rowHeight)
        let probeView = SSHShellView(frame: NSRect(x: 0, y: 0, width: 700, height: 300))
        let cellH = probeView.rowHeight
        let exactRows = 12
        let remainderGap = max(6, floor(cellH * 0.6))
        let view = SSHShellView(frame: NSRect(x: 0, y: 0, width: 700, height: CGFloat(exactRows) * cellH + remainderGap))
        SSHTerminalAppearance.apply(to: view, isDark: true)
        let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.contentView = view
        defer { window.close() }

        for i in 0..<300 {
            view.feed(text: String(format: "\u{1b}[41mLINE-%04d-FILL-BACKGROUND\u{1b}[0m\r\n", i))
        }
        view.updateDisplay(notifyAccessibility: false)

        let term = view.getTerminal()
        let targetYDisp = 20
        view.scrollTo(row: targetYDisp)
        let historyIDBefore = term.buffer.lines[targetYDisp].cacheIdentity
        let activeIDBefore = term.buffer.lines[term.buffer.yBase].cacheIdentity

        // Cross-feed DEC 2026 frame while scrolled deep into history must preserve cache identities
        view.feed(text: "\u{1b}[?2026h\u{1b}[H\u{1b}[2KActive-Mutated")
        XCTAssertTrue(term.isSynchronizedOutputActive)
        XCTAssertEqual(term.displayBuffer.lines[targetYDisp].cacheIdentity, historyIDBefore)
        XCTAssertEqual(term.displayBuffer.lines[term.displayBuffer.yBase].cacheIdentity, activeIDBefore)
        view.feed(text: "\u{1b}[?2026l")

        // Verify bottom remainder gap below `exactRows` has NO out-of-viewport row (`yDisp + rows`) drawn into it
        let outOfViewportRow = targetYDisp + exactRows
        if outOfViewportRow < term.buffer.lines.count {
            let brightCell = CharData(attribute: Attribute(fg: .defaultInvertedColor, bg: .trueColor(red: 245, green: 245, blue: 245), style: .inverse), scalar: UnicodeScalar(0x2588)!, size: 1)
            term.buffer.lines[outOfViewportRow].fill(with: brightCell)
        }
        view.needsDisplay = true
        view.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        // Backing bitmaps use pixels and a top-down origin. Choose the sample in
        // view points, then convert using the bitmap's actual backing scale.
        let gapPointY = view.bounds.height - 2
        if gapPointY >= CGFloat(exactRows) * cellH + 2 {
            let scaleX = CGFloat(rep.pixelsWide) / view.bounds.width
            let scaleY = CGFloat(rep.pixelsHigh) / view.bounds.height
            let pixel = try XCTUnwrap(rep.colorAt(
                x: Int(20 * scaleX), y: Int(gapPointY * scaleY)
            )?.usingColorSpace(.sRGB))
            let expectedBg = try XCTUnwrap(view.nativeBackgroundColor.usingColorSpace(.sRGB))
            XCTAssertGreaterThan(pixel.alphaComponent, 0.95)
            XCTAssertLessThan(
                abs(pixel.redComponent - expectedBg.redComponent)
                    + abs(pixel.greenComponent - expectedBg.greenComponent)
                    + abs(pixel.blueComponent - expectedBg.blueComponent),
                0.08,
                "Scrolled-up terminal must fill bottom remainder strip with solid background, never out-of-viewport row (yDisp + rows)"
            )
        }

        // Single-chunk DEC 2026 single-row edit at latest viewport must NOT force a full-screen 0..<rows update range
        view.scrollTo(row: term.buffer.yBase)
        term.feed(text: "\u{1b}[2;1H")
        view.updateDisplay(notifyAccessibility: false)
        term.clearUpdateRange()
        term.feed(text: "\u{1b}[?2026h\r\u{1b}[2KTypedChar\u{1b}[?2026l")
        let range = try XCTUnwrap(term.getUpdateRange())
        XCTAssertEqual(range.startY, 1)
        XCTAssertEqual(range.endY, 1, "Self-contained same-feed DEC 2026 edit should preserve narrow dirty row range")
    }

    func testHighRTTHiddenCursorInlineEraseFlushesImmediatelyAndScrollToCancelsPendingDisplay() {
        _ = NSApplication.shared
        let view = SSHShellView(frame: NSRect(x: 0, y: 0, width: 700, height: 340))
        for i in 0..<80 {
            view.feed(text: "hist-\(i)\r\n")
        }
        view.feed(text: "\u{1b}[?25l\u{1b}[5;1H❯ ")
        view.updateDisplay(notifyAccessibility: false)

        // Simulate 200ms remote SSH RTT (> old 85ms cutoff) + hidden cursor + 3-row CSI 2K inline prompt redraw
        let now = DispatchTime.now().uptimeNanoseconds
        view.getTerminal().lastUserInputNanoseconds = now - 200_000_000
        view.feed(text: "\u{1b}[5;1H\u{1b}[2K───\r\n\u{1b}[2K❯ hello\r\n\u{1b}[2K───")
        XCTAssertFalse(
            view.pendingDisplay,
            "Interactive echo arriving 200ms after keypress with hidden cursor and 3-row inline erase must flush immediately"
        )

        // Simulate background destructive erase scheduling a pending displayWorkItem, then user scrolls up
        view.getTerminal().lastUserInputNanoseconds = 0
        view.feed(text: "\u{1b}[2J")
        XCTAssertTrue(view.pendingDisplay)
        XCTAssertNotNil(view.displayWorkItem)

        view.scrollTo(row: 10)
        XCTAssertFalse(view.pendingDisplay, "scrollTo must cancel pending displayWorkItem immediately")
        XCTAssertNil(view.displayWorkItem)
        XCTAssertEqual(view.getTerminal().displayBuffer.yDisp, 10)
    }
}
