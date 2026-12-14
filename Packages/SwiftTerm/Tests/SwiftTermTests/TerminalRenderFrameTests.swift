import XCTest
import os
@testable import SwiftTerm

final class TerminalRenderFrameTests: XCTestCase {
    func testGenerationCoversCellMetadataAndRecycledRows() {
        let row = BufferLine(cols: 10)
        let cell = CharData(attribute: .init(fg: .ansi256(code: 1), bg: .defaultColor, style: []), code: 65)
        func assertWrite(_ body: () -> Void, line: UInt = #line) {
            let previous = row.contentGeneration
            body()
            XCTAssertGreaterThan(row.contentGeneration, previous, line: line)
        }
        assertWrite { row[0] = cell }
        assertWrite { row.insertCells(pos: 0, n: 1, rightMargin: 9, fillData: .Null) }
        assertWrite { row.deleteCells(pos: 0, n: 1, rightMargin: 9, fillData: .Null) }
        assertWrite { row.replaceCells(start: 0, end: 3, fillData: .Null) }
        assertWrite { row.resize(cols: 12, fillData: .Null) }
        assertWrite { row.fill(with: cell, atCol: 2, len: 2) }
        assertWrite { row.fill(with: cell) }
        assertWrite { row.copyFrom(BufferLine(cols: 8), srcCol: 0, dstCol: 0, len: 4) }
        assertWrite { row.copyFrom(line: BufferLine(cols: 10)) }
        assertWrite { row.isWrapped = true }
        assertWrite { row.renderMode = .doubledTop }
        assertWrite { row.semanticMarkers = [.init(kind: .promptStart, blockID: 1, col: 0)] }
        assertWrite { row.loadCells { $0[0] = cell } }
        assertWrite { row.clear(with: CharData.defaultAttr) }
        let ring = CircularBufferLineList(maxLength: 1)
        ring.push(row)
        assertWrite { ring.recycle(clearAttribute: CharData.defaultAttr) }
        XCTAssertNil(row.semanticMarkers)
    }

    func testGenerationRangesRemainDisjointAcrossHeavyEditsAndReflow() {
        let first = BufferLine(cols: 1)
        let second = BufferLine(cols: 1)
        var issued: Set<UInt64> = [first.contentGeneration, second.contentGeneration]
        for i in 0..<10_000 {
            let row = i.isMultiple(of: 2) ? first : second
            let previous = row.contentGeneration
            row[0] = CharData(attribute: .empty, code: Int32(i))
            XCTAssertGreaterThan(row.contentGeneration, previous)
            XCTAssertTrue(issued.insert(row.contentGeneration).inserted)
        }

        let state = TerminalStateGuard(options: .init(cols: 12, rows: 4))
        let source = TerminalRenderSource(state: state)
        var frame = TerminalRenderFrame()
        state.withLock { $0.feed(text: "abcdefghijklmnop") }
        XCTAssertTrue(source.copyFrame(into: &frame))
        for width in [8, 16] {
            let old = Set(frame.lines.map(\.identity))
            state.withLock { $0.resize(cols: width, rows: 4) }
            XCTAssertTrue(source.copyFrame(into: &frame))
            XCTAssertTrue(frame.lines.allSatisfy { !old.contains($0.identity) && $0.cells.count == width })
            XCTAssertTrue(frame.lines.contains { $0.cells.contains { $0.code == 112 } })
            XCTAssertFalse(source.copyFrame(into: &frame))
        }
    }

    func testOnlyChangedRowsAreCopiedAndFramesAreIndependent() {
        let state = TerminalStateGuard(options: .init(cols: 24, rows: 4))
        let source = TerminalRenderSource(state: state)
        var frame = TerminalRenderFrame()
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.dirtyLines, IndexSet(0..<4))
        let initial = frame.lines
        XCTAssertFalse(source.copyFrame(into: &frame))
        XCTAssertTrue(frame.dirtyLines.isEmpty)

        state.withLock { $0.feed(text: "\u{1b}[2;1H\u{1b}]133;A\u{7}\u{1b}]8;;https://t.co\u{7}X\u{1b}]8;;\u{7}😀") }
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.dirtyLines, [1])
        XCTAssertEqual(initial[1].cells[0].code, 0)
        XCTAssertEqual(frame.lines[1].semanticMark, .promptStart)
        XCTAssertEqual(frame.lines[1].hyperlinks[0], ";https://t.co")
        XCTAssertEqual(frame.lines[1].graphemes[1], "😀")
        XCTAssertNotEqual(frame.lines[1].identity, initial[1].identity)
        for i in [0, 2, 3] {
            XCTAssertEqual(frame.lines[i].identity, initial[i].identity)
            let old = initial[i].cells
            old.withUnsafeBufferPointer { lhs in
                frame.lines[i].cells.withUnsafeBufferPointer { rhs in
                    XCTAssertEqual(lhs.baseAddress, rhs.baseAddress)
                }
            }
        }
        state.withLock { $0.feed(text: "\u{1b}[?25l\u{1b}[?5h\u{1b}[?12h\u{1b}[6 q") }
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertTrue(frame.dirtyLines.isEmpty)
        XCTAssertNil(frame.cursor)
        XCTAssertTrue(frame.modes.reverseVideo)
        XCTAssertTrue(frame.modes.cursorBlink)
        XCTAssertEqual(frame.modes.cursorStyle, .steadyBar)
        state.withLock { $0.feed(text: "\u{1b}[2K") }
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.dirtyLines, [1])
        XCTAssertTrue(frame.lines[1].graphemes.isEmpty)
    }

    @MainActor
    func testMovingViewportReusesOverlapAndIncludesBothMargins() {
        let state = TerminalStateGuard(options: .init(cols: 10, rows: 3))
        state.withLock { $0.feed(text: "0\r\n1\r\n2\r\n3\r\n4\r\n5\r\n6") }
        let source = TerminalRenderSource(state: state)
        var frame = TerminalRenderFrame()
        state.scroll(.toLine(2))
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.firstLineAbsoluteIndex, 1)
        XCTAssertEqual(frame.lines.map { $0.cells[0].getCharacter() }, ["1", "2", "3", "4", "5"])
        XCTAssertNil(frame.cursor)
        let prior = frame.lines.map(\.identity)
        state.scroll(.lines(1))
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.dirtyLines, [4])
        XCTAssertEqual(Array(frame.lines.prefix(4).map(\.identity)), Array(prior.dropFirst()))
        state.scroll(.toBottom)
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.lines.count, 4)
        XCTAssertTrue(frame.dirtyLines.isEmpty)
        XCTAssertEqual(frame.cursor, TerminalFrameCursor(col: 1, row: 2))
        state.scroll(.toLine(2))
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.lines.map(\.identity), prior)
        XCTAssertEqual(frame.dirtyLines, [0, 1])
    }

    func testSynchronizedOutputGatesUntilEndOrDeadline() throws {
        let state = TerminalStateGuard()
        let source = TerminalRenderSource(state: state)
        var frame = TerminalRenderFrame()
        XCTAssertTrue(source.copyFrame(into: &frame))
        let initial = frame.lines.map(\.identity)
        state.withLock { $0.feed(text: "\u{1b}[?2026hfirst") }
        XCTAssertFalse(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.lines.map(\.identity), initial)
        state.withLock { $0.feed(text: "\u{1b}[?2026l") }
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.dirtyLines, [0])
        XCTAssertFalse(source.copyFrame(into: &frame))

        let start = ContinuousClock.now
        state.withLock { $0.feed(text: "\u{1b}[?2026h") }
        let deadline = try XCTUnwrap(state.synchronizedOutputDeadline)
        XCTAssertGreaterThanOrEqual(deadline, start + .milliseconds(150))
        XCTAssertLessThanOrEqual(deadline, ContinuousClock.now + .milliseconds(150))
        XCTAssertFalse(state.expireSynchronizedOutput(at: deadline - .nanoseconds(1)))
        XCTAssertFalse(source.copyFrame(into: &frame))
        XCTAssertTrue(state.expireSynchronizedOutput(at: deadline))
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertTrue(frame.dirtyLines.isEmpty)
        XCTAssertFalse(source.copyFrame(into: &frame))
    }

    /// A whole two-row pattern fits in one parser quantum. No valid slice
    /// boundary can leave either a partial row or two different row values.
    func testConcurrentRenderFrameAt120HzSeesOnlyWholeSlices() {
        let state = TerminalStateGuard(options: .init(cols: 80, rows: 2))
        let source = TerminalRenderSource(state: state)
        let packets = (65...90).map { code -> [UInt8] in
            let row = String(repeating: String(Unicode.Scalar(code)!), count: 80)
            return Array("\u{1b}[H\(row)\u{1b}[2;1H\(row)".utf8)
        }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "frame-test.render"))
        let samples = OSAllocatedUnfairLock(uncheckedState: (frame: TerminalRenderFrame(), count: 0))
        let done = expectation(description: "Render queue drained")
        timer.setEventHandler {
            samples.withLockUnchecked { sample in
                guard source.copyFrame(into: &sample.frame) else { return }
                let lines = sample.frame.lines
                let first = lines[0].cells[0].code
                XCTAssertTrue((65...90).contains(first))
                XCTAssertTrue(lines.allSatisfy { row in row.cells.allSatisfy { $0.code == first } })
                sample.count += 1
            }
        }
        timer.setCancelHandler { done.fulfill() }
        XCTAssertEqual(state.feed(packets[0][...]), packets[0].count)
        timer.schedule(deadline: .now(), repeating: .nanoseconds(8_333_333))
        timer.activate()
        for i in 1...12_000 {
            let packet = packets[i % packets.count]
            XCTAssertEqual(state.feed(packet[...]), packet.count)
        }
        timer.cancel()
        wait(for: [done], timeout: 10)
        XCTAssertGreaterThan(samples.withLockUnchecked { $0.count }, 1)
    }

    func testCopyFrameOnLockOnUnlockOrderingAndHints() {
        let state = TerminalStateGuard(options: .init(cols: 20, rows: 4))
        let source = TerminalRenderSource(state: state)
        var frame = TerminalRenderFrame()
        var events: [String] = []
        let updated = source.copyFrame(
            into: &frame,
            onLock: { events.append("lock") },
            onUnlock: { events.append("unlock") }
        )
        XCTAssertTrue(updated)
        XCTAssertEqual(events, ["lock", "unlock"])
        XCTAssertEqual(frame.updateHint.bufferGeneration, 1)
        XCTAssertEqual(frame.cellMetrics, .default)

        events.removeAll()
        let unchanged = source.copyFrame(
            into: &frame,
            onLock: { events.append("lock") },
            onUnlock: { events.append("unlock") }
        )
        XCTAssertFalse(unchanged)
        XCTAssertEqual(events, ["lock", "unlock"])
    }
}
