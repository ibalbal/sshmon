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
        XCTAssertEqual(insensitive, TerminalSearchSummary(matchCount: 25, truncated: false))

        let sensitiveMiss = await session.search(TerminalSearchQuery(text: "alpha", caseSensitive: true))
        XCTAssertEqual(sensitiveMiss, TerminalSearchSummary(matchCount: 0, truncated: false))

        let regexHit = await session.search(TerminalSearchQuery(text: "beta1[0-9]", caseSensitive: true, isRegex: true))
        XCTAssertEqual(regexHit, TerminalSearchSummary(matchCount: 10, truncated: false))

        let cleared = await session.search(nil)
        XCTAssertEqual(cleared, TerminalSearchSummary(matchCount: 0, truncated: false))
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
        XCTAssertEqual(capped.matchCount, 10_000)
        XCTAssertTrue(capped.truncated)

        session.scroll(.toLine(35))
        _ = session.renderSource.copyFrame(into: &frame)
        XCTAssertFalse(frame.searchHighlights.isEmpty)
        XCTAssertNotNil(frame.currentSearchHighlight == nil ? frame.searchHighlights.first : frame.currentSearchHighlight)

        await session.detach()
    }
}
#endif
