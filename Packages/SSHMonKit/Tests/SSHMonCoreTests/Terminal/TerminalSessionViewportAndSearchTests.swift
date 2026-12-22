#if DEBUG
import Foundation
import SwiftTerm
import XCTest
@testable import SSHMonCore

@MainActor
final class TerminalSessionViewportAndSearchTests: XCTestCase {
    private func makeSession(
        script: [AirTTYTerminalEvent],
        size: TerminalSize = TerminalSize(cols: 80, rows: 10),
        scrollbackLines: Int = 10_000,
        scheduler: ManualTerminalSessionScheduler,
        onDemand: @escaping @Sendable () -> Void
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
            scheduler: scheduler
        )
        return (session, fake)
    }

    private func selectionSession() -> TerminalSessionCore {
        makeSession(script: [], size: .init(cols: 80, rows: 4), scrollbackLines: 1_000,
                    scheduler: ManualTerminalSessionScheduler(), onDemand: {}).0
    }

    // Keep MainActor occupied until the parser has computed and enqueued the commit,
    // then mutate on that same serial parser queue before allowing the commit to run.
    private func feed(_ text: String, to session: TerminalSessionCore) {
        session.driver.parserQueue.sync { [state = session.stateGuard] in
            var bytes = Array(text.utf8)[...]
            while !bytes.isEmpty {
                let n = state.feed(bytes)
                guard n > 0 else { return XCTFail("Parser made no progress") }
                bytes = bytes.dropFirst(n)
            }
        }
    }

    private func drainCommits() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    func testComputedSelectionRejectsTrimReflowAndBufferSwitch() async {
        for request in [TerminalSelectionRequest.word(row: 2, col: 1), .line(row: 2)] {
            for change in ["trim", "reflow", "alternate"] {
                let session = selectionSession()
                feed(String(repeating: "word\r\n", count: 1_004), to: session)
                let state = session.stateGuard
                let before = session.driver.parserQueue.sync { state.readContent { $0.buffer.linesTop } }
                XCTAssertGreaterThan(before, 0)
                session.select(request)
                switch change {
                case "trim":
                    feed("tail\r\n", to: session)
                    let after = session.driver.parserQueue.sync { state.readContent { $0.buffer.linesTop } }
                    XCTAssertEqual(after, before + 1)
                case "reflow":
                    session.driver.parserQueue.sync { state.resize(cols: 40, rows: 4) }
                default:
                    feed("\u{1b}[?1049h\u{1b}[?1049l", to: session)
                }
                await drainCommits()
                XCTAssertNil(state.selectionSnapshot(), "\(request) after \(change)")
            }
        }
    }

    func testCopyLogicalRowsAndEviction() async {
        let session = selectionSession()
        let run = String(repeating: "x", count: 80)
        feed(run + "z\r\n" + run + "\r\nz", to: session)
        session.select(.range(.init(startRow: 0, startCol: 0, endRow: 3, endCol: 1)))
        let text = await session.selectedText()
        XCTAssertEqual(text, run + "z\n" + run + "\nz")
        feed(String(repeating: "\r\n", count: 1_010), to: session)
        let expired = await session.selectedText()
        XCTAssertNil(expired)

        let spaced = selectionSession()
        let phrase = String(repeating: "a", count: 79) + " b"
        feed(phrase, to: spaced)
        spaced.select(.range(.init(startRow: 0, startCol: 0, endRow: 1, endCol: 1)))
        let copy = await spaced.selectedText()
        XCTAssertEqual(copy, phrase)
    }

    func testAnchoredIntentsSupersedePendingSelectionEvenWhenRejected() async throws {
        let session = selectionSession()
        feed("alpha beta", to: session)
        let state = session.stateGuard
        let row = try XCTUnwrap(session.driver.parserQueue.sync { state.readContent { $0.sessionRow(at: 0) } })
        let request = TerminalAnchoredSelectionRequest(
            bufferGeneration: row.bufferGeneration, historyTrimBaseline: row.historyTrimBaseline,
            startHistoryRow: row.historyRow, startCol: 6, endHistoryRow: row.historyRow, endCol: 10,
            startReflowGeneration: row.reflowGeneration
        )
        let beta = TerminalSelectionRange(startRow: 0, startCol: 6, endRow: 0, endCol: 10)
        session.select(.line(row: 0))
        session.driver.parserQueue.sync {}
        XCTAssertEqual(session.select(request), .applied(beta))
        await drainCommits()
        XCTAssertEqual(state.selectionSnapshot(), beta)

        var stale = request
        stale.endBufferGeneration &+= 1
        session.select(.word(row: 0, col: 1))
        session.driver.parserQueue.sync {}
        XCTAssertEqual(session.select(stale), .rejectedBufferChanged)
        await drainCommits()
        XCTAssertEqual(state.selectionSnapshot(), beta)

        var trimmed = request
        trimmed.anchorHistoryRow -= 1
        session.select(.line(row: 0))
        session.driver.parserQueue.sync {}
        XCTAssertEqual(session.select(trimmed), .rejectedTrimmed)
        await drainCommits()
        let selected = await session.selectedText()
        XCTAssertEqual(selected, "beta")
    }

    func testPresentedAnchorsCanMapAcrossReflow() async throws {
        let session = selectionSession()
        feed("alpha beta", to: session)
        let state = session.stateGuard
        let row = try XCTUnwrap(session.driver.parserQueue.sync { state.readContent { $0.sessionRow(at: 0) } })
        let request = TerminalAnchoredSelectionRequest(
            bufferGeneration: row.bufferGeneration, historyTrimBaseline: row.historyTrimBaseline,
            startHistoryRow: row.historyRow, startCol: 6, endHistoryRow: row.historyRow, endCol: 10,
            startReflowGeneration: row.reflowGeneration,
            startLogicalLineID: row.logicalLineID, startLogicalCellOffset: row.logicalCellOffset + 6,
            endLogicalLineID: row.logicalLineID, endLogicalCellOffset: row.logicalCellOffset + 10
        )
        session.driver.parserQueue.sync { state.resize(cols: 40, rows: 4) }
        XCTAssertEqual(session.select(request), .applied(.init(startRow: 0, startCol: 6, endRow: 0, endCol: 10)))
        let copied = await session.selectedText()
        XCTAssertEqual(copied, "beta")
    }

    func testComputedSelectionUsesHistoryAfterPreviousTrims() async {
        let session = selectionSession()
        feed(String(repeating: "old\r\n", count: 1_005) + "alpha beta", to: session)
        session.select(.word(row: 1_003, col: 7))
        session.driver.parserQueue.sync {}
        await drainCommits()
        let selected = await session.selectedText()
        XCTAssertEqual(selected, "beta")
    }

    func testScrollRequestsUpdateStateAndRenderFrame() async {
        let scheduler = ManualTerminalSessionScheduler()
        let demand = DemandLatch()
        let body = (0..<35).map { "Line-\($0) alpha" }.joined(separator: "\r\n") + "\r\n"
        let seg = makeOutputSegment(body, kind: .live, at: 0)
        let (session, _) = makeSession(
            script: [.attached(makeTestAttachedInfo()), .output(seg)],
            scheduler: scheduler,
            onDemand: { demand.signal() }
        )

        session.start()
        await demand.wait(count: 3)
        await session.waitUntilParserIdle()

        let bottom = session.state.scroll.bottomLine
        XCTAssertGreaterThan(bottom, 15)
        XCTAssertFalse(session.state.scroll.isUserScrolling)

        session.scroll(.lines(-5))
        XCTAssertEqual(session.state.scroll.topLine, bottom - 5)
        XCTAssertTrue(session.state.scroll.isUserScrolling)

        session.scroll(.pages(-1))
        XCTAssertEqual(session.state.scroll.topLine, max(0, bottom - 15))

        session.scroll(.toLine(0))
        XCTAssertEqual(session.state.scroll.topLine, 0)
        var frame = TerminalRenderFrame()
        XCTAssertTrue(session.renderSource.copyFrame(into: &frame))
        XCTAssertEqual(frame.scroll.topLine, 0)
        XCTAssertTrue(renderFrameLines(frame).contains("Line-0 alpha"))

        session.scroll(.toBottom)
        XCTAssertEqual(session.state.scroll.topLine, bottom)
        XCTAssertFalse(session.state.scroll.isUserScrolling)

        await session.detach()
    }

    func testSelectionVariantsSelectedTextAndScreenTextIncludingWideChars() async {
        let scheduler = ManualTerminalSessionScheduler()
        let demand = DemandLatch()
        let text = "Row0 alpha beta_word gamma\r\nRow1 你好 world\r\nRow2 tail"
        let seg = makeOutputSegment(text, kind: .live, at: 0)
        let (session, _) = makeSession(
            script: [.attached(makeTestAttachedInfo()), .output(seg)],
            scheduler: scheduler,
            onDemand: { demand.signal() }
        )

        session.start()
        await demand.wait(count: 3)
        await session.waitUntilParserIdle()

        // Range selection (normal and inverted)
        session.select(.range(TerminalSelectionRange(startRow: 0, startCol: 0, endRow: 0, endCol: 10)))
        let rangeSelected = await session.selectedText()
        XCTAssertEqual(rangeSelected, "Row0 alpha")

        let inverted = await session.screenText(range: TerminalTextRange(startRow: 1, startCol: 9, endRow: 1, endCol: 5))
        XCTAssertEqual(inverted, "你好")

        // Word selection (async on parser queue)
        session.select(.word(row: 0, col: 13))
        await session.waitUntilParserIdle()
        let wordSelected = await session.selectedText()
        XCTAssertEqual(wordSelected, "beta_word")

        // Line selection
        session.select(.line(row: 1))
        await session.waitUntilParserIdle()
        let lineSelected = await session.selectedText()
        XCTAssertEqual(lineSelected, "Row1 你好 world")

        // Select all & clear
        session.select(.all)
        let allSelected = await session.selectedText()
        XCTAssertTrue(allSelected?.contains("Row0 alpha") == true)
        XCTAssertTrue(allSelected?.contains("Row2 tail") == true)

        session.select(.clear)
        let cleared = await session.selectedText()
        XCTAssertNil(cleared)

        await session.detach()
    }

    func testSearchModesClearAndTenThousandHitCeiling() async {
        let scheduler = ManualTerminalSessionScheduler()
        let demand = DemandLatch()
        let intro = (0..<25).map { "Item-\($0) Alpha beta\($0)" }.joined(separator: "\r\n") + "\r\n"
        let seg1 = makeOutputSegment(intro, kind: .live, at: 0)
        let (session, fake) = makeSession(
            script: [.attached(makeTestAttachedInfo()), .output(seg1)],
            scheduler: scheduler,
            onDemand: { demand.signal() }
        )

        session.start()
        await demand.wait(count: 3)
        await session.waitUntilParserIdle()

        let insensitive = await session.search(TerminalSearchQuery(text: "alpha", caseSensitive: false))
        XCTAssertEqual(
            insensitive,
            TerminalSearchSummary(
                generation: 1,
                matchCount: 25,
                currentIndex: 0,
                truncated: false,
                status: .ready,
                matchRows: Array(0..<25),
                totalRows: 26
            )
        )

        let sensitiveMiss = await session.search(TerminalSearchQuery(text: "alpha", caseSensitive: true))
        XCTAssertEqual(
            sensitiveMiss,
            TerminalSearchSummary(generation: 2, matchCount: 0, currentIndex: nil, truncated: false, status: .noMatches)
        )

        let regexHit = await session.search(TerminalSearchQuery(text: "beta1[0-9]", caseSensitive: true, isRegex: true))
        XCTAssertEqual(
            regexHit,
            TerminalSearchSummary(
                generation: 3,
                matchCount: 10,
                currentIndex: 0,
                truncated: false,
                status: .ready,
                matchRows: Array(10..<20),
                totalRows: 26
            )
        )

        let cleared = await session.search(nil)
        XCTAssertEqual(
            cleared,
            TerminalSearchSummary(generation: 4, matchCount: 0, currentIndex: nil, truncated: false, status: .cleared)
        )
        var frame = TerminalRenderFrame()
        _ = session.renderSource.copyFrame(into: &frame)
        XCTAssertTrue(frame.searchHighlights.isEmpty)

        // > 10,000 hits: 440 lines * 25 occurrences = 11,000 hits -> capped at 10,000, truncated == true
        let denseLine = String(repeating: "aa ", count: 25) + "\r\n"
        let denseBody = String(repeating: denseLine, count: 440)
        let seg2 = makeOutputSegment(denseBody, kind: .live, at: seg1.offsets.upperBound)
        await fake.inject(.output(seg2))
        await demand.wait(count: 4)
        await session.waitUntilParserIdle()

        let capped = await session.search(TerminalSearchQuery(text: "aa", caseSensitive: true))
        XCTAssertEqual(capped.generation, 5)
        XCTAssertEqual(capped.matchCount, 10_000)
        XCTAssertEqual(capped.currentIndex, 0)
        XCTAssertTrue(capped.truncated)
        XCTAssertEqual(capped.status, .ready)

        session.scroll(.toLine(35))
        _ = session.renderSource.copyFrame(into: &frame)
        XCTAssertFalse(frame.searchHighlights.isEmpty)
        XCTAssertNotNil(frame.currentSearchHighlight == nil ? frame.searchHighlights.first : frame.currentSearchHighlight)

        await session.detach()
    }
}
#endif
