#if DEBUG
import Foundation
import os
import SwiftTerm
import XCTest
@testable import SSHMonCore

extension TerminalSessionSearchNavigationTests {
    func testRapidConsecutiveNavigationOrderWithoutTaskYield() async {
        let (session, _) = makeSession(size: .init(cols: 60, rows: 4))
        let lines = (0..<24).map { [1, 3, 10, 18].contains($0) ? "row-\($0) HIT" : "row-\($0) plain" }
        let body = lines.joined(separator: "\r\n") + "\r\n"

        // Repeat multiple rounds with NO Task.yield():
        // Each round accepts next, next, previous on MainActor, immediately followed on MainActor
        // by a post-acceptance parserQueue barrier (ED 3). With synchronous MainActor->parserQueue
        // enqueueing, parserQueue order is strictly [next, next, previous, ED 3] on every round.
        for round in 0..<25 {
            feed("\u{1B}c" + body, to: session)
            let first = await session.search(TerminalSearchQuery(text: "HIT", caseSensitive: true))
            XCTAssertEqual(first.status, .ready, "round \(round)")
            XCTAssertEqual(first.currentIndex, 0, "round \(round)")

            let g = first.generation
            let queue = session.driver.parserQueue
            queue.suspend()
            let t1 = Task { @MainActor in await session.moveSearch(.next, generation: g) }
            let t2 = Task { @MainActor in await session.moveSearch(.next, generation: g) }
            let t3 = Task { @MainActor in await session.moveSearch(.previous, generation: g) }
            let postBarrier = Task { @MainActor in
                queue.async { [state = session.stateGuard] in
                    _ = state.feed(Array("\u{1B}[3J".utf8)[...])
                }
                queue.resume()
            }

            let (r1, r2, r3, _) = await (t1.value, t2.value, t3.value, postBarrier.value)
            XCTAssertEqual([r1.status, r2.status, r3.status], [.ready, .ready, .ready], "round \(round)")
            XCTAssertEqual([r1.currentIndex, r2.currentIndex, r3.currentIndex], [1, 2, 1], "round \(round)")

            let afterBarrier = await session.moveSearch(.next, generation: g)
            XCTAssertEqual(afterBarrier.status, .stale, "round \(round)")
        }
    }

    func testLateReturnAfterCommitReturnsSupersededAndSyncsScrollMirror() async {
        let (session, _) = makeSession(size: .init(cols: 60, rows: 5))
        let body = (0..<25).map { i -> String in
            i == 1 ? "row-1 FIRST" : (i == 22 ? "row-22 SECOND" : "row-\(i) filler")
        }.joined(separator: "\r\n") + "\r\n"
        feed(body, to: session)
        session.scroll(.toBottom)
        let scrollBefore = session.state.scroll
        XCTAssertEqual(scrollBefore.topLine, 21)
        let publishCountBefore = session.statePublishCount

        let queue = session.driver.parserQueue
        queue.suspend()
        let oldTask = Task { @MainActor in
            await session.search(TerminalSearchQuery(text: "FIRST", caseSensitive: true))
        }
        let newTask = Task { @MainActor in
            // Runs strictly after `oldTask` has synchronously enqueued onto `parserQueue`.
            // A single `queue.sync {}` waits for `oldTask` to commit while holding MainActor so
            // `oldTask` cannot resume until after the new search allocates generation 2.
            queue.resume()
            queue.sync {}
            XCTAssertEqual(session.stateGuard.scrollState.topLine, 1)
            XCTAssertEqual(session.state.scroll, scrollBefore)

            queue.suspend()
            return await session.search(TerminalSearchQuery(text: "SECOND", caseSensitive: true))
        }

        let oldResult = await oldTask.value
        XCTAssertEqual(
            oldResult,
            TerminalSearchSummary(generation: 1, matchCount: 0, currentIndex: nil, truncated: false, status: .superseded)
        )
        // Guard is the sole scroll owner: even on .superseded completion, Core syncs state.scroll
        // to guard's actual position (row 1) instead of leaving the published mirror stale at row 21.
        XCTAssertEqual(session.stateGuard.scrollState.topLine, 1)
        XCTAssertEqual(session.state.scroll, session.stateGuard.scrollState)
        XCTAssertEqual(session.statePublishCount, publishCountBefore + 1)

        queue.resume()
        let newResult = await newTask.value
        XCTAssertEqual(
            newResult,
            TerminalSearchSummary(
                generation: 2, matchCount: 1, currentIndex: 0, truncated: false, status: .ready,
                matchRows: [22], totalRows: 26
            )
        )
        XCTAssertEqual(session.stateGuard.scrollState.topLine, 18)
        XCTAssertEqual(session.state.scroll, session.stateGuard.scrollState)
        XCTAssertEqual(session.statePublishCount, publishCountBefore + 2)
    }

    private func assertSupersededScrollThenNonScrollingQuerySyncsScrollMirror(
        replacementQuery: TerminalSearchQuery?,
        driftQuery: TerminalSearchQuery?,
        expectedStatus: TerminalSearchStatus,
        expectedMatchCount: Int,
        expectedCurrentIndex: Int?,
        expectedHighlightRow: Int?
    ) async {
        let (session, _) = makeSession(size: .init(cols: 60, rows: 5))
        let body = (0..<25).map { i -> String in
            switch i {
            case 1: "row-1 FIRST"
            case 3: "row-3 VISIBLE"
            default: "row-\(i) filler"
            }
        }.joined(separator: "\r\n") + "\r\n"
        feed(body, to: session)
        session.scroll(.toBottom)
        XCTAssertEqual(session.stateGuard.scrollState.topLine, 21)
        XCTAssertEqual(session.state.scroll.topLine, 21)

        let queue = session.driver.parserQueue
        queue.suspend()
        let oldTask = Task { @MainActor in
            await session.search(TerminalSearchQuery(text: "FIRST", caseSensitive: true))
        }
        let newTask = Task { @MainActor in
            // Wait synchronously until gen 1 commits and scrolls guard to row 1 while gen 1 has
            // not yet returned to MainActor (Core's state.scroll is still stale at row 21).
            queue.resume()
            queue.sync {}
            XCTAssertEqual(session.stateGuard.scrollState.topLine, 1)
            XCTAssertEqual(session.state.scroll.topLine, 21)

            queue.suspend()
            return await session.search(replacementQuery)
        }

        let oldResult = await oldTask.value
        XCTAssertEqual(
            oldResult,
            TerminalSearchSummary(generation: 1, matchCount: 0, currentIndex: nil, truncated: false, status: .superseded)
        )
        XCTAssertEqual(session.stateGuard.scrollState.topLine, 1)
        XCTAssertEqual(session.state.scroll, session.stateGuard.scrollState)
        let publishCountAfterSuperseded = session.statePublishCount

        queue.resume()
        let newResult = await newTask.value
        XCTAssertEqual(
            newResult,
            TerminalSearchSummary(
                generation: 2,
                matchCount: expectedMatchCount,
                currentIndex: expectedCurrentIndex,
                truncated: false,
                status: expectedStatus,
                matchRows: expectedHighlightRow.map { [$0] } ?? [],
                totalRows: expectedStatus == .ready ? 26 : 0
            )
        )
        XCTAssertEqual(session.stateGuard.scrollState.topLine, 1)
        XCTAssertEqual(session.state.scroll, session.stateGuard.scrollState)
        XCTAssertTrue(session.state.scroll.isUserScrolling)
        // Guard did not scroll again and mirror already matched -> must not emit a redundant publish.
        XCTAssertEqual(session.statePublishCount, publishCountAfterSuperseded)

        var frame = TerminalRenderFrame()
        XCTAssertTrue(session.renderSource.copyFrame(into: &frame))
        XCTAssertEqual(frame.scroll, session.stateGuard.scrollState)
        if let expectedHighlightRow {
            XCTAssertEqual(frame.currentSearchHighlight?.startRow, expectedHighlightRow)
        } else {
            XCTAssertTrue(frame.searchHighlights.isEmpty)
            XCTAssertNil(frame.currentSearchHighlight)
        }

        // Also verify the non-scrolling query itself syncs state.scroll when guard's scroll position
        // diverged beforehand (without any prior .superseded return performing the sync).
        session.scroll(.toBottom)
        let beforeDriftTop = session.state.scroll.topLine
        feed("row-25 VISIBLE_AT_BOTTOM\r\n", to: session)
        let driftedScroll = session.stateGuard.scrollState
        XCTAssertEqual(driftedScroll.topLine, beforeDriftTop + 1)
        XCTAssertEqual(session.state.scroll.topLine, beforeDriftTop)
        let publishCountBeforeDriftQuery = session.statePublishCount

        let driftResult = await session.search(driftQuery)
        XCTAssertEqual(driftResult.status, expectedStatus)
        XCTAssertEqual(session.stateGuard.scrollState, driftedScroll)
        XCTAssertEqual(session.state.scroll, driftedScroll)
        XCTAssertEqual(session.statePublishCount, publishCountBeforeDriftQuery + 1)
    }

    func testSupersededScrollFollowedByEmptyQuerySyncsScrollMirror() async {
        for emptyQuery in [nil, TerminalSearchQuery(text: "")] {
            await assertSupersededScrollThenNonScrollingQuerySyncsScrollMirror(
                replacementQuery: emptyQuery,
                driftQuery: emptyQuery,
                expectedStatus: .cleared,
                expectedMatchCount: 0,
                expectedCurrentIndex: nil,
                expectedHighlightRow: nil
            )
        }
    }

    func testSupersededScrollFollowedByNoMatchesSyncsScrollMirror() async {
        let missing = TerminalSearchQuery(text: "ABSENT_TOKEN", caseSensitive: true)
        await assertSupersededScrollThenNonScrollingQuerySyncsScrollMirror(
            replacementQuery: missing,
            driftQuery: missing,
            expectedStatus: .noMatches,
            expectedMatchCount: 0,
            expectedCurrentIndex: nil,
            expectedHighlightRow: nil
        )
    }

    func testSupersededScrollFollowedByAlreadyVisibleHitSyncsScrollMirror() async {
        await assertSupersededScrollThenNonScrollingQuerySyncsScrollMirror(
            replacementQuery: TerminalSearchQuery(text: "VISIBLE", caseSensitive: true),
            driftQuery: TerminalSearchQuery(text: "VISIBLE_AT_BOTTOM", caseSensitive: true),
            expectedStatus: .ready,
            expectedMatchCount: 1,
            expectedCurrentIndex: 0,
            expectedHighlightRow: 3
        )
    }

    func testSupersededScrollFollowedByEmptyQueryAllowsSubsequentInputFollow() async {
        for emptyQuery in [nil, TerminalSearchQuery(text: "")] {
            let followCount = OSAllocatedUnfairLock(initialState: 0)
            let scheduler = ManualTerminalSessionScheduler()
            let demand = DemandLatch()
            let body = (0..<25).map { i -> String in
                i == 1 ? "row-1 FIRST" : "row-\(i) filler"
            }.joined(separator: "\r\n") + "\r\n"
            let (session, fake) = makeSession(
                script: [
                    .attached(makeTestAttachedInfo()),
                    .controlChanged(AirTTYPTYControlState(role: .controller, writeMode: "exclusive", controllerDeviceName: "Mac")),
                    .output(makeOutputSegment(body, kind: .live, at: 0)),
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

            let bottomScroll = session.stateGuard.scrollState
            XCTAssertEqual(bottomScroll.topLine, 21)
            XCTAssertFalse(bottomScroll.isUserScrolling)
            XCTAssertEqual(session.state.scroll, bottomScroll)

            let queue = session.driver.parserQueue
            queue.suspend()
            let oldTask = Task { @MainActor in
                await session.search(TerminalSearchQuery(text: "FIRST", caseSensitive: true))
            }
            let waitCommitTask = Task { @MainActor in
                queue.resume()
                queue.sync {}
                XCTAssertEqual(session.stateGuard.latestSearchGeneration, 1)
                XCTAssertEqual(session.stateGuard.scrollState.topLine, 1)
                XCTAssertEqual(session.state.scroll, bottomScroll)
                queue.suspend()
            }
            let clearTask = Task { @MainActor in
                await session.search(emptyQuery)
            }
            let typeTask = Task { @MainActor in
                XCTAssertEqual(session.stateGuard.latestSearchGeneration, 2)
                XCTAssertEqual(session.stateGuard.scrollState.topLine, 1)
                XCTAssertEqual(session.state.scroll, bottomScroll)
                session.send(.text("x"))
            }

            let oldResult = await oldTask.value
            await waitCommitTask.value
            await typeTask.value
            XCTAssertEqual(
                oldResult,
                TerminalSearchSummary(generation: 1, matchCount: 0, currentIndex: nil, truncated: false, status: .superseded)
            )
            XCTAssertEqual(session.stateGuard.scrollState.topLine, 1)
            XCTAssertEqual(session.state.scroll, session.stateGuard.scrollState)
            XCTAssertTrue(session.state.scroll.isUserScrolling)
            XCTAssertEqual(followCount.withLock { $0 }, 0)

            queue.resume()
            let clearResult = await clearTask.value
            await session.waitUntilParserIdle()
            XCTAssertEqual(
                clearResult,
                TerminalSearchSummary(generation: 2, matchCount: 0, currentIndex: nil, truncated: false, status: .cleared)
            )

            let writes = await fake.acceptedWrites
            XCTAssertEqual(writes, [Data("x".utf8)])
            XCTAssertEqual(followCount.withLock { $0 }, 1)
            XCTAssertEqual(session.stateGuard.scrollState, bottomScroll)
            XCTAssertEqual(session.state.scroll, bottomScroll)
            XCTAssertFalse(session.state.scroll.isUserScrolling)

            var frame = TerminalRenderFrame()
            XCTAssertTrue(session.renderSource.copyFrame(into: &frame))
            XCTAssertEqual(frame.scroll, bottomScroll)
            XCTAssertTrue(frame.searchHighlights.isEmpty)
            XCTAssertNil(frame.currentSearchHighlight)

            await fake.finishStream()
            await session.detach()
        }
    }

    func testSearchMirrorSyncDoesNotCancelInputAcceptedBeforeSearchReturns() async {
        let followCount = OSAllocatedUnfairLock(initialState: 0)
        let scheduler = ManualTerminalSessionScheduler()
        let demand = DemandLatch()
        let body = (0..<25).map { i -> String in
            i == 1 ? "row-1 FIRST" : "row-\(i) filler"
        }.joined(separator: "\r\n") + "\r\n"
        let (session, fake) = makeSession(
            script: [
                .attached(makeTestAttachedInfo()),
                .controlChanged(AirTTYPTYControlState(role: .controller, writeMode: "exclusive", controllerDeviceName: "Mac")),
                .output(makeOutputSegment(body, kind: .live, at: 0)),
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

        let bottomScroll = session.stateGuard.scrollState
        XCTAssertEqual(bottomScroll.topLine, 21)

        let queue = session.driver.parserQueue
        queue.suspend()
        let searchTask = Task { @MainActor in
            await session.search(TerminalSearchQuery(text: "FIRST", caseSensitive: true))
        }
        let waitCommitTask = Task { @MainActor in
            queue.resume()
            queue.sync {}
            XCTAssertEqual(session.stateGuard.scrollState.topLine, 1)
            XCTAssertEqual(session.state.scroll, bottomScroll)
            queue.suspend()
        }
        let typeTask = Task { @MainActor in
            XCTAssertEqual(session.stateGuard.scrollState.topLine, 1)
            XCTAssertEqual(session.state.scroll, bottomScroll)
            session.send(.text("y"))
        }

        let summary = await searchTask.value
        await waitCommitTask.value
        await typeTask.value
        XCTAssertEqual(
            summary,
            TerminalSearchSummary(
                generation: 1, matchCount: 1, currentIndex: 0, truncated: false, status: .ready,
                matchRows: [1], totalRows: 26
            )
        )
        XCTAssertEqual(session.stateGuard.scrollState.topLine, 1)
        XCTAssertEqual(session.state.scroll, session.stateGuard.scrollState)
        XCTAssertEqual(followCount.withLock { $0 }, 0)

        queue.resume()
        await session.waitUntilParserIdle()
        let writes = await fake.acceptedWrites
        XCTAssertEqual(writes, [Data("y".utf8)])
        XCTAssertEqual(followCount.withLock { $0 }, 1)
        XCTAssertEqual(session.stateGuard.scrollState, bottomScroll)
        XCTAssertEqual(session.state.scroll, bottomScroll)
        XCTAssertFalse(session.state.scroll.isUserScrolling)

        await fake.finishStream()
        await session.detach()
    }

    func testSameWidthHeightResizeThenInPlaceOverwriteInvalidatesSearch() async {
        let (session, _) = makeSession(size: .init(cols: 40, rows: 4))
        feed("r0\r\nr1 NEEDLE\r\nr2 NEEDLE\r\nr3", to: session)
        let found = await session.search(TerminalSearchQuery(text: "NEEDLE", caseSensitive: true))
        XCTAssertEqual(found.status, .ready)
        XCTAssertEqual(found.matchCount, 2)

        session.driver.parserQueue.sync { session.stateGuard.resize(cols: 40, rows: 6) }
        feed("\u{1B}[2;1Hr1 XXXXXX", to: session)

        var frame = TerminalRenderFrame()
        XCTAssertTrue(session.renderSource.copyFrame(into: &frame))
        XCTAssertTrue(frame.searchHighlights.isEmpty)
        XCTAssertNil(frame.currentSearchHighlight)

        let stale = await session.moveSearch(.next, generation: found.generation)
        XCTAssertEqual(stale, TerminalSearchSummary(generation: found.generation, matchCount: 0, currentIndex: nil, truncated: false, status: .stale))
    }

    func testMiddleHitOverwrittenWithTargetAndBoundariesIntactInvalidatesSearch() async {
        let (session, _) = makeSession(size: .init(cols: 40, rows: 6))
        feed("r0 MATCH\r\nr1 pad\r\nr2 MATCH\r\nr3 pad\r\nr4 MATCH", to: session)
        let found = await session.search(TerminalSearchQuery(text: "MATCH", caseSensitive: true))
        XCTAssertEqual(found.status, .ready)
        XCTAssertEqual(found.matchCount, 3)
        XCTAssertEqual(found.currentIndex, 0)

        // Overwrite ONLY middle hit (row 2); first (row 0) and last/target (row 4) stay intact.
        feed("\u{1B}[3;1Hr2 XXXXX", to: session)

        var frame = TerminalRenderFrame()
        XCTAssertTrue(session.renderSource.copyFrame(into: &frame))
        XCTAssertTrue(frame.searchHighlights.isEmpty)
        XCTAssertNil(frame.currentSearchHighlight)

        let stale = await session.moveSearch(.previous, generation: found.generation)
        XCTAssertEqual(stale, TerminalSearchSummary(generation: found.generation, matchCount: 0, currentIndex: nil, truncated: false, status: .stale))
    }

    func testED3AndRISReturnSupersededForOlderGenerations() async {
        let (session, _) = makeSession(size: .init(cols: 40, rows: 4))
        for i in 0..<8 { feed("line-\(i) hit\r\n", to: session) }
        let s1 = await session.search(TerminalSearchQuery(text: "hit", caseSensitive: true))
        let s2 = await session.search(TerminalSearchQuery(text: "hit", caseSensitive: true))
        XCTAssertEqual(s1.generation, 1)
        XCTAssertEqual(s2.generation, 2)

        feed("\u{1B}[3J", to: session)
        let oldAfterED3 = await session.moveSearch(.next, generation: s1.generation)
        XCTAssertEqual(oldAfterED3.status, .superseded)
        let latestAfterED3 = await session.moveSearch(.next, generation: s2.generation)
        XCTAssertEqual(latestAfterED3.status, .stale)

        for i in 0..<6 { feed("after-\(i) hit\r\n", to: session) }
        let s3 = await session.search(TerminalSearchQuery(text: "hit", caseSensitive: true))
        let s4 = await session.search(TerminalSearchQuery(text: "hit", caseSensitive: true))
        XCTAssertEqual(s3.generation, 3)
        XCTAssertEqual(s4.generation, 4)

        feed("\u{1B}c", to: session)
        let oldAfterRIS = await session.moveSearch(.next, generation: s3.generation)
        XCTAssertEqual(oldAfterRIS.status, .superseded)
        let latestAfterRIS = await session.moveSearch(.next, generation: s4.generation)
        XCTAssertEqual(latestAfterRIS.status, .stale)

        let s5 = await session.search(TerminalSearchQuery(text: "hit", caseSensitive: true))
        XCTAssertEqual(s5.generation, 5)
    }
}
#endif
