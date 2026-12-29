import XCTest
import os
@testable import SwiftTerm

final class TerminalRenderStateAndFrameTests: XCTestCase {
    private func feed(_ text: String, into state: TerminalStateGuard) {
        var input = Array(text.utf8)[...]
        while !input.isEmpty {
            let consumed = state.feed(input)
            XCTAssertGreaterThan(consumed, 0)
            input = input.dropFirst(consumed)
        }
    }

    // MARK: - Wakeups, Lock Split, Multi-Consumer & Read-Only Non-Notification

    @MainActor
    func testWakeupPathsMultiConsumerUnbindAndReadOnlyNonNotification() throws {
        let state = TerminalStateGuard(options: .init(cols: 20, rows: 4, scrollback: 20))
        let source = TerminalRenderSource(state: state)

        let wakesA = OSAllocatedUnfairLock(initialState: 0)
        let wakesB = OSAllocatedUnfairLock(initialState: 0)
        let invA = TerminalRenderInvalidation { wakesA.withLock { $0 += 1 } }
        let invB = TerminalRenderInvalidation { wakesB.withLock { $0 += 1 } }

        // Initial bind immediately requests `.content`.
        let bindA = source.bind(to: invA)
        let bindB = source.bind(to: invB)
        XCTAssertEqual(bindA.sourceID, source.sourceID)
        XCTAssertEqual(invA.takePending(), [.content])
        XCTAssertEqual(invB.takePending(), [.content])
        XCTAssertEqual(wakesA.withLock { $0 }, 1)
        XCTAssertEqual(wakesB.withLock { $0 }, 1)

        // Read-only & query paths MUST NEVER emit `.content`.
        var frame = TerminalRenderFrame()
        XCTAssertTrue(source.copyFrame(into: &frame))
        _ = state.scrollState
        _ = state.synchronizedOutputDeadline
        _ = state.cellMetrics
        _ = state.drainEvents()
        _ = state.readContent { $0.cols }
        XCTAssertEqual(state.feed([][...]), 0)
        XCTAssertFalse(state.expireSynchronizedOutput())
        XCTAssertFalse(invA.hasPending)
        XCTAssertFalse(invB.hasPending)

        // Parser write transaction notifies ALL bound consumers.
        feed("hello\r\nworld\r\nline3\r\nline4\r\nline5\r\n", into: state)
        XCTAssertEqual(invA.takePending(), [.content])
        XCTAssertEqual(invB.takePending(), [.content])

        // DEC 2026 active coalesces wakeups; closing DEC wakes.
        feed("\u{1b}[?2026hhidden-mid-frame", into: state)
        XCTAssertFalse(invA.hasPending, "Active DEC 2026 may coalesce .content wakeups")
        feed("\u{1b}[?2026l", into: state)
        XCTAssertEqual(invA.takePending(), [.content])
        XCTAssertEqual(invB.takePending(), [.content])

        // DEC 2026 timeout: false does NOT notify, true MUST notify.
        feed("\u{1b}[?2026hpending", into: state)
        XCTAssertFalse(invA.hasPending)
        let deadline = try XCTUnwrap(state.synchronizedOutputDeadline)
        XCTAssertFalse(state.expireSynchronizedOutput(at: deadline - .milliseconds(1)))
        XCTAssertFalse(invA.hasPending)
        XCTAssertTrue(state.expireSynchronizedOutput(at: deadline))
        XCTAssertEqual(invA.takePending(), [.content])
        XCTAssertEqual(invB.takePending(), [.content])

        // Viewport mutations notify ONLY when effective values change.
        _ = state.scroll(.toBottom) // already at bottom -> no-op
        XCTAssertFalse(invA.hasPending)
        _ = state.scroll(.toLine(0)) // changed -> notifies
        XCTAssertEqual(invA.takePending(), [.content])
        _ = state.scroll(.toLine(0)) // unchanged -> no-op
        XCTAssertFalse(invA.hasPending)

        let sel = TerminalSelectionRange(startRow: 0, startCol: 0, endRow: 0, endCol: 4)
        state.setSelection(sel)
        XCTAssertEqual(invA.takePending(), [.content])
        state.setSelection(sel) // identical -> no-op
        XCTAssertFalse(invA.hasPending)

        // Resize & checkpoint restore notify.
        state.withLock { $0.resize(cols: 24, rows: 5) }
        XCTAssertEqual(invA.takePending(), [.content])
        let archive = try state.serializeState()
        XCTAssertFalse(invA.hasPending, "serializeState readContent must not notify")
        try state.restoreState(archive)
        XCTAssertEqual(invA.takePending(), [.content])

        // Unbind is idempotent, advances generation once, and stops further wakeups for A only.
        _ = invB.takePending()
        let genBefore = invA.currentGeneration
        bindA.unbind()
        XCTAssertEqual(invA.currentGeneration, genBefore + 1)
        bindA.unbind()
        XCTAssertEqual(invA.currentGeneration, genBefore + 1)

        feed("after-unbind", into: state)
        XCTAssertFalse(invA.hasPending)
        XCTAssertEqual(invB.takePending(), [.content])
        bindB.unbind()
    }

    func testWeakSubscriptionRegistryDoesNotRetainInvalidation() {
        let state = TerminalStateGuard()
        let source = TerminalRenderSource(state: state)
        weak var weakInvalidation: TerminalRenderInvalidation?
        var heldBinding: TerminalRenderBinding?
        do {
            let inv = TerminalRenderInvalidation()
            weakInvalidation = inv
            heldBinding = source.bind(to: inv)
            XCTAssertEqual(inv.takePending(), [.content])
        }
        XCTAssertNil(weakInvalidation, "Guard must hold invalidations weakly")
        // Trigger prune safely.
        feed("prune", into: state)
        heldBinding?.unbind()
    }

    // MARK: - Palette Snapshot, Single-Transaction Coalescing & OSC Query Parity

    func testPaletteAllWritePathsCoalescingAndOSCQueryParity() throws {
        let state = TerminalStateGuard(options: .init(cols: 20, rows: 4, queryResponsePolicy: .localFull))
        let source = TerminalRenderSource(state: state)
        var frame = TerminalRenderFrame()

        XCTAssertTrue(source.copyFrame(into: &frame))
        let initialRev = frame.palette.revision
        XCTAssertGreaterThan(initialRev, 0)
        XCTAssertEqual(frame.palette.ansi.count, 256)
        XCTAssertNil(frame.palette.cursor)

        // Multiple color writes inside ONE withLock transaction publish ONCE (revision += 1).
        // Set OSC 10/11/12 before OSC 4 because base16Lab rebuilds ANSI palette on fg/bg changes.
        state.withLock { terminal in
            terminal.feed(text: "\u{1b}]10;#445566\u{7}\u{1b}]11;#010203\u{7}\u{1b}]12;#aabbcc\u{7}\u{1b}]4;1;#112233\u{7}")
        }
        XCTAssertTrue(source.copyFrame(into: &frame), "Palette-only change must make copyFrame return true")
        XCTAssertTrue(frame.dirtyLines.isEmpty)
        XCTAssertEqual(frame.palette.revision, initialRev + 1)
        XCTAssertEqual(frame.palette.ansiColor(at: 1), TerminalFrameColor(red8: 0x11, green8: 0x22, blue8: 0x33))
        XCTAssertEqual(frame.palette.foreground, TerminalFrameColor(red8: 0x44, green8: 0x55, blue8: 0x66))
        XCTAssertEqual(frame.palette.background, TerminalFrameColor(red8: 0x01, green8: 0x02, blue8: 0x03))
        XCTAssertEqual(frame.palette.cursor, TerminalFrameColor(red8: 0xaa, green8: 0xbb, blue8: 0xcc))
        XCTAssertFalse(source.copyFrame(into: &frame))

        // Verify OSC 4 / 10 / 11 / 12 query return values match TerminalFramePalette 16-bit hex.
        _ = state.drainEvents()
        feed("\u{1b}]4;1;?\u{7}\u{1b}]10;?\u{7}\u{1b}]11;?\u{7}\u{1b}]12;?\u{7}", into: state)
        let responses = state.drainEvents().compactMap { event -> String? in
            if case .send(let data) = event { return String(decoding: data, as: UTF8.self) }
            return nil
        }
        XCTAssertTrue(responses.contains { $0.contains("4;1;rgb:1111/2222/3333") }, "responses=\(responses)")
        XCTAssertTrue(responses.contains { $0.contains("10;rgb:4444/5555/6666") }, "responses=\(responses)")
        XCTAssertTrue(responses.contains { $0.contains("11;rgb:0101/0202/0303") }, "responses=\(responses)")
        XCTAssertTrue(responses.contains { $0.contains("12;rgb:aaaa/bbbb/cccc") }, "responses=\(responses)")

        // OSC 104 (reset index 1), OSC 110 (reset fg), OSC 111 (reset bg), OSC 112 (reset cursor -> nil).
        feed("\u{1b}]104;1\u{7}", into: state)
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.palette.revision, initialRev + 2)
        XCTAssertNotEqual(frame.palette.ansiColor(at: 1), TerminalFrameColor(red8: 0x11, green8: 0x22, blue8: 0x33))

        feed("\u{1b}]110\u{7}", into: state)
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.palette.foreground, .defaultForeground)

        feed("\u{1b}]111\u{7}", into: state)
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.palette.background, .defaultBackground)

        feed("\u{1b}]112\u{7}", into: state)
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertNil(frame.palette.cursor, "OSC 112 must reset cursorColor to nil via TerminalDelegate default")

        // installPalette updates ANSI palette without delegate colorChanged.
        let custom16 = (0..<16).map { i in Color(red8: UInt16(i * 16), green8: 10, blue8: 20) }
        let revBeforeInstall = frame.palette.revision
        state.withLock { $0.installPalette(colors: custom16) }
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.palette.revision, revBeforeInstall + 1)
        XCTAssertEqual(frame.palette.ansiColor(at: 2), TerminalFrameColor(red8: 32, green8: 10, blue8: 20))

        // Checkpoint save + overwrite + restore recovers saved palette & advances revision.
        state.withLock { $0.feed(text: "\u{1b}]10;#fedcba\u{7}\u{1b}]4;5;#123456\u{7}") }
        XCTAssertTrue(source.copyFrame(into: &frame))
        let savedData = try state.serializeState()

        // Hard reset (RIS) resets dynamic fg/bg/cursor and ANSI colors back to installed defaults.
        feed("\u{1b}c", into: state)
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.palette.foreground, .defaultForeground)
        XCTAssertNotEqual(frame.palette.ansiColor(at: 5), TerminalFrameColor(red8: 0x12, green8: 0x34, blue8: 0x56))

        let revBeforeRestore = frame.palette.revision
        try state.restoreState(savedData)
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertGreaterThan(frame.palette.revision, revBeforeRestore)
        XCTAssertEqual(frame.palette.ansiColor(at: 5), TerminalFrameColor(red8: 0x12, green8: 0x34, blue8: 0x56))
        XCTAssertEqual(frame.palette.foreground, TerminalFrameColor(red8: 0xfe, green8: 0xdc, blue8: 0xba))

        // Soft reset (CSI ! p) resets ANSI 5 back to installed default.
        let revBeforeSoftReset = frame.palette.revision
        feed("\u{1b}[!p", into: state)
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertGreaterThan(frame.palette.revision, revBeforeSoftReset)
        XCTAssertEqual(frame.palette.ansiColor(at: 5), TerminalFrameColor(red8: 80, green8: 10, blue8: 20))

        // Switching ansi256PaletteStrategy (default .base16Lab -> .xterm) rebuilds 16...255 and advances palette revision.
        let revBeforeStrategy = frame.palette.revision
        let oldColor100 = frame.palette.ansiColor(at: 100)
        state.withLock { $0.ansi256PaletteStrategy = .xterm }
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.palette.revision, revBeforeStrategy + 1)
        XCTAssertNotEqual(frame.palette.ansiColor(at: 100), oldColor100)
    }

    // MARK: - Erase Revision, DEC+Resize Hint & Input Anchor

    func testEraseRevisionDECResizeHintAndInputAnchor() {
        let state = TerminalStateGuard(options: .init(cols: 6, rows: 4))
        let source = TerminalRenderSource(state: state)
        var frame = TerminalRenderFrame()
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.updateHint.eraseRevision, 0)
        XCTAssertEqual(frame.updateHint.resizeInterruptedSyncRevision, 0)

        // Non-DEC destructive erase bumps eraseRevision.
        feed("hello\u{1b}[2J", into: state)
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.updateHint.eraseRevision, 1)
        XCTAssertNotNil(frame.updateHint.lastMutationTime)
        XCTAssertGreaterThan(frame.updateHint.changedRowCount, 0)

        // Complete DEC 2026 wrapping ED 2 does NOT bump non-DEC eraseRevision.
        let syncBefore = frame.updateHint.synchronizedRevision
        feed("\u{1b}[?2026h\u{1b}[2Jclean\u{1b}[?2026l", into: state)
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.updateHint.eraseRevision, 1)
        XCTAssertEqual(frame.updateHint.synchronizedRevision, syncBefore + 1)
        XCTAssertEqual(frame.updateHint.resizeInterruptedSyncRevision, 0)

        // DEC 2026 interrupted by Terminal.resize bumps resizeInterruptedSyncRevision and notifies.
        let inv = TerminalRenderInvalidation()
        let binding = source.bind(to: inv)
        _ = inv.takePending()
        feed("\u{1b}[?2026hpartial", into: state)
        XCTAssertFalse(inv.hasPending)
        state.withLock { $0.resize(cols: 10, rows: 5) }
        XCTAssertEqual(inv.takePending(), [.content])
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.updateHint.resizeInterruptedSyncRevision, 1)
        XCTAssertEqual(frame.updateHint.synchronizedRevision, syncBefore + 2)
        binding.unbind()

        // Input anchor works when cursor is hidden and when pending wrap (buffer.x == cols).
        feed("\u{1b}[2J\u{1b}[1;1H\u{1b}[?25l0123456789", into: state) // cols == 10 -> pending wrap at col 10
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertNil(frame.cursor, "Cursor hidden -> frame.cursor must be nil")
        XCTAssertFalse(frame.inputAnchor.isCursorVisible)
        XCTAssertTrue(frame.inputAnchor.isPendingWrap)
        XCTAssertEqual(frame.inputAnchor.col, 9)
        XCTAssertEqual(frame.inputAnchor.viewportRow, 0)

        // Moving hidden cursor still updates inputAnchor and returns true from copyFrame.
        feed("\u{1b}[3;4H", into: state)
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertNil(frame.cursor)
        XCTAssertFalse(frame.inputAnchor.isPendingWrap)
        XCTAssertEqual(frame.inputAnchor.col, 3)
        XCTAssertEqual(frame.inputAnchor.viewportRow, 2)
    }

    // MARK: - Search Current Hit Without Index Rebuild & Overscan

    @MainActor
    func testSearchCurrentHighlightNoIndexRebuildAndOverscan() {
        let state = TerminalStateGuard(options: .init(cols: 16, rows: 4, scrollback: 20))
        let source = TerminalRenderSource(state: state)
        var frame = TerminalRenderFrame()
        for i in 0..<12 { feed("row \(i)\r\n", into: state) }

        // Scroll to line 4 -> visible rows 4..<8, overscan rows 3..<9 (row 3 top overscan, row 8 bottom overscan).
        state.scroll(.toLine(4))
        let topOverscanHit = TerminalHighlightRange(startRow: 3, startCol: 0, endRow: 3, endCol: 3)
        let visibleHit = TerminalHighlightRange(startRow: 5, startCol: 0, endRow: 5, endCol: 3)
        let bottomOverscanHit = TerminalHighlightRange(startRow: 8, startCol: 0, endRow: 8, endCol: 3)
        let offscreenHit = TerminalHighlightRange(startRow: 10, startCol: 0, endRow: 10, endCol: 3)
        let allHits = [topOverscanHit, visibleHit, bottomOverscanHit, offscreenHit]

        let inv = TerminalRenderInvalidation()
        let binding = source.bind(to: inv)
        _ = inv.takePending()

        state.setSearchHighlights(allHits, current: topOverscanHit)
        let buildsAfterFirst = state.highlightIndexBuildCount
        XCTAssertEqual(buildsAfterFirst, 1)
        XCTAssertEqual(inv.takePending(), [.content])

        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.searchHighlights, [topOverscanHit, visibleHit, bottomOverscanHit])
        XCTAssertEqual(frame.currentSearchHighlight, topOverscanHit)

        // Switching current via setSearchHighlights with SAME ranges MUST NOT rebuild index.
        state.setSearchHighlights(allHits, current: bottomOverscanHit)
        XCTAssertEqual(state.highlightIndexBuildCount, buildsAfterFirst)
        XCTAssertEqual(inv.takePending(), [.content])
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertTrue(frame.dirtyLines.isEmpty)
        XCTAssertEqual(frame.currentSearchHighlight, bottomOverscanHit)

        // Repeating identical current does NOT notify.
        state.setSearchHighlights(allHits, current: bottomOverscanHit)
        XCTAssertFalse(inv.hasPending)

        // Switching current via dedicated setCurrentSearchHighlight MUST NOT rebuild index.
        state.setCurrentSearchHighlight(offscreenHit)
        XCTAssertEqual(state.highlightIndexBuildCount, buildsAfterFirst)
        XCTAssertEqual(inv.takePending(), [.content])
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertNil(frame.currentSearchHighlight, "Offscreen current hit must not appear in frame")

        state.setCurrentSearchHighlight(visibleHit)
        XCTAssertEqual(state.highlightIndexBuildCount, buildsAfterFirst)
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.currentSearchHighlight, visibleHit)
        binding.unbind()
    }

    // MARK: - History-Anchored Selection

    func testAnchoredSelectionTranslationTrimAndBufferGenerationRejections() throws {
        let state = TerminalStateGuard(options: .init(cols: 16, rows: 4, scrollback: 6))
        let source = TerminalRenderSource(state: state)
        var frame = TerminalRenderFrame()
        for i in 0..<9 { feed("line-\(i)\r\n", into: state) } // 10 lines total (maxLength=10, linesTop=0)
        XCTAssertTrue(source.copyFrame(into: &frame))

        let gen = frame.updateHint.bufferGeneration
        let trim0 = frame.updateHint.historyTrimmedLines
        XCTAssertEqual(trim0, 0)

        // Anchor history rows 2...3 while 2 more lines scroll off (linesTop 0 -> 2).
        let reqSurviving = TerminalAnchoredSelectionRequest(
            bufferGeneration: gen,
            historyTrimBaseline: trim0,
            startHistoryRow: 2, startCol: 1,
            endHistoryRow: 3, endCol: 5
        )
        feed("extra-1\r\nextra-2\r\n", into: state)
        let outcome1 = state.applyAnchoredSelection(reqSurviving)
        XCTAssertEqual(outcome1, .applied(TerminalSelectionRange(startRow: 0, startCol: 1, endRow: 1, endCol: 5)))
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.selection, TerminalSelectionRange(startRow: 0, startCol: 1, endRow: 1, endCol: 5))

        // Trim past history row 3 -> must reject as .rejectedTrimmed and NOT notify or alter selection.
        feed("extra-3\r\nextra-4\r\n", into: state)
        let inv = TerminalRenderInvalidation()
        let binding = source.bind(to: inv)
        _ = inv.takePending()
        let outcomeTrimmed = state.applyAnchoredSelection(reqSurviving)
        XCTAssertEqual(outcomeTrimmed, .rejectedTrimmed)
        XCTAssertFalse(inv.hasPending)

        // ED 3 bumps bufferGeneration -> stale request rejected with .rejectedBufferChanged.
        let reqBeforeED3 = TerminalAnchoredSelectionRequest(
            bufferGeneration: gen,
            historyTrimBaseline: frame.updateHint.historyTrimmedLines,
            startHistoryRow: frame.updateHint.historyTrimmedLines + 4, startCol: 0,
            endHistoryRow: frame.updateHint.historyTrimmedLines + 4, endCol: 4
        )
        feed("\u{1b}[3J", into: state)
        XCTAssertEqual(state.applyAnchoredSelection(reqBeforeED3), .rejectedBufferChanged)

        // Alt screen switch, hard reset, and restore all bump bufferGeneration.
        XCTAssertTrue(source.copyFrame(into: &frame))
        let genAfterED3 = frame.updateHint.bufferGeneration
        XCTAssertGreaterThan(genAfterED3, gen)

        feed("\u{1b}[?1049h", into: state)
        XCTAssertTrue(source.copyFrame(into: &frame))
        let genAlt = frame.updateHint.bufferGeneration
        XCTAssertGreaterThan(genAlt, genAfterED3)

        feed("\u{1b}[?1049l", into: state)
        XCTAssertTrue(source.copyFrame(into: &frame))
        let genBack = frame.updateHint.bufferGeneration
        XCTAssertGreaterThan(genBack, genAlt)

        let checkpoint = try state.serializeState()
        try state.restoreState(checkpoint)
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertGreaterThan(frame.updateHint.bufferGeneration, genBack)
        binding.unbind()
    }

    // MARK: - Concurrent TSan Stress

    func testConcurrentWakeupsPaletteSearchAndCopyFrame() async {
        let state = TerminalStateGuard(options: .init(cols: 40, rows: 8, scrollback: 200))
        let source = TerminalRenderSource(state: state)
        let inv = TerminalRenderInvalidation()
        let binding = source.bind(to: inv)

        let parserTask = Task.detached {
            for i in 0..<250 {
                let color = String(format: "#%02x%02x%02x", i % 256, (i * 3) % 256, (i * 7) % 256)
                let chunk = Array("\u{1b}]4;1;\(color)\u{7}row-\(i)\r\n".utf8)
                _ = state.feed(chunk[...])
            }
        }
        let searchTask = Task.detached {
            let hits = (0..<20).map { TerminalHighlightRange(startRow: $0, startCol: 0, endRow: $0, endCol: 3) }
            state.setSearchHighlights(hits, current: hits[0])
            for i in 0..<100 {
                state.setCurrentSearchHighlight(hits[i % hits.count])
            }
        }
        let renderTask = Task.detached {
            var frame = TerminalRenderFrame()
            var copied = 0
            for _ in 0..<200 {
                _ = inv.takePending()
                if source.copyFrame(into: &frame) {
                    copied += 1
                    XCTAssertEqual(frame.palette.ansi.count, 256)
                }
            }
            return copied
        }

        await parserTask.value
        await searchTask.value
        let copies = await renderTask.value
        XCTAssertGreaterThan(copies, 0)
        binding.unbind()
    }
}
