import XCTest
@testable import SwiftTerm

final class TerminalSearchNavigationTests: XCTestCase {
    private func feed(_ text: String, into state: TerminalStateGuard) {
        var input = Array(text.utf8)[...]
        while !input.isEmpty {
            let consumed = state.feed(input)
            guard consumed > 0 else { return XCTFail("Slice did not advance") }
            input = input.dropFirst(consumed)
        }
    }

    private func captureMatches(
        _ needle: String,
        in state: TerminalStateGuard
    ) -> (ranges: [TerminalHighlightRange], identity: TerminalSearchSnapshotIdentity) {
        state.readContent { terminal in
            var ranges: [TerminalHighlightRange] = []
            var anchors: [TerminalSearchRowAnchor] = []
            let totalRows = terminal.buffer.lines.count
            let header = terminal.sessionRow(at: 0)
            for row in 0..<totalRows {
                guard let line = terminal.buffer.lines.existingLine(at: row) else { continue }
                let text = line.translateToString(trimRight: true)
                let ns = text as NSString
                var cursor = 0
                while cursor < ns.length {
                    let found = ns.range(
                        of: needle,
                        options: [],
                        range: NSRange(location: cursor, length: ns.length - cursor)
                    )
                    guard found.location != NSNotFound, found.length > 0 else { break }
                    ranges.append(TerminalHighlightRange(
                        startRow: row,
                        startCol: found.location,
                        endRow: row,
                        endCol: found.location + found.length
                    ))
                    if anchors.last?.localRow != row, let anchor = terminal.searchRowAnchor(at: row) {
                        anchors.append(anchor)
                    }
                    cursor = found.location + found.length
                }
            }
            let identity = TerminalSearchSnapshotIdentity(
                bufferGeneration: header?.bufferGeneration ?? 0,
                reflowGeneration: header?.reflowGeneration ?? 0,
                historyTrimBaseline: header?.historyTrimBaseline ?? terminal.buffer.linesTop,
                rowAnchors: anchors
            )
            return (ranges, identity)
        }
    }

    @MainActor
    func testAtomicCommitMinimalScrollAndCyclicNavigationWithoutIndexRebuild() {
        let state = TerminalStateGuard(options: .init(cols: 40, rows: 5, scrollback: 100))
        let source = TerminalRenderSource(state: state)
        let inv = TerminalRenderInvalidation()
        let binding = source.bind(to: inv)
        defer { binding.unbind() }

        for i in 0..<25 {
            if i == 2 || i == 4 || i == 12 || i == 22 {
                feed("row-\(i) TARGET here\r\n", into: state)
            } else {
                feed("row-\(i) filler\r\n", into: state)
            }
        }
        // Bottom is at yBase = 21 (rows 21..<26 visible).
        XCTAssertEqual(state.scrollState.topLine, state.scrollState.bottomLine)
        let captured = captureMatches("TARGET", in: state)
        XCTAssertEqual(captured.ranges.count, 4)

        _ = inv.takePending()
        let g = state.allocateSearchGeneration()
        let commit = state.commitSearch(
            .matches(ranges: captured.ranges, truncated: false, identity: captured.identity),
            generation: g
        )
        XCTAssertEqual(commit.status, .ready)
        XCTAssertEqual(commit.generation, 1)
        XCTAssertEqual(commit.matchCount, 4)
        XCTAssertEqual(commit.currentIndex, 0)
        XCTAssertFalse(commit.truncated)
        XCTAssertEqual(commit.matchRows, [2, 4, 12, 22])
        XCTAssertEqual(commit.totalRows, 26)
        // Row 2 was above viewport (21..<26), minimal scroll brings row 2 to top (yDisp = 2).
        XCTAssertEqual(commit.scrollState.topLine, 2)
        XCTAssertEqual(state.scrollState.topLine, 2)
        XCTAssertTrue(commit.scrollState.isUserScrolling)
        XCTAssertEqual(inv.takePending(), [.content])

        let buildsAfterCommit = state.highlightIndexBuildCount
        XCTAssertEqual(buildsAfterCommit, 1)

        var frame = TerminalRenderFrame()
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.scroll.topLine, 2)
        XCTAssertEqual(frame.currentSearchHighlight, captured.ranges[0])
        XCTAssertEqual(frame.searchHighlights, [captured.ranges[0], captured.ranges[1]])

        // Next hit is row 4, already completely visible in 2..<7 -> MUST NOT scroll or rebuild index.
        let scrollBeforeStep1 = state.scrollState
        let step1 = state.navigateSearch(.next, generation: 1)
        XCTAssertEqual(step1.status, .ready)
        XCTAssertEqual(step1.currentIndex, 1)
        XCTAssertEqual(step1.scrollState, scrollBeforeStep1)
        XCTAssertEqual(state.scrollState, scrollBeforeStep1)
        XCTAssertEqual(state.highlightIndexBuildCount, buildsAfterCommit)

        // Next hit is row 12 (below 2..<7) -> minimal scroll down so row 12 is bottom visible row: 12 - 5 + 1 = 8.
        let step2 = state.navigateSearch(.next, generation: 1)
        XCTAssertEqual(step2.status, .ready)
        XCTAssertEqual(step2.currentIndex, 2)
        XCTAssertEqual(step2.scrollState.topLine, 8)
        XCTAssertEqual(state.highlightIndexBuildCount, buildsAfterCommit)

        // Next hit is row 22 (below 8..<13) -> minimal scroll down: 22 - 5 + 1 = 18.
        let step3 = state.navigateSearch(.next, generation: 1)
        XCTAssertEqual(step3.status, .ready)
        XCTAssertEqual(step3.currentIndex, 3)
        XCTAssertEqual(step3.scrollState.topLine, 18)

        // Wrap forward: index 3 -> index 0 (row 2 above 18..<23) -> minimal scroll up to 2.
        let wrapFwd = state.navigateSearch(.next, generation: 1)
        XCTAssertEqual(wrapFwd.status, .ready)
        XCTAssertEqual(wrapFwd.currentIndex, 0)
        XCTAssertEqual(wrapFwd.scrollState.topLine, 2)

        // Wrap backward: index 0 -> index 3 (row 22 below 2..<7) -> minimal scroll down to 18.
        let wrapBack = state.navigateSearch(.previous, generation: 1)
        XCTAssertEqual(wrapBack.status, .ready)
        XCTAssertEqual(wrapBack.currentIndex, 3)
        XCTAssertEqual(wrapBack.scrollState.topLine, 18)
        XCTAssertEqual(state.highlightIndexBuildCount, buildsAfterCommit)
    }

    @MainActor
    func testSupersededGenerationClearAndNoMatchesNeverCorruptNewerStateOrScroll() {
        let state = TerminalStateGuard(options: .init(cols: 40, rows: 5, scrollback: 100))
        let source = TerminalRenderSource(state: state)
        for i in 0..<20 {
            feed("row-\(i) \(i == 3 ? "ALPHA" : "") \(i == 15 ? "BETA" : "")\r\n", into: state)
        }
        let alpha = captureMatches("ALPHA", in: state)
        let beta = captureMatches("BETA", in: state)

        let g1 = state.allocateSearchGeneration()
        let g2 = state.allocateSearchGeneration()

        // Generation 1 arrives late after generation 2 was issued -> superseded, no highlight or scroll change.
        let scrollBefore = state.scrollState
        let late = state.commitSearch(
            .matches(ranges: alpha.ranges, truncated: false, identity: alpha.identity),
            generation: g1
        )
        XCTAssertEqual(late.status, .superseded)
        XCTAssertEqual(late.generation, 1)
        XCTAssertEqual(late.matchCount, 0)
        XCTAssertNil(late.currentIndex)
        XCTAssertEqual(late.scrollState, scrollBefore)
        XCTAssertEqual(state.scrollState, scrollBefore)

        // Generation 2 commits BETA (row 15 -> already visible at bottom yBase=16? No, 15 < 16 -> scrolls to 15).
        let current = state.commitSearch(
            .matches(ranges: beta.ranges, truncated: false, identity: beta.identity),
            generation: g2
        )
        XCTAssertEqual(current.status, .ready)
        XCTAssertEqual(current.generation, 2)
        XCTAssertEqual(current.scrollState.topLine, 15)

        // Stale navigation for gen 1 returns .superseded without changing gen 2.
        let staleNav = state.navigateSearch(.next, generation: g1)
        XCTAssertEqual(staleNav.status, .superseded)
        XCTAssertEqual(staleNav.generation, 1)
        XCTAssertEqual(state.scrollState.topLine, 15)

        // Clear and invalidRegex clear highlights WITHOUT moving viewport.
        let g3 = state.allocateSearchGeneration()
        let cleared = state.commitSearch(.cleared, generation: g3)
        XCTAssertEqual(cleared.status, .cleared)
        XCTAssertEqual(cleared.scrollState, current.scrollState)
        XCTAssertEqual(state.scrollState.topLine, 15)

        var frame = TerminalRenderFrame()
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertTrue(frame.searchHighlights.isEmpty)
        XCTAssertNil(frame.currentSearchHighlight)

        let g4 = state.allocateSearchGeneration()
        let invalid = state.commitSearch(.invalidRegex, generation: g4)
        XCTAssertEqual(invalid.status, .invalidRegex)
        XCTAssertEqual(invalid.scrollState, current.scrollState)
        XCTAssertEqual(state.scrollState.topLine, 15)
    }

    @MainActor
    func testFullBufferTrimTranslatesSurvivingHitsAndInvalidatesEvictedHits() {
        let state = TerminalStateGuard(options: .init(cols: 40, rows: 4, scrollback: 10))
        let source = TerminalRenderSource(state: state)
        // Capacity = 14 lines. Rows 0..4 filler, rows 6 & 10 contain NEEDLE.
        for i in 0..<13 {
            if i == 6 || i == 10 {
                feed("line-\(i) NEEDLE\r\n", into: state)
            } else {
                feed("line-\(i) filler\r\n", into: state)
            }
        }
        let captured = captureMatches("NEEDLE", in: state)
        XCTAssertEqual(captured.ranges.count, 2)

        let g = state.allocateSearchGeneration()
        let commit = state.commitSearch(
            .matches(ranges: captured.ranges, truncated: false, identity: captured.identity),
            generation: g
        )
        XCTAssertEqual(commit.status, .ready)
        let builds = state.highlightIndexBuildCount

        // Push 2 more lines so buffer trims 2 oldest filler lines (rows 0..1 evicted).
        // Surviving NEEDLE rows shift from 6,10 -> 4,8.
        feed("extra-1\r\nextra-2\r\n", into: state)
        let nav = state.navigateSearch(.next, generation: 1)
        XCTAssertEqual(nav.status, .ready)
        XCTAssertEqual(nav.currentIndex, 1)
        XCTAssertEqual(nav.matchRows, [4, 8])
        XCTAssertEqual(nav.totalRows, 14)
        XCTAssertEqual(state.highlightIndexBuildCount, builds)

        var frame = TerminalRenderFrame()
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.currentSearchHighlight?.startRow, 8)

        // Now push 6 more lines so first NEEDLE (was at row 4) is evicted from scrollback!
        for i in 0..<6 { feed("evict-\(i)\r\n", into: state) }
        let scrollBefore = state.scrollState
        let stale = state.navigateSearch(.next, generation: 1)
        XCTAssertEqual(stale.status, .stale)
        XCTAssertEqual(stale.matchCount, 0)
        XCTAssertNil(stale.currentIndex)
        XCTAssertTrue(stale.matchRows.isEmpty)
        XCTAssertEqual(stale.totalRows, 0)
        XCTAssertEqual(stale.scrollState, scrollBefore)
        XCTAssertEqual(state.scrollState, scrollBefore)

        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertTrue(frame.searchHighlights.isEmpty)
        XCTAssertNil(frame.currentSearchHighlight)
    }

    @MainActor
    func testAlternateScreenRoundTripReflowED3AndRecycledRowsInvalidateSearch() {
        // 1. Alternate screen switch AND return to normal MUST NOT resurrect old highlights.
        do {
            let state = TerminalStateGuard(options: .init(cols: 40, rows: 4, scrollback: 20))
            let source = TerminalRenderSource(state: state)
            feed("alpha\r\nbeta\r\nalpha\r\n", into: state)
            let cap = captureMatches("alpha", in: state)
            let g = state.allocateSearchGeneration()
            XCTAssertEqual(
                state.commitSearch(.matches(ranges: cap.ranges, truncated: false, identity: cap.identity), generation: g).status,
                .ready
            )

            feed("\u{1B}[?1049hALT SCREEN\u{1B}[?1049l", into: state)
            var frame = TerminalRenderFrame()
            XCTAssertTrue(source.copyFrame(into: &frame))
            XCTAssertTrue(frame.searchHighlights.isEmpty, "Returning from alt screen must never resurrect old highlights")
            XCTAssertNil(frame.currentSearchHighlight)

            let nav = state.navigateSearch(.next, generation: g)
            XCTAssertEqual(nav.status, .stale)
        }

        // 2. Width reflow invalidates pre-reflow highlights and returns .stale.
        do {
            let state = TerminalStateGuard(options: .init(cols: 40, rows: 4, scrollback: 20))
            let source = TerminalRenderSource(state: state)
            feed("first alpha line\r\nsecond alpha line\r\n", into: state)
            let cap = captureMatches("alpha", in: state)
            let g = state.allocateSearchGeneration()
            XCTAssertEqual(
                state.commitSearch(.matches(ranges: cap.ranges, truncated: false, identity: cap.identity), generation: g).status,
                .ready
            )

            state.resize(cols: 20, rows: 4)
            var frame = TerminalRenderFrame()
            XCTAssertTrue(source.copyFrame(into: &frame))
            XCTAssertTrue(frame.searchHighlights.isEmpty)
            XCTAssertNil(frame.currentSearchHighlight)
            XCTAssertEqual(state.navigateSearch(.next, generation: g).status, .stale)
        }

        // 3. ED 3 preserves monotonic generation watermark (gen 2 -> .stale, older gen 1 -> .superseded).
        do {
            let state = TerminalStateGuard(options: .init(cols: 40, rows: 4, scrollback: 20))
            for i in 0..<8 { feed("line-\(i) hit\r\n", into: state) }
            let cap = captureMatches("hit", in: state)
            let g1 = state.allocateSearchGeneration()
            let g2 = state.allocateSearchGeneration()
            XCTAssertEqual(
                state.commitSearch(.matches(ranges: cap.ranges, truncated: false, identity: cap.identity), generation: g2).status,
                .ready
            )
            feed("\u{1B}[3J", into: state)
            XCTAssertEqual(state.navigateSearch(.next, generation: g2).status, .stale)
            XCTAssertEqual(state.navigateSearch(.next, generation: g1).status, .superseded)
        }

        // 4. Scroll-region splice (DECSTBM) / in-place overwrite (recycled row) returns .stale.
        do {
            let state = TerminalStateGuard(options: .init(cols: 40, rows: 5, scrollback: 20))
            let source = TerminalRenderSource(state: state)
            feed("r0\r\nr1 hit\r\nr2 hit\r\nr3\r\nr4", into: state)
            let cap = captureMatches("hit", in: state)
            let g = state.allocateSearchGeneration()
            XCTAssertEqual(
                state.commitSearch(.matches(ranges: cap.ranges, truncated: false, identity: cap.identity), generation: g).status,
                .ready
            )
            // Scroll region rows 2..4 (1-based) and scroll up 1 line: replaces r1/r2 without bumping linesTop!
            feed("\u{1B}[2;4r\u{1B}[4;1H\r\n", into: state)
            var frame = TerminalRenderFrame()
            XCTAssertTrue(source.copyFrame(into: &frame))
            XCTAssertEqual(state.navigateSearch(.next, generation: g).status, .stale)
        }

        // 5. Existing selection is never cleared or modified by search commit, navigate, or clear.
        do {
            let state = TerminalStateGuard(options: .init(cols: 40, rows: 4, scrollback: 20))
            feed("hello world hello\r\n", into: state)
            let selection = TerminalSelectionRange(startRow: 0, startCol: 6, endRow: 0, endCol: 11)
            state.setSelection(selection)
            let cap = captureMatches("hello", in: state)
            let g1 = state.allocateSearchGeneration()
            XCTAssertEqual(
                state.commitSearch(.matches(ranges: cap.ranges, truncated: false, identity: cap.identity), generation: g1).status,
                .ready
            )
            XCTAssertEqual(state.selectionSnapshot(), selection)
            XCTAssertEqual(state.navigateSearch(.next, generation: g1).status, .ready)
            XCTAssertEqual(state.selectionSnapshot(), selection)
            let g2 = state.allocateSearchGeneration()
            XCTAssertEqual(state.commitSearch(.cleared, generation: g2).status, .cleared)
            XCTAssertEqual(state.selectionSnapshot(), selection)
        }
    }

    @MainActor
    func testRevokedRenderAccessBlocksSearchCommitAndNavigation() {
        let state = TerminalStateGuard(options: .init(cols: 40, rows: 4, scrollback: 20))
        feed("secret hit\r\n", into: state)
        let cap = captureMatches("secret", in: state)
        state.revokeRenderAccess()
        let g = state.allocateSearchGeneration()
        let commit = state.commitSearch(
            .matches(ranges: cap.ranges, truncated: false, identity: cap.identity),
            generation: g
        )
        XCTAssertEqual(commit.status, .cleared)
        XCTAssertEqual(commit.matchCount, 0)
        XCTAssertEqual(state.navigateSearch(.next, generation: g).status, .cleared)
    }

    @MainActor
    func testSameWidthHeightResizeThenInPlaceOverwriteInvalidatesAndRevokesHighlights() {
        let state = TerminalStateGuard(options: .init(cols: 40, rows: 4, scrollback: 20))
        let source = TerminalRenderSource(state: state)
        feed("r0\r\nr1 NEEDLE\r\nr2 NEEDLE\r\nr3", into: state)
        let cap = captureMatches("NEEDLE", in: state)
        XCTAssertEqual(cap.ranges.count, 2)

        let g = state.allocateSearchGeneration()
        let commit = state.commitSearch(
            .matches(ranges: cap.ranges, truncated: false, identity: cap.identity),
            generation: g
        )
        XCTAssertEqual(commit.status, .ready)
        XCTAssertEqual(commit.matchCount, 2)

        // Same width, different height (no width reflow), then overwrite hit row 1 in place without destructive erase.
        state.resize(cols: 40, rows: 6)
        feed("\u{1B}[2;1Hr1 XXXXXX", into: state)

        var frame = TerminalRenderFrame()
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertTrue(frame.searchHighlights.isEmpty, "Overwritten hit after height resize must not stay highlighted")
        XCTAssertNil(frame.currentSearchHighlight)

        let scrollBefore = state.scrollState
        let nav = state.navigateSearch(.next, generation: g)
        XCTAssertEqual(nav.status, .stale)
        XCTAssertEqual(nav.matchCount, 0)
        XCTAssertNil(nav.currentIndex)
        XCTAssertEqual(nav.scrollState, scrollBefore)
        XCTAssertEqual(state.scrollState, scrollBefore)
    }

    @MainActor
    func testMiddleHitOverwrittenWithTargetAndBoundariesIntactInvalidatesSearch() {
        let state = TerminalStateGuard(options: .init(cols: 40, rows: 6, scrollback: 20))
        let source = TerminalRenderSource(state: state)
        feed("r0 MATCH\r\nr1 pad\r\nr2 MATCH\r\nr3 pad\r\nr4 MATCH", into: state)
        let cap = captureMatches("MATCH", in: state)
        XCTAssertEqual(cap.ranges.count, 3)

        let g = state.allocateSearchGeneration()
        let commit = state.commitSearch(
            .matches(ranges: cap.ranges, truncated: false, identity: cap.identity),
            generation: g
        )
        XCTAssertEqual(commit.status, .ready)
        XCTAssertEqual(commit.matchCount, 3)
        XCTAssertEqual(commit.currentIndex, 0)

        // Overwrite ONLY middle hit (row 2); first boundary (row 0) and last/target boundary (row 4) stay untouched.
        feed("\u{1B}[3;1Hr2 XXXXX", into: state)

        var frame = TerminalRenderFrame()
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertTrue(frame.searchHighlights.isEmpty, "Middle-hit overwrite must revoke all highlights")
        XCTAssertNil(frame.currentSearchHighlight)

        // Navigating previous targets index 2 (row 4), which itself is untouched along with first/last anchors.
        let scrollBefore = state.scrollState
        let nav = state.navigateSearch(.previous, generation: g)
        XCTAssertEqual(nav.status, .stale)
        XCTAssertEqual(nav.matchCount, 0)
        XCTAssertNil(nav.currentIndex)
        XCTAssertEqual(nav.scrollState, scrollBefore)
        XCTAssertEqual(state.scrollState, scrollBefore)
    }

    @MainActor
    func testED3AndRISPreserveGuardOwnedGenerationMonotonicity() {
        let state = TerminalStateGuard(options: .init(cols: 40, rows: 4, scrollback: 20))
        let other = TerminalStateGuard(options: .init(cols: 40, rows: 4, scrollback: 20))
        for i in 0..<8 { feed("line-\(i) hit\r\n", into: state) }
        let cap1 = captureMatches("hit", in: state)

        let g1 = state.allocateSearchGeneration()
        let g2 = state.allocateSearchGeneration()
        XCTAssertEqual(g1, 1)
        XCTAssertEqual(g2, 2)
        // Independent guard instances have independent stored generation counters.
        XCTAssertEqual(other.allocateSearchGeneration(), 1)
        XCTAssertEqual(state.latestSearchGeneration, 2)

        XCTAssertEqual(
            state.commitSearch(.matches(ranges: cap1.ranges, truncated: false, identity: cap1.identity), generation: g2).status,
            .ready
        )

        // ED 3 resets TerminalViewport, but guard-owned generation survives.
        feed("\u{1B}[3J", into: state)
        XCTAssertEqual(state.latestSearchGeneration, g2)
        XCTAssertEqual(
            state.commitSearch(.matches(ranges: cap1.ranges, truncated: false, identity: cap1.identity), generation: g1).status,
            .superseded
        )
        XCTAssertEqual(state.navigateSearch(.next, generation: g1).status, .superseded)
        XCTAssertEqual(state.navigateSearch(.next, generation: g2).status, .stale)

        // RIS (ESC c) resets TerminalViewport + normalBuffer, but guard-owned generation still survives.
        for i in 0..<6 { feed("ris-\(i) hit\r\n", into: state) }
        let cap2 = captureMatches("hit", in: state)
        let g3 = state.allocateSearchGeneration()
        let g4 = state.allocateSearchGeneration()
        XCTAssertEqual(g3, 3)
        XCTAssertEqual(g4, 4)
        XCTAssertEqual(
            state.commitSearch(.matches(ranges: cap2.ranges, truncated: false, identity: cap2.identity), generation: g4).status,
            .ready
        )

        feed("\u{1B}c", into: state)
        XCTAssertEqual(state.latestSearchGeneration, g4)
        XCTAssertEqual(
            state.commitSearch(.matches(ranges: cap2.ranges, truncated: false, identity: cap2.identity), generation: g3).status,
            .superseded
        )
        XCTAssertEqual(state.navigateSearch(.next, generation: g3).status, .superseded)
        XCTAssertEqual(state.navigateSearch(.next, generation: g4).status, .stale)
        XCTAssertEqual(state.allocateSearchGeneration(), 5)
    }
}
