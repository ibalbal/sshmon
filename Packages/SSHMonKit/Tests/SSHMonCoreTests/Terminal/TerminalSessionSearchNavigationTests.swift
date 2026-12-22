#if DEBUG
import Foundation
import os
import SwiftTerm
import XCTest
@testable import SSHMonCore

@MainActor
final class TerminalSessionSearchNavigationTests: XCTestCase {
    func makeSession(
        script: [AirTTYTerminalEvent] = [],
        size: TerminalSize = TerminalSize(cols: 80, rows: 6),
        scrollbackLines: Int = 2_000,
        scheduler: ManualTerminalSessionScheduler = ManualTerminalSessionScheduler(),
        onDemand: @escaping @Sendable () -> Void = {},
        platformCallbacks: TerminalSessionPlatformCallbacks = .init()
    ) -> (TerminalSessionCore, FakeTerminalPTYTransport) {
        let fake = FakeTerminalPTYTransport(script: script, onDemand: onDemand)
        let session = TerminalSessionCore(
            transport: fake,
            appearance: makeIsolatedAppearance(scrollbackLines: scrollbackLines),
            checkpoints: makeIsolatedCheckpointStore().store,
            checkpointing: nil,
            hostingResolver: TestHostingResolver(.localDaemon),
            opening: .new,
            initialSize: size,
            platformCallbacks: platformCallbacks,
            scheduler: scheduler
        )
        return (session, fake)
    }

    func feed(_ text: String, to session: TerminalSessionCore) {
        session.driver.parserQueue.sync { [state = session.stateGuard] in
            var bytes = Array(text.utf8)[...]
            while !bytes.isEmpty {
                let n = state.feed(bytes)
                guard n > 0 else { return XCTFail("Parser made no progress") }
                bytes = bytes.dropFirst(n)
            }
        }
    }

    private func makeCheckpoint(
        id: UUID = UUID(),
        context: TestCheckpointSpec = makeTestCheckpointContext(),
        size: TerminalSize = .init(cols: 80, rows: 6),
        payload: String
    ) throws -> TerminalCheckpoint {
        let guardState = TerminalStateGuard(options: TerminalOptions(cols: size.cols, rows: size.rows, scrollback: 2_000))
        var bytes = Array(payload.utf8)[...]
        while !bytes.isEmpty {
            let n = guardState.feed(bytes)
            guard n > 0 else { break }
            bytes = bytes.dropFirst(n)
        }
        _ = guardState.drainEvents()
        return TerminalCheckpoint(
            sessionID: id, ptySessionID: "pty-hist", streamOffset: UInt64(payload.utf8.count),
            shellGeneration: 1, accountID: context.accountID, hostNodeID: context.hostNodeID,
            cols: size.cols, rows: size.rows, state: try guardState.serializeState(),
            title: "Archived", workingDirectory: "/archive",
            savedAt: Date(timeIntervalSince1970: 1_700_000_200)
        )
    }

    func testQueryModesInvalidRegexClearAndNoMatchesPreserveViewport() async {
        let (session, _) = makeSession(size: .init(cols: 80, rows: 5))
        let body = (0..<20).map { "Row-\($0) Alpha beta\($0)" }.joined(separator: "\r\n") + "\r\n"
        feed(body, to: session)
        session.scroll(.toLine(7))
        XCTAssertEqual(session.state.scroll.topLine, 7)

        // Case-insensitive search selects index 0 (row 0) and scrolls minimally to 0.
        let insensitive = await session.search(TerminalSearchQuery(text: "alpha", caseSensitive: false))
        XCTAssertEqual(
            insensitive,
            TerminalSearchSummary(
                generation: 1, matchCount: 20, currentIndex: 0, truncated: false, status: .ready,
                matchRows: Array(0..<20), totalRows: 21
            )
        )
        XCTAssertEqual(session.state.scroll.topLine, 0)

        // Move to row 6, then invalid regex -> .invalidRegex, clears highlights, does NOT scroll.
        session.scroll(.toLine(6))
        let invalid = await session.search(TerminalSearchQuery(text: "[unclosed", caseSensitive: true, isRegex: true))
        XCTAssertEqual(invalid, TerminalSearchSummary(generation: 2, matchCount: 0, currentIndex: nil, truncated: false, status: .invalidRegex))
        XCTAssertEqual(session.state.scroll.topLine, 6)
        var frame = TerminalRenderFrame()
        XCTAssertTrue(session.renderSource.copyFrame(into: &frame))
        XCTAssertTrue(frame.searchHighlights.isEmpty)
        XCTAssertNil(frame.currentSearchHighlight)

        // Valid regex beta10..beta19: first hit is row 10, already visible in 6..<11 -> NO scroll.
        let regexHit = await session.search(TerminalSearchQuery(text: "beta1[0-9]", caseSensitive: true, isRegex: true))
        XCTAssertEqual(
            regexHit,
            TerminalSearchSummary(
                generation: 3, matchCount: 10, currentIndex: 0, truncated: false, status: .ready,
                matchRows: Array(10..<20), totalRows: 21
            )
        )
        XCTAssertEqual(session.state.scroll.topLine, 6)

        // Case-sensitive miss -> .noMatches, clears highlights, does NOT scroll.
        let miss = await session.search(TerminalSearchQuery(text: "alpha", caseSensitive: true))
        XCTAssertEqual(miss, TerminalSearchSummary(generation: 4, matchCount: 0, currentIndex: nil, truncated: false, status: .noMatches))
        XCTAssertEqual(session.state.scroll.topLine, 6)
        _ = session.renderSource.copyFrame(into: &frame)
        XCTAssertTrue(frame.searchHighlights.isEmpty)

        // Empty query and nil query both allocate new generations and return .cleared without scrolling.
        let empty = await session.search(TerminalSearchQuery(text: ""))
        XCTAssertEqual(empty, TerminalSearchSummary(generation: 5, matchCount: 0, currentIndex: nil, truncated: false, status: .cleared))
        XCTAssertEqual(session.state.scroll.topLine, 6)

        let cleared = await session.search(nil)
        XCTAssertEqual(cleared, TerminalSearchSummary(generation: 6, matchCount: 0, currentIndex: nil, truncated: false, status: .cleared))
        XCTAssertEqual(session.state.scroll.topLine, 6)
        let moveCleared = await session.moveSearch(.next, generation: cleared.generation)
        XCTAssertEqual(moveCleared.status, .cleared)
    }

    func testExactHitCountsZeroOneTenThousandAndTruncatedAtTenThousandOne() async {
        let (small, _) = makeSession(size: .init(cols: 80, rows: 5))
        feed("unique-token\r\n", to: small)
        let zero = await small.search(TerminalSearchQuery(text: "absent"))
        XCTAssertEqual(zero, TerminalSearchSummary(generation: 1, matchCount: 0, currentIndex: nil, truncated: false, status: .noMatches))

        let one = await small.search(TerminalSearchQuery(text: "unique-token"))
        XCTAssertEqual(
            one,
            TerminalSearchSummary(
                generation: 2, matchCount: 1, currentIndex: 0, truncated: false, status: .ready,
                matchRows: [0], totalRows: 5
            )
        )
        let stayNext = await small.moveSearch(.next, generation: one.generation)
        XCTAssertEqual(stayNext, one)
        let stayPrev = await small.moveSearch(.previous, generation: one.generation)
        XCTAssertEqual(stayPrev, one)

        // Exactly 10,000 hits (400 * 25) -> truncated MUST be false.
        let (exact, _) = makeSession(size: .init(cols: 80, rows: 5), scrollbackLines: 2_000)
        let row25 = String(repeating: "aa ", count: 25) + "\r\n"
        feed(String(repeating: row25, count: 400), to: exact)
        let expected10kRows = (0..<400).flatMap { Array(repeating: $0, count: 25) }
        let exactSummary = await exact.search(TerminalSearchQuery(text: "aa", caseSensitive: true))
        XCTAssertEqual(
            exactSummary,
            TerminalSearchSummary(
                generation: 1, matchCount: 10_000, currentIndex: 0, truncated: false, status: .ready,
                matchRows: expected10kRows, totalRows: 401
            )
        )

        // 10,001st hit exists -> capped at 10,000 with truncated == true.
        feed("aa\r\n", to: exact)
        let overflow = await exact.search(TerminalSearchQuery(text: "aa", caseSensitive: true))
        XCTAssertEqual(
            overflow,
            TerminalSearchSummary(
                generation: 2, matchCount: 10_000, currentIndex: 0, truncated: true, status: .ready,
                matchRows: expected10kRows, totalRows: 402
            )
        )
    }

    func testInitialSelectionCyclicAndRapidConsecutiveNavigationOrder() async {
        let (session, _) = makeSession(size: .init(cols: 60, rows: 4))
        let lines = (0..<24).map { [1, 3, 10, 18].contains($0) ? "row-\($0) HIT" : "row-\($0) plain" }
        feed(lines.joined(separator: "\r\n") + "\r\n", to: session)

        let first = await session.search(TerminalSearchQuery(text: "HIT", caseSensitive: true))
        XCTAssertEqual(
            first,
            TerminalSearchSummary(
                generation: 1, matchCount: 4, currentIndex: 0, truncated: false, status: .ready,
                matchRows: [1, 3, 10, 18], totalRows: 25
            )
        )
        XCTAssertEqual(session.state.scroll.topLine, 1)

        // Rapid consecutive navigation executes strictly in MainActor acceptance order (no Task.yield):
        // 0 -> 1 -> 2 -> 3 -> 0 (wrap) -> 3 (wrap back).
        let g = first.generation
        let queue = session.driver.parserQueue
        queue.suspend()
        let t1 = Task { @MainActor in await session.moveSearch(.next, generation: g) }
        let t2 = Task { @MainActor in await session.moveSearch(.next, generation: g) }
        let t3 = Task { @MainActor in await session.moveSearch(.next, generation: g) }
        let t4 = Task { @MainActor in await session.moveSearch(.next, generation: g) }
        let t5 = Task { @MainActor in await session.moveSearch(.previous, generation: g) }
        let release = Task { @MainActor in queue.resume() }

        let (r1, r2, r3, r4, r5, _) = await (t1.value, t2.value, t3.value, t4.value, t5.value, release.value)
        XCTAssertEqual([r1.currentIndex, r2.currentIndex, r3.currentIndex, r4.currentIndex, r5.currentIndex], [1, 2, 3, 0, 3])
        XCTAssertEqual(r5.status, .ready)
        XCTAssertEqual(session.state.scroll.topLine, 15)

        var frame = TerminalRenderFrame()
        XCTAssertTrue(session.renderSource.copyFrame(into: &frame))
        XCTAssertEqual(frame.currentSearchHighlight?.startRow, 18)
    }

    func testMinimalScrollInputFollowPrecedenceAndSelectionPreservation() async {
        let followCount = OSAllocatedUnfairLock(initialState: 0)
        let scheduler = ManualTerminalSessionScheduler()
        let demand = DemandLatch()
        let body = (0..<30).map { $0 == 2 ? "row-2 ANCHOR" : "row-\($0) body" }.joined(separator: "\r\n") + "\r\n"
        let seg = makeOutputSegment(body, kind: .live, at: 0)
        let (session, fake) = makeSession(
            script: [
                .attached(makeTestAttachedInfo()),
                .controlChanged(AirTTYPTYControlState(role: .controller, writeMode: "exclusive", controllerDeviceName: "Mac")),
                .output(seg),
            ],
            size: .init(cols: 60, rows: 5),
            scheduler: scheduler,
            onDemand: { demand.signal() },
            platformCallbacks: TerminalSessionPlatformCallbacks(
                inputFollowRequested: { followCount.withLock { $0 += 1 } }
            )
        )
        session.start()
        await demand.wait(count: 4)
        await session.waitUntilParserIdle()

        let sel = TerminalSelectionRange(startRow: 28, startCol: 0, endRow: 28, endCol: 6)
        session.select(.range(sel))
        XCTAssertEqual(session.stateGuard.selectionSnapshot(), sel)

        session.scroll(.toLine(10))
        let queue = session.driver.parserQueue
        queue.suspend()
        session.send(.text("x"))
        let searchTask = Task { @MainActor in
            await session.search(TerminalSearchQuery(text: "ANCHOR", caseSensitive: true))
        }
        let release = Task { @MainActor in queue.resume() }

        let (summary, _) = await (searchTask.value, release.value)
        await session.waitUntilParserIdle()
        XCTAssertEqual(summary.status, .ready)
        XCTAssertEqual(session.state.scroll.topLine, 2)
        XCTAssertEqual(followCount.withLock { $0 }, 0)
        XCTAssertEqual(session.stateGuard.selectionSnapshot(), sel)

        await fake.finishStream()
        await session.detach()
    }

    func testSupersededSearchAndNavigationNeverOverwriteNewerResult() async {
        let (session, _) = makeSession(size: .init(cols: 60, rows: 5))
        let body = (0..<25).map { i -> String in
            i == 1 ? "row-1 FIRST" : (i == 20 ? "row-20 SECOND" : "row-\(i) filler")
        }.joined(separator: "\r\n") + "\r\n"
        feed(body, to: session)

        let queue = session.driver.parserQueue
        queue.suspend()
        let slowFirst = Task { @MainActor in await session.search(TerminalSearchQuery(text: "FIRST", caseSensitive: true)) }
        let newerSecond = Task { @MainActor in await session.search(TerminalSearchQuery(text: "SECOND", caseSensitive: true)) }
        let release = Task { @MainActor in queue.resume() }

        let (r1, r2, _) = await (slowFirst.value, newerSecond.value, release.value)
        XCTAssertEqual(r1, TerminalSearchSummary(generation: 1, matchCount: 0, currentIndex: nil, truncated: false, status: .superseded))
        XCTAssertEqual(
            r2,
            TerminalSearchSummary(
                generation: 2, matchCount: 1, currentIndex: 0, truncated: false, status: .ready,
                matchRows: [20], totalRows: 26
            )
        )
        XCTAssertEqual(session.state.scroll.topLine, 20)

        var frame = TerminalRenderFrame()
        XCTAssertTrue(session.renderSource.copyFrame(into: &frame))
        XCTAssertEqual(frame.currentSearchHighlight?.startRow, 20)

        let navOld = await session.moveSearch(.next, generation: r1.generation)
        XCTAssertEqual(navOld, TerminalSearchSummary(generation: 1, matchCount: 0, currentIndex: nil, truncated: false, status: .superseded))
        XCTAssertEqual(session.state.scroll.topLine, 20)
    }

    func testFullBufferTrimReflowAltScreenRoundTripAndRecycledRows() async {
        // 1. Full buffer trim (min scrollback 1,000 + 4 rows = 1,004 capacity):
        // surviving hits translate deterministically; evicting a recorded hit returns .stale and revokes.
        do {
            let (session, _) = makeSession(size: .init(cols: 40, rows: 4), scrollbackLines: 1_000)
            var buf = ""
            for i in 0..<1_003 {
                buf += (i == 2 || i == 998) ? "r\(i) MARK\r\n" : "r\(i) pad\r\n"
            }
            feed(buf, to: session)
            let beforeTop = session.driver.parserQueue.sync { session.stateGuard.readContent { $0.buffer.linesTop } }
            XCTAssertEqual(beforeTop, 0)

            let found = await session.search(TerminalSearchQuery(text: "MARK", caseSensitive: true))
            XCTAssertEqual(found.status, .ready)
            XCTAssertEqual(found.matchCount, 2)

            // Trim 2 oldest filler rows -> linesTop 0 -> 2; surviving hits shift 2,998 -> 0,996.
            feed("tail1\r\ntail2\r\n", to: session)
            let midTop = session.driver.parserQueue.sync { session.stateGuard.readContent { $0.buffer.linesTop } }
            XCTAssertEqual(midTop, 2)

            let moved = await session.moveSearch(.next, generation: found.generation)
            XCTAssertEqual(moved.status, .ready)
            XCTAssertEqual(moved.currentIndex, 1)
            var frame = TerminalRenderFrame()
            XCTAssertTrue(session.renderSource.copyFrame(into: &frame))
            XCTAssertEqual(frame.currentSearchHighlight?.startRow, 996)

            // Trim 1 more row -> first hit (was local row 0) evicted -> .stale & revoked, no auto-re-search.
            feed("evict\r\n", to: session)
            let stale = await session.moveSearch(.next, generation: found.generation)
            XCTAssertEqual(stale, TerminalSearchSummary(generation: found.generation, matchCount: 0, currentIndex: nil, truncated: false, status: .stale))
            XCTAssertTrue(session.renderSource.copyFrame(into: &frame))
            XCTAssertTrue(frame.searchHighlights.isEmpty)
            XCTAssertNil(frame.currentSearchHighlight)
            let stillStale = await session.moveSearch(.previous, generation: found.generation)
            XCTAssertEqual(stillStale.status, .stale)
        }

        // 2. Width reflow -> .stale & highlights revoked.
        do {
            let (session, _) = makeSession(size: .init(cols: 60, rows: 4))
            feed("first reflow target\r\nsecond reflow target\r\n", to: session)
            let found = await session.search(TerminalSearchQuery(text: "target", caseSensitive: true))
            XCTAssertEqual(found.status, .ready)
            session.driver.parserQueue.sync { session.stateGuard.resize(cols: 20, rows: 4) }
            let stale = await session.moveSearch(.next, generation: found.generation)
            XCTAssertEqual(stale.status, .stale)
        }

        // 3. Alt screen switch and return to normal -> old highlights NEVER resurrect & .stale.
        do {
            let (session, _) = makeSession(size: .init(cols: 60, rows: 4))
            feed("normal hit one\r\nnormal hit two\r\n", to: session)
            let found = await session.search(TerminalSearchQuery(text: "hit", caseSensitive: true))
            XCTAssertEqual(found.status, .ready)
            feed("\u{1B}[?1049hALT\u{1B}[?1049l", to: session)
            var frame = TerminalRenderFrame()
            XCTAssertTrue(session.renderSource.copyFrame(into: &frame))
            XCTAssertTrue(frame.searchHighlights.isEmpty)
            XCTAssertNil(frame.currentSearchHighlight)
            let stale = await session.moveSearch(.next, generation: found.generation)
            XCTAssertEqual(stale.status, .stale)
        }

        // 4. Recycled / overwritten rows (ED 2 and non-zero DECSTBM scroll region) -> .stale.
        for mutation in ["\u{1B}[2J\u{1B}[Hnew\r\nmore\r\n", "\u{1B}[2;4r\u{1B}[4;1H\r\n"] {
            let (session, _) = makeSession(size: .init(cols: 60, rows: 4))
            feed("line0 pad\r\nline1 KEEP\r\nline2 KEEP\r\nline3 pad", to: session)
            let found = await session.search(TerminalSearchQuery(text: "KEEP", caseSensitive: true))
            XCTAssertEqual(found.status, .ready)
            feed(mutation, to: session)
            let stale = await session.moveSearch(.next, generation: found.generation)
            XCTAssertEqual(stale.status, .stale)
        }
    }

    func testWideCombiningUTF16AndSoftWrappedCoordinates() async {
        let (session, _) = makeSession(size: .init(cols: 40, rows: 5))
        feed("你好🚀e\u{0301}XYZ\r\n", to: session)
        // Columns: 你(0..<2), 好(2..<4), 🚀(4..<6), é(6..<7), X(7..<8), Y(8..<9), Z(9..<10)
        var frame = TerminalRenderFrame()

        let cjk = await session.search(TerminalSearchQuery(text: "好🚀", caseSensitive: true))
        XCTAssertEqual(cjk.status, .ready)
        XCTAssertTrue(session.renderSource.copyFrame(into: &frame))
        XCTAssertEqual(frame.currentSearchHighlight, TerminalHighlightRange(startRow: 0, startCol: 2, endRow: 0, endCol: 6))

        let afterCombining = await session.search(TerminalSearchQuery(text: "XYZ", caseSensitive: true))
        XCTAssertEqual(afterCombining.status, .ready)
        XCTAssertTrue(session.renderSource.copyFrame(into: &frame))
        XCTAssertEqual(frame.currentSearchHighlight, TerminalHighlightRange(startRow: 0, startCol: 7, endRow: 0, endCol: 10))

        let combining = await session.search(TerminalSearchQuery(text: "e\u{0301}X", caseSensitive: true))
        XCTAssertEqual(combining.status, .ready)
        XCTAssertTrue(session.renderSource.copyFrame(into: &frame))
        XCTAssertEqual(frame.currentSearchHighlight, TerminalHighlightRange(startRow: 0, startCol: 6, endRow: 0, endCol: 8))

        // Soft-wrapped match spanning row 0 and row 1 on cols = 10.
        let (wrapped, _) = makeSession(size: .init(cols: 10, rows: 4))
        feed("12345678hello_world", to: wrapped)
        let span = await wrapped.search(TerminalSearchQuery(text: "hello_world", caseSensitive: true))
        XCTAssertEqual(span.status, .ready)
        XCTAssertEqual(span.matchCount, 1)
        var wFrame = TerminalRenderFrame()
        XCTAssertTrue(wrapped.renderSource.copyFrame(into: &wFrame))
        XCTAssertEqual(wFrame.currentSearchHighlight, TerminalHighlightRange(startRow: 0, startCol: 8, endRow: 1, endCol: 9))
    }

    func testHistoryOnlyEndedAndReadOnlyObserverSessionsSupportSearchNavigation() async throws {
        // 1. History-only restored session.
        let ctx = makeTestCheckpointContext()
        let payload = (0..<20).map { "Hist-\($0) token" }.joined(separator: "\r\n") + "\r\n"
        let cp = try makeCheckpoint(context: ctx, size: .init(cols: 60, rows: 5), payload: payload)
        let store = makeIsolatedCheckpointStore().store
        let historyCore = TerminalSessionCore(
            id: cp.sessionID, transport: FakeTerminalPTYTransport(), appearance: makeIsolatedAppearance(),
            checkpoints: store, checkpointing: ctx.signedIn(to: store),
            hostingResolver: TestHostingResolver(.localDaemon), restoring: cp,
            restorationMode: .historyOnly, initialSize: .init(cols: 60, rows: 5)
        )
        historyCore.start()
        let ready = await waitUntil(historyCore) { $0.state.isHistoryOnly }
        XCTAssertTrue(ready)

        let hSearch = await historyCore.search(TerminalSearchQuery(text: "token", caseSensitive: true))
        XCTAssertEqual(
            hSearch,
            TerminalSearchSummary(
                generation: 1, matchCount: 20, currentIndex: 0, truncated: false, status: .ready,
                matchRows: Array(0..<20), totalRows: 21
            )
        )
        XCTAssertEqual(historyCore.state.scroll.topLine, 0)
        let hPrev = await historyCore.moveSearch(.previous, generation: hSearch.generation)
        XCTAssertEqual(hPrev.currentIndex, 19)
        XCTAssertEqual(historyCore.state.scroll.topLine, 15)
        await historyCore.detach()

        // 2. Exclusive observer (cannot write) AND ended session support search & navigation.
        let scheduler = ManualTerminalSessionScheduler()
        let demand = DemandLatch()
        let obsBody = (0..<15).map { "Obs-\($0) findme" }.joined(separator: "\r\n") + "\r\n"
        let (obs, fakeObs) = makeSession(
            script: [
                .attached(makeTestAttachedInfo()),
                .controlChanged(AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: "iPad")),
                .output(makeOutputSegment(obsBody, kind: .live, at: 0)),
            ],
            size: .init(cols: 60, rows: 4),
            scheduler: scheduler,
            onDemand: { demand.signal() }
        )
        obs.start()
        await demand.wait(count: 4)
        await obs.waitUntilParserIdle()
        XCTAssertEqual(obs.state.controlRole, .observer)

        let obsSearch = await obs.search(TerminalSearchQuery(text: "findme", caseSensitive: true))
        XCTAssertEqual(obsSearch.status, .ready)
        XCTAssertEqual(obsSearch.matchCount, 15)

        await fakeObs.inject(.ended(exitCode: 0, error: nil))
        await obs.waitUntilParserIdle()
        let endedMove = await obs.moveSearch(.previous, generation: obsSearch.generation)
        XCTAssertEqual(endedMove.status, .ready)
        XCTAssertEqual(endedMove.currentIndex, 14)
        let endedFresh = await obs.search(TerminalSearchQuery(text: "Obs-0", caseSensitive: true))
        XCTAssertEqual(endedFresh.status, .ready)
        XCTAssertEqual(obs.state.scroll.topLine, 0)
    }

    func testRevokedSessionBlocksSearchAndNavigation() async throws {
        let (store, _) = makeIsolatedCheckpointStore()
        let transport = FakeTerminalPTYTransport()
        let session = TerminalSessionCore(
            transport: transport, appearance: makeIsolatedAppearance(), checkpoints: store,
            checkpointing: makeTestCheckpointContext().signedIn(to: store),
            hostingResolver: TestHostingResolver(.localDaemon), initialSize: .init(cols: 60, rows: 5)
        )
        session.start()
        await transport.inject(.attached(makeTestAttachedInfo(accessScope: .owner)))
        await transport.inject(.output(makeOutputSegment("secret-one\r\nsecret-two\r\n", at: 0)))
        let ready = await waitUntil(session) { $0.metrics.parsedOffset > 0 }
        XCTAssertTrue(ready)

        let before = await session.search(TerminalSearchQuery(text: "secret"))
        XCTAssertEqual(before.status, .ready)
        XCTAssertEqual(before.matchCount, 2)

        let access = try XCTUnwrap(session.checkpointAccess)
        try await store.removeAll(for: access.login)

        let afterMove = await session.moveSearch(.next, generation: before.generation)
        XCTAssertEqual(afterMove, TerminalSearchSummary(generation: before.generation, matchCount: 0, currentIndex: nil, truncated: false, status: .cleared))
        let afterSearch = await session.search(TerminalSearchQuery(text: "secret"))
        XCTAssertEqual(afterSearch.matchCount, 0)
        XCTAssertNil(afterSearch.currentIndex)
        XCTAssertEqual(afterSearch.status, .cleared)
        await transport.finishStream()
    }
}
#endif
