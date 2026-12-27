import Foundation
import os
import XCTest
@testable import SwiftTerm

final class TerminalSessionGuardExtensionTests: XCTestCase {
    private let parserQueueKey = DispatchSpecificKey<Void>()
    private let parserQueue = DispatchQueue(label: "test.swiftterm.session-guard.parser")

    override func setUp() {
        super.setUp()
        parserQueue.setSpecific(key: parserQueueKey, value: ())
    }

    private func onParserQueue<T>(
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: @Sendable () throws -> T
    ) rethrows -> T {
        let key = parserQueueKey
        func assertOnParserQueue() {
            XCTAssertTrue(
                DispatchQueue.getSpecific(key: key) != nil && !Thread.isMainThread,
                "Parser operation must run on dedicated serial parserQueue off the main thread",
                file: file,
                line: line
            )
        }
        if DispatchQueue.getSpecific(key: key) != nil {
            assertOnParserQueue()
            return try body()
        }
        return try parserQueue.sync {
            assertOnParserQueue()
            return try body()
        }
    }

    private func onMainActor<T: Sendable>(
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: @MainActor @Sendable () -> T
    ) async -> T {
        await MainActor.run {
            XCTAssertTrue(Thread.isMainThread, "Viewport operation must run on the main thread", file: file, line: line)
            return body()
        }
    }

    private func makeState(
        cols: Int,
        rows: Int,
        scrollback: Int,
        queryResponsePolicy: TerminalQueryResponsePolicy = .remoteSafe
    ) -> TerminalStateGuard {
        onParserQueue { TerminalStateGuard(options: .init(cols: cols, rows: rows, scrollback: scrollback, queryResponsePolicy: queryResponsePolicy)) }
    }

    private func feedAll(
        _ bytes: [UInt8],
        into state: TerminalStateGuard,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        onParserQueue(file: file, line: line) {
            var slice = bytes[...]
            while !slice.isEmpty {
                let consumed = state.feed(slice)
                XCTAssertGreaterThan(consumed, 0, file: file, line: line)
                guard consumed > 0 else { return }
                slice = slice.dropFirst(consumed)
            }
        }
    }

    private func feedAll(
        _ text: String,
        into state: TerminalStateGuard,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        feedAll(Array(text.utf8), into: state, file: file, line: line)
    }

    private func activeLineText(
        _ state: TerminalStateGuard,
        row: Int,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> String {
        onParserQueue(file: file, line: line) {
            state.readContent { terminal in
                terminal.getActiveLine(row: row)?.translateToString(
                    trimRight: true,
                    skipNullCellsFollowingWide: true
                ) ?? ""
            }
        }
    }

    private func assertCleanParserState(
        _ state: TerminalStateGuard,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        onParserQueue(file: file, line: line) {
            state.readContent { terminal in
                let parser = terminal.parser
                XCTAssertEqual(parser.currentState, .ground, file: file, line: line)
                XCTAssertEqual(parser._pars, [0], file: file, line: line)
                XCTAssertTrue(parser._parsTxt.isEmpty, file: file, line: line)
                XCTAssertTrue(parser._collect.isEmpty, file: file, line: line)
                XCTAssertTrue(parser._osc.isEmpty, file: file, line: line)
                XCTAssertTrue(parser._apc.isEmpty, file: file, line: line)
                XCTAssertNil(parser.activeDcsHandler, file: file, line: line)
                XCTAssertTrue(terminal.readingBuffer.putbackBuffer.isEmpty, file: file, line: line)
            }
        }
    }

    func testReadContentLogicalRowsAndText() async {
        let state = makeState(cols: 80, rows: 6, scrollback: 10)
        let prefix = String(repeating: "x", count: 79)
        feedAll(prefix + " Z\r\n\r\n" + prefix + "你", into: state)
        onParserQueue {
            state.readContent { terminal in
                let first = terminal.sessionRow(at: 0)
                let next = terminal.sessionRow(at: 1)
                XCTAssertEqual(first?.isWrapped, false)
                XCTAssertEqual(next?.isWrapped, true)
                XCTAssertEqual(first?.logicalLineID, next?.logicalLineID)
                XCTAssertEqual(next?.logicalCellOffset, 80)
                XCTAssertEqual(next?.bufferGeneration, terminal.bufferGeneration)
                XCTAssertEqual(next?.reflowGeneration, terminal.reflowGeneration)
                XCTAssertNil(terminal.sessionRow(at: -1))
                XCTAssertNil(terminal.sessionRow(at: Int.max))
                XCTAssertEqual(terminal.logicalText(in: .init(startRow: 0, startCol: 0, endRow: 4, endCol: 2)),
                               prefix + " Z\n\n" + prefix + "你")
                XCTAssertEqual(terminal.logicalText(in: .init(startRow: 0, startCol: 78, endRow: 0, endCol: 80)), "x ")
                XCTAssertEqual(terminal.logicalText(in: .init(startRow: 1, startCol: 0, endRow: 2, endCol: 0)), "Z\n")
            }
        }
    }

    func testResetParserStateClearsPartialCSIAndCollectWhilePreservingScreenViewportAndModes() async {
        let state = makeState(cols: 40, rows: 6, scrollback: 20)
        for i in 0..<10 {
            feedAll("hist-\(i)\r\n", into: state)
        }
        feedAll("\u{1b}[?2004h\u{1b}[?25lCOMMITTED", into: state)
        let scrollBefore = await onMainActor {
            state.scroll(.lines(-2))
            return state.scrollState
        }
        let cursorBefore = onParserQueue { state.readContent { ($0.buffer.x, $0.buffer.y) } }
        XCTAssertTrue(scrollBefore.isUserScrolling)

        // Partial CSI with colon subparameter separators populates `_pars` and `_parsTxt`.
        feedAll("\u{1b}[38:2:255:0", into: state)
        onParserQueue {
            state.readContent { terminal in
                XCTAssertEqual(terminal.parser.currentState, .csiParam)
                XCTAssertFalse(terminal.parser._parsTxt.isEmpty)
            }
        }

        onParserQueue { state.resetParserState() }
        assertCleanParserState(state)

        // Committed screen, cursor, viewport scroll, and modes remain untouched.
        let scrollAfter = await onMainActor { state.scrollState }
        XCTAssertEqual(scrollAfter, scrollBefore)
        let cursorAfter = onParserQueue { state.readContent { ($0.buffer.x, $0.buffer.y) } }
        XCTAssertEqual(cursorAfter.0, cursorBefore.0)
        XCTAssertEqual(cursorAfter.1, cursorBefore.1)
        onParserQueue {
            state.readContent { terminal in
                XCTAssertTrue(terminal.bracketedPasteMode)
                XCTAssertTrue(terminal.cursorHidden)
                XCTAssertFalse(terminal.isCurrentBufferAlternate)
            }
        }
        XCTAssertEqual(activeLineText(state, row: cursorBefore.1), "COMMITTED")

        // Trailing `m` prints literally; subsequent semicolon SGR parses without leaked colons.
        feedAll("m\u{1b}[38;5;196mOK", into: state)
        XCTAssertEqual(activeLineText(state, row: cursorBefore.1), "COMMITTEDmOK")
        onParserQueue {
            state.readContent { terminal in
                let okCell = terminal.getActiveLine(row: cursorBefore.1)?[cursorBefore.0 + 1]
                XCTAssertEqual(okCell?.attribute.fg, .ansi256(code: 196))
            }
        }

        // Partial CSI with private collect prefix while in alt screen must not leak `l` to exit alt screen.
        feedAll("\u{1b}[?1049h\u{1b}[H\u{1b}[?25lALT\u{1b}[?1049", into: state)
        onParserQueue {
            state.readContent { terminal in
                XCTAssertTrue(terminal.isCurrentBufferAlternate)
                XCTAssertTrue(terminal.cursorHidden)
                XCTAssertEqual(terminal.parser._collect, [UInt8(ascii: "?")])
            }
        }
        onParserQueue { state.resetParserState() }
        assertCleanParserState(state)
        feedAll("lSTAY", into: state)
        onParserQueue {
            state.readContent { terminal in
                XCTAssertTrue(terminal.isCurrentBufferAlternate)
                XCTAssertTrue(terminal.bracketedPasteMode)
                XCTAssertTrue(terminal.cursorHidden)
            }
        }
        XCTAssertTrue(activeLineText(state, row: 0).contains("ALTlSTAY"))
    }

    func testResetParserStateClearsPartialOSCWithoutFiringTruncatedPayload() async {
        let state = makeState(cols: 40, rows: 6, scrollback: 10)
        feedAll("BASE \u{1b}]2;orig\u{07}", into: state)
        _ = onParserQueue { state.drainEvents() }

        feedAll("\u{1b}]52;c;aGVsbG8=", into: state)
        onParserQueue {
            state.readContent { terminal in
                XCTAssertEqual(terminal.parser.currentState, .oscString)
                XCTAssertFalse(terminal.parser._osc.isEmpty)
            }
        }

        onParserQueue { state.resetParserState() }
        assertCleanParserState(state)
        XCTAssertTrue(onParserQueue { state.drainEvents() }.isEmpty)

        // BEL executes cleanly in ground state; subsequent OSC sets title without stale prefix.
        feedAll("\u{07}AFTER\u{1b}]2;fresh\u{07}", into: state)
        XCTAssertEqual(onParserQueue { state.drainEvents() }, [.bell, .title("fresh")])
        XCTAssertEqual(activeLineText(state, row: 0), "BASE AFTER")
    }

    func testResetParserStateClearsPartialDECRQSSWithoutUnhookReply() async {
        let state = makeState(cols: 40, rows: 6, scrollback: 10, queryResponsePolicy: .localFull)
        feedAll("\u{1b}[1mBOLD", into: state)
        _ = onParserQueue { state.drainEvents() }

        feedAll("\u{1b}P$qm", into: state)
        onParserQueue {
            state.readContent { terminal in
                XCTAssertEqual(terminal.parser.currentState, .dcsPassthrough)
                XCTAssertNotNil(terminal.parser.activeDcsHandler)
            }
        }

        onParserQueue { state.resetParserState() }
        assertCleanParserState(state)
        XCTAssertTrue(onParserQueue { state.drainEvents() }.isEmpty, "resetParserState must not call unhook()")

        // ST arrives in ground state (no-op); bold attribute stays intact.
        feedAll("\u{1b}\\TAIL", into: state)
        XCTAssertTrue(onParserQueue { state.drainEvents() }.isEmpty)
        XCTAssertEqual(activeLineText(state, row: 0), "BOLDTAIL")
        onParserQueue {
            state.readContent { XCTAssertTrue($0.curAttr.style.contains(.bold)) }
        }

        // Fresh DECRQSS parses normally and emits exactly one reply.
        feedAll("\u{1b}P$qm\u{1b}\\", into: state)
        let replies = onParserQueue { state.drainEvents() }.compactMap { event -> Data? in
            if case .send(let data) = event { return data }
            return nil
        }
        XCTAssertEqual(replies.count, 1)
    }

    func testResetParserStateClearsPartialAPC() async {
        let state = makeState(cols: 40, rows: 6, scrollback: 10)
        feedAll("PRE:\u{1b}_Ga=T,f=24;AAAA", into: state)
        onParserQueue {
            state.readContent { terminal in
                XCTAssertEqual(terminal.parser.currentState, .apcString)
                XCTAssertFalse(terminal.parser._apc.isEmpty)
            }
        }

        onParserQueue { state.resetParserState() }
        assertCleanParserState(state)

        feedAll("\u{1b}\\POST", into: state)
        XCTAssertEqual(activeLineText(state, row: 0), "PRE:POST")
    }

    func testResetParserStateClearsPartialUTF8PutbackBuffer() async {
        let state = makeState(cols: 40, rows: 6, scrollback: 10)
        var partial = Array("HEAD:".utf8)
        partial.append(contentsOf: [0xE4, 0xB8]) // First 2 bytes of 3-byte UTF-8 "中"
        feedAll(partial, into: state)
        onParserQueue {
            state.readContent { terminal in
                XCTAssertEqual(terminal.readingBuffer.putbackBuffer, [0xE4, 0xB8])
                XCTAssertEqual(terminal.buffer.x, 5)
            }
        }

        onParserQueue { state.resetParserState() }
        assertCleanParserState(state)
        onParserQueue {
            state.readContent { XCTAssertEqual($0.buffer.x, 5) }
        }

        feedAll("中文OK", into: state)
        XCTAssertEqual(activeLineText(state, row: 0), "HEAD:中文OK")
    }

    func testCheckpointRestoreMidIncompleteSequenceThenResetParserState() async throws {
        struct Case: Sendable {
            let name: String
            let partialBytes: [UInt8]
            let tailBytes: [UInt8]
            let expectedPrefix: String
        }

        let cases: [Case] = [
            Case(
                name: "CSI",
                partialBytes: Array("\u{1b}[38:2:10:20".utf8),
                tailBytes: Array("m\u{1b}[38;5;42mCLEAN".utf8),
                expectedPrefix: "KEEP:mCLEAN"
            ),
            Case(
                name: "OSC",
                partialBytes: Array("\u{1b}]2;truncated".utf8),
                tailBytes: Array("\u{07}CLEAN\u{1b}]2;restored\u{07}".utf8),
                expectedPrefix: "KEEP:CLEAN"
            ),
            Case(
                name: "DCS",
                partialBytes: Array("\u{1b}P$qm".utf8),
                tailBytes: Array("\u{1b}\\CLEAN".utf8),
                expectedPrefix: "KEEP:CLEAN"
            ),
            Case(
                name: "UTF8",
                partialBytes: [0xF0, 0x9F], // First 2 bytes of 4-byte UTF-8 scalar
                tailBytes: Array("中文CLEAN".utf8),
                expectedPrefix: "KEEP:中文CLEAN"
            ),
        ]

        for testCase in cases {
            let source = makeState(cols: 40, rows: 6, scrollback: 10)
            feedAll("\u{1b}[?2004hKEEP:", into: source)
            feedAll(testCase.partialBytes, into: source)

            let blob = try onParserQueue { try source.serializeState() }
            let restored = makeState(cols: 40, rows: 6, scrollback: 10)
            try onParserQueue { try restored.restoreState(blob) }
            _ = onParserQueue { restored.drainEvents() }

            onParserQueue {
                restored.readContent { terminal in
                    let hasPending = terminal.parser.currentState != .ground
                        || !terminal.readingBuffer.putbackBuffer.isEmpty
                    XCTAssertTrue(hasPending, "Checkpoint should restore incomplete \(testCase.name) state")
                }
            }

            onParserQueue { restored.resetParserState() }
            assertCleanParserState(restored)

            feedAll(testCase.tailBytes, into: restored)
            let events = onParserQueue { restored.drainEvents() }
            let hasSendReply = events.contains {
                if case .send = $0 { return true }
                return false
            }
            XCTAssertFalse(hasSendReply, "Interrupted \(testCase.name) must not emit send reply")
            if testCase.name == "OSC" {
                XCTAssertEqual(events, [.bell, .title("restored")])
            }
            XCTAssertEqual(activeLineText(restored, row: 0), testCase.expectedPrefix, "Mismatch for \(testCase.name)")
            onParserQueue {
                restored.readContent {
                    XCTAssertTrue($0.bracketedPasteMode, "Mode must survive restore+reset for \(testCase.name)")
                }
            }
        }
    }

    func testSelectionSnapshotAndResetParserStateEmitZeroRenderInvalidations() async {
        let state = makeState(cols: 20, rows: 4, scrollback: 10)
        let source = TerminalRenderSource(state: state)
        let invalidation = TerminalRenderInvalidation()
        let binding = source.bind(to: invalidation)
        defer { binding.unbind() }

        // Clear initial bind invalidation before installing wake counter.
        XCTAssertEqual(invalidation.takePending(), .content)
        let wakeCount = OSAllocatedUnfairLock(initialState: 0)
        invalidation.setWakeHandler { wakeCount.withLock { $0 += 1 } }

        let initialSelection = await onMainActor { state.selectionSnapshot() }
        XCTAssertNil(initialSelection)
        XCTAssertFalse(invalidation.hasPending)
        XCTAssertEqual(wakeCount.withLock { $0 }, 0)

        let expected = TerminalSelectionRange(startRow: 0, startCol: 1, endRow: 1, endCol: 4)
        await onMainActor { state.setSelection(expected) }
        XCTAssertEqual(invalidation.takePending(), .content)
        wakeCount.withLock { $0 = 0 }

        let activeSelection = await onMainActor { state.selectionSnapshot() }
        XCTAssertEqual(activeSelection, expected)
        XCTAssertFalse(invalidation.hasPending)
        XCTAssertEqual(wakeCount.withLock { $0 }, 0)

        feedAll("hi\u{1b}[38:2:1", into: state)
        XCTAssertEqual(invalidation.takePending(), .content)
        wakeCount.withLock { $0 = 0 }

        onParserQueue { state.resetParserState() }
        XCTAssertFalse(invalidation.hasPending)
        XCTAssertTrue(invalidation.takePending().isEmpty)
        XCTAssertEqual(wakeCount.withLock { $0 }, 0)
    }

    func testSelectionSnapshotHandlesScrollbackEvictionAndAlternateScreenSwitch() async {
        let state = makeState(cols: 16, rows: 4, scrollback: 6)
        // Fill exact capacity (rows + scrollback = 10 rows: indices 0...9, linesTop == 0).
        for i in 0..<9 {
            feedAll("row \(i)\r\n", into: state)
        }
        feedAll("row 9", into: state)

        let initial = TerminalSelectionRange(startRow: 1, startCol: 3, endRow: 3, endCol: 7)
        let initialSnapshot = await onMainActor {
            state.setSelection(initial)
            return state.selectionSnapshot()
        }
        XCTAssertEqual(initialSnapshot, initial)

        // 1 line evicted: shifts up by 1 without clamping.
        feedAll("\r\nrow 10", into: state)
        let afterOneEvict = await onMainActor { state.selectionSnapshot() }
        XCTAssertEqual(afterOneEvict, TerminalSelectionRange(startRow: 0, startCol: 3, endRow: 2, endCol: 7))

        // Partial eviction: start clamps to (0, 0) instead of following recycled row.
        feedAll("\r\nrow 11", into: state)
        let afterPartialEvict = await onMainActor { state.selectionSnapshot() }
        XCTAssertEqual(afterPartialEvict, TerminalSelectionRange(startRow: 0, startCol: 0, endRow: 1, endCol: 7))

        // Complete eviction: returns nil and stays nil across further wraps.
        feedAll("\r\nrow 12\r\nrow 13", into: state)
        let afterCompleteEvict = await onMainActor { state.selectionSnapshot() }
        XCTAssertNil(afterCompleteEvict)
        for i in 14..<24 {
            feedAll("\r\nrow \(i)", into: state)
        }
        let afterMoreWraps = await onMainActor { state.selectionSnapshot() }
        XCTAssertNil(afterMoreWraps)

        // Alternate screen switches selection overlays cleanly.
        let normalSelection = TerminalSelectionRange(startRow: 2, startCol: 1, endRow: 4, endCol: 5)
        let normalSnapshot = await onMainActor {
            state.setSelection(normalSelection)
            return state.selectionSnapshot()
        }
        XCTAssertEqual(normalSnapshot, normalSelection)

        feedAll("\u{1b}[?1049hALT", into: state)
        let onAltBeforeSelect = await onMainActor { state.selectionSnapshot() }
        XCTAssertNil(onAltBeforeSelect)

        let altSelection = TerminalSelectionRange(startRow: 0, startCol: 0, endRow: 1, endCol: 3)
        let altSnapshot = await onMainActor {
            state.setSelection(altSelection)
            return state.selectionSnapshot()
        }
        XCTAssertEqual(altSnapshot, altSelection)

        feedAll("\u{1b}[?1049l", into: state)
        let restoredNormalSnapshot = await onMainActor { state.selectionSnapshot() }
        XCTAssertEqual(restoredNormalSnapshot, normalSelection)

        feedAll("\u{1b}[?1049h", into: state)
        let reenteredAltSnapshot = await onMainActor { state.selectionSnapshot() }
        XCTAssertNil(reenteredAltSnapshot)
    }
}
