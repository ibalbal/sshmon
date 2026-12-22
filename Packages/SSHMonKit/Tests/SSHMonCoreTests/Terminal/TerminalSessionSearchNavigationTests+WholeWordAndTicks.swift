#if DEBUG
import Foundation
import SwiftTerm
import XCTest
@testable import SSHMonCore

extension TerminalSessionSearchNavigationTests {
    func testWholeWordSearchPlainAndRegexMatchesAndRejectsSubstrings() async {
        let (session, _) = makeSession(size: .init(cols: 80, rows: 6))
        feed(
            "foo bar foo_bar barfoo (foo) foo-bar\r\n"
                + "foofoo _foo foo1 e\u{0301} e foo\r\n"
                + "err42 xerr42 err42y [err42] err42_0\r\n",
            to: session
        )

        // Plain wholeWord HIT: matches only boundary-delimited "foo" (0, (foo), foo-bar, trailing foo).
        // Rejects "foo_bar", "barfoo", "foofoo", "_foo", "foo1".
        let plainHit = await session.search(
            TerminalSearchQuery(text: "foo", caseSensitive: true, isRegex: false, wholeWord: true)
        )
        XCTAssertEqual(plainHit.status, .ready)
        XCTAssertEqual(plainHit.matchCount, 4)
        XCTAssertEqual(plainHit.currentIndex, 0)
        XCTAssertEqual(plainHit.matchRows, [0, 0, 0, 1])

        // Plain wholeWord MISS: "barf" appears inside "barfoo", must NOT match with wholeWord: true.
        let plainMiss = await session.search(
            TerminalSearchQuery(text: "barf", caseSensitive: true, isRegex: false, wholeWord: true)
        )
        XCTAssertEqual(plainMiss.status, .noMatches)
        XCTAssertEqual(plainMiss.matchCount, 0)
        XCTAssertTrue(plainMiss.matchRows.isEmpty)

        // Plain wholeWord combining boundary: "e" must NOT match inside "e\u{0301}", only standalone "e".
        let combiningWholeWord = await session.search(
            TerminalSearchQuery(text: "e", caseSensitive: true, isRegex: false, wholeWord: true)
        )
        XCTAssertEqual(combiningWholeWord.status, .ready)
        XCTAssertEqual(combiningWholeWord.matchCount, 1)
        XCTAssertEqual(combiningWholeWord.matchRows, [1])

        // Plain without wholeWord matches substring "barf".
        let plainSubstring = await session.search(
            TerminalSearchQuery(text: "barf", caseSensitive: true, isRegex: false, wholeWord: false)
        )
        XCTAssertEqual(plainSubstring.status, .ready)
        XCTAssertEqual(plainSubstring.matchCount, 1)
        XCTAssertEqual(plainSubstring.matchRows, [0])

        // Regex wholeWord HIT: matches only "err42" at start and "[err42]"; rejects "xerr42", "err42y", "err42_0".
        let regexHit = await session.search(
            TerminalSearchQuery(text: "err[0-9]+", caseSensitive: true, isRegex: true, wholeWord: true)
        )
        XCTAssertEqual(regexHit.status, .ready)
        XCTAssertEqual(regexHit.matchCount, 2)
        XCTAssertEqual(regexHit.currentIndex, 0)
        XCTAssertEqual(regexHit.matchRows, [2, 2])

        // Regex wholeWord MISS: pattern matches only inside "foo_bar" -> rejected by wholeWord.
        let regexMiss = await session.search(
            TerminalSearchQuery(text: "foo_b[a-z]", caseSensitive: true, isRegex: true, wholeWord: true)
        )
        XCTAssertEqual(regexMiss.status, .noMatches)
        XCTAssertEqual(regexMiss.matchCount, 0)
        XCTAssertTrue(regexMiss.matchRows.isEmpty)

        // Same regex without wholeWord hits "foo_ba" in "foo_bar".
        let regexSubstring = await session.search(
            TerminalSearchQuery(text: "foo_b[a-z]", caseSensitive: true, isRegex: true, wholeWord: false)
        )
        XCTAssertEqual(regexSubstring.status, .ready)
        XCTAssertEqual(regexSubstring.matchCount, 1)
        XCTAssertEqual(regexSubstring.matchRows, [0])
    }

    func testSearchSummaryMatchRowsCorrespondOneToOneAndRespectTruncationAndTrim() async {
        // 1. Multi-match per row: matchRows is 1-to-1 with matches and survives moveSearch + trim.
        let (session, _) = makeSession(size: .init(cols: 40, rows: 4), scrollbackLines: 1_000)
        var buf = ""
        for i in 0..<1_003 {
            if i == 2 || i == 998 {
                buf += "r\(i) TAG one TAG two\r\n"
            } else {
                buf += "r\(i) pad\r\n"
            }
        }
        feed(buf, to: session)

        let found = await session.search(TerminalSearchQuery(text: "TAG", caseSensitive: true))
        XCTAssertEqual(found.status, .ready)
        XCTAssertEqual(found.matchCount, 4)
        XCTAssertEqual(found.matchRows, [2, 2, 998, 998])
        XCTAssertEqual(found.totalRows, 1_004)
        XCTAssertFalse(found.truncated)

        // Trim 2 oldest filler rows -> surviving rows shift [2, 2, 998, 998] -> [0, 0, 996, 996].
        feed("tail1\r\ntail2\r\n", to: session)
        let moved = await session.moveSearch(.previous, generation: found.generation)
        XCTAssertEqual(moved.status, .ready)
        XCTAssertEqual(moved.currentIndex, 3)
        XCTAssertEqual(moved.matchRows, [0, 0, 996, 996])
        XCTAssertEqual(moved.totalRows, 1_004)
        var frame = TerminalRenderFrame()
        XCTAssertTrue(session.renderSource.copyFrame(into: &frame))
        XCTAssertEqual(moved.matchRows[3], frame.currentSearchHighlight?.startRow)

        // 2. Hard ceiling 10,000: exact 10,000 has truncated == false; 10,001st sets truncated == true.
        // Whole-word rejects on extra lines must NOT falsely trigger truncation.
        let (capped, _) = makeSession(size: .init(cols: 80, rows: 5), scrollbackLines: 2_000)
        let row25 = String(repeating: "aa ", count: 25) + "\r\n"
        feed(String(repeating: row25, count: 400) + "xaa aax aa_a\r\n", to: capped)

        let exactWholeWord = await capped.search(
            TerminalSearchQuery(text: "aa", caseSensitive: true, isRegex: false, wholeWord: true)
        )
        XCTAssertEqual(exactWholeWord.status, .ready)
        XCTAssertEqual(exactWholeWord.matchCount, 10_000)
        XCTAssertEqual(exactWholeWord.matchRows.count, 10_000)
        XCTAssertEqual(exactWholeWord.matchRows.first, 0)
        XCTAssertEqual(exactWholeWord.matchRows.last, 399)
        XCTAssertFalse(exactWholeWord.truncated)

        // Add one more whole-word "aa" -> 10,001st match -> capped at 10,000 with truncated == true.
        feed("aa\r\n", to: capped)
        let overflow = await capped.search(
            TerminalSearchQuery(text: "aa", caseSensitive: true, isRegex: false, wholeWord: true)
        )
        XCTAssertEqual(overflow.status, .ready)
        XCTAssertEqual(overflow.matchCount, 10_000)
        XCTAssertEqual(overflow.matchRows.count, 10_000)
        XCTAssertEqual(overflow.matchRows.first, 0)
        XCTAssertEqual(overflow.matchRows.last, 399)
        XCTAssertTrue(overflow.truncated)
    }
}
#endif
