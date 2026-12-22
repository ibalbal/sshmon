#if os(macOS)
import AppKit
import Foundation
import XCTest
@testable import SwiftTerm

@MainActor
final class MacTerminalAccessibilityAndFindBarTests: XCTestCase {
    private final class SpyEventDelegate: MacTerminalViewEventDelegate {
        var searchQueries: [TerminalSearchQuery?] = []
        var searchMoves: [(step: TerminalSearchStep, generation: UInt64)] = []
        var inputs: [MacTerminalViewInput] = []
        var selections: [MacTerminalSelectionAction] = []
        var scrolls: [TerminalScrollRequest] = []
        var imeUpdates: [TerminalIMEComposition?] = []
        var layouts: [TerminalLayoutSnapshot] = []

        func terminalView(_ view: NSView, didEmitInput input: MacTerminalViewInput) {
            _ = view; inputs.append(input)
        }
        func terminalView(_ view: NSView, didRequestSelection action: MacTerminalSelectionAction) {
            _ = view; selections.append(action)
        }
        func terminalView(_ view: NSView, didRequestScroll request: TerminalScrollRequest) {
            _ = view; scrolls.append(request)
        }
        func terminalView(_ view: NSView, didRequestSearch query: TerminalSearchQuery?) {
            _ = view; searchQueries.append(query)
        }
        func terminalView(_ view: NSView, didRequestMoveSearch step: TerminalSearchStep, generation: UInt64) {
            _ = view; searchMoves.append((step, generation))
        }
        func terminalView(_ view: NSView, didUpdateIMEComposition composition: TerminalIMEComposition?) {
            _ = view; imeUpdates.append(composition)
        }
        func terminalView(_ view: NSView, didChangeLayout layout: TerminalLayoutSnapshot) {
            _ = view; layouts.append(layout)
        }
    }

    private func makeSnapshot(
        sessionID: UInt64 = 1,
        textContentRevision: UInt64 = 1,
        lines: [String],
        selection: TerminalSelectionRange? = nil,
        sceneRevision: UInt64 = 1
    ) -> TerminalPresentedSnapshot {
        let layout = TerminalLayoutSnapshot(
            revision: 1,
            drawableSize: TerminalPixelSize(width: 640, height: 320),
            scale: 2.0,
            cellMetrics: .default,
            columns: 40,
            rows: max(1, lines.count)
        )
        let presentedLines: [TerminalPresentedLine] = lines.enumerated().map { idx, text in
            var mappings: [TerminalCellTextMapping] = []
            var utf16Offset = 0
            for (gIdx, ch) in text.enumerated() {
                let len = ch.utf16.count
                mappings.append(
                    TerminalCellTextMapping(
                        column: gIdx,
                        columnSpan: 1,
                        utf16Range: utf16Offset..<(utf16Offset + len),
                        graphemeIndex: gIdx
                    )
                )
                utf16Offset += len
            }
            let transform = TerminalPresentedLineTransform.make(viewportRow: idx, renderMode: .single, layout: layout)
            return TerminalPresentedLine(
                identity: UInt64(idx + 1),
                absoluteRow: idx,
                historyRow: idx,
                viewportRow: idx,
                text: text,
                isWrappedFromPrevious: false,
                cellMappings: mappings,
                lineRect: transform.lineRectPoints(layout: layout),
                lineTransform: transform
            )
        }
        let anchorRect = presentedLines.first?.cellRectPoints(column: 0, columnSpan: 1, layout: layout)
        return TerminalPresentedSnapshot(
            sessionID: sessionID,
            bindingGeneration: 1,
            bufferGeneration: 1,
            historyTrimBaseline: 0,
            viewportStartLine: 0,
            sceneRevision: sceneRevision,
            textContentRevision: textContentRevision,
            layout: layout,
            visibleLines: presentedLines,
            selection: selection,
            inputAnchor: TerminalInputAnchor(
                col: 0,
                bufferRow: 0,
                viewportRow: 0,
                isPendingWrap: false,
                isCursorVisible: true
            ),
            insertionPointRect: anchorRect
        )
    }

    // MARK: - 6. VoiceOver Accessibility Adapter (Snapshot-Only, Zero Blink/Theme Spam)

    func testAccessibilityAdapterExposesSnapshotLinesSelectionAndSuppressesBlinkOrThemeSpam() {
        var postedNotifications: [NSAccessibility.Notification] = []
        let adapter = MacTerminalAccessibilityAdapter(
            postNotification: { _, notification in
                postedNotifications.append(notification)
            }
        )
        let view = MacTerminalSurfaceView(frame: NSRect(x: 0, y: 0, width: 320, height: 160))

        let snap1 = makeSnapshot(
            sessionID: 10,
            textContentRevision: 1,
            lines: ["user@host:~$ ls", "alpha.txt  beta.go"],
            selection: TerminalSelectionRange(startRow: 1, startCol: 0, endRow: 1, endCol: 9),
            sceneRevision: 1
        )
        adapter.sync(snapshot: snap1, view: view)
        XCTAssertEqual(adapter.accessibilityRole(), .textArea)
        XCTAssertEqual(adapter.accessibilityValue(for: snap1), "user@host:~$ ls\nalpha.txt  beta.go")
        XCTAssertEqual(adapter.visibleLineTexts(for: snap1), ["user@host:~$ ls", "alpha.txt  beta.go"])
        XCTAssertEqual(adapter.accessibilitySelectedText(for: snap1), "alpha.txt")
        XCTAssertEqual(adapter.accessibilityLine(for: 0, in: snap1), 0)
        XCTAssertEqual(adapter.accessibilityLine(for: 16, in: snap1), 1)
        XCTAssertEqual(adapter.accessibilityRange(forLine: 0, in: snap1), NSRange(location: 0, length: 15))
        XCTAssertEqual(adapter.accessibilityRange(forLine: 1, in: snap1), NSRange(location: 16, length: 18))
        XCTAssertEqual(postedNotifications, [.valueChanged, .selectedTextChanged])

        // Cursor blink or pure theme change advances sceneRevision ONLY, NOT textContentRevision -> 0 notifications!
        postedNotifications.removeAll()
        let blinkOrThemeSnap = makeSnapshot(
            sessionID: 10,
            textContentRevision: 1,
            lines: ["user@host:~$ ls", "alpha.txt  beta.go"],
            selection: TerminalSelectionRange(startRow: 1, startCol: 0, endRow: 1, endCol: 9),
            sceneRevision: 42
        )
        adapter.sync(snapshot: blinkOrThemeSnap, view: view)
        XCTAssertTrue(postedNotifications.isEmpty, "Cursor blink or pure theme switch must emit 0 VoiceOver notifications")

        // Real text change advances textContentRevision -> emits .valueChanged once (selection unchanged).
        let snap2 = makeSnapshot(
            sessionID: 10,
            textContentRevision: 2,
            lines: ["user@host:~$ ls", "alpha.txt  beta.go", "gamma.rs"],
            selection: TerminalSelectionRange(startRow: 1, startCol: 0, endRow: 1, endCol: 9),
            sceneRevision: 43
        )
        adapter.sync(snapshot: snap2, view: view)
        XCTAssertEqual(postedNotifications, [.valueChanged])

        // Unbind / revocation clears snapshot -> empties accessibilityValue and notifies once.
        postedNotifications.removeAll()
        adapter.sync(snapshot: nil, view: view)
        XCTAssertEqual(adapter.accessibilityValue(for: nil), "")
        XCTAssertEqual(adapter.accessibilitySelectedText(for: nil), "")
        XCTAssertEqual(postedNotifications, [.valueChanged, .selectedTextChanged])
    }

    // MARK: - 7. Find Bar Binds to TerminalSearchSummary & Reports via MacTerminalViewEventDelegate

    func testFindBarDisplaysSummaryStatesAndEmitsDelegateQueriesWithoutSearchService() throws {
        let view = MacTerminalSurfaceView(frame: NSRect(x: 0, y: 0, width: 640, height: 240))
        let delegate = SpyEventDelegate()
        view.eventDelegate = delegate

        view.showFindBar(focusField: false)
        XCTAssertTrue(view.isFindBarVisible)
        let findBar = try XCTUnwrap(view.findBarView)

        // Normal ready state: "1 / 12"
        view.updateSearchSummary(
            TerminalSearchSummary(generation: 1, matchCount: 12, currentIndex: 0, truncated: false, status: .ready)
        )
        XCTAssertEqual(findBar.matchCountText, "1 / 12")
        XCTAssertTrue(findBar.isNavigationEnabled)

        // Truncated 10,000+ state: "1 / 10,000+"
        view.updateSearchSummary(
            TerminalSearchSummary(generation: 2, matchCount: 10_000, currentIndex: 0, truncated: true, status: .ready)
        )
        XCTAssertEqual(findBar.matchCountText, "1 / 10,000+")
        XCTAssertTrue(findBar.isNavigationEnabled)

        // Superseded older response must NOT clobber current readout.
        view.updateSearchSummary(
            TerminalSearchSummary(generation: 1, matchCount: 0, currentIndex: nil, truncated: false, status: .superseded)
        )
        XCTAssertEqual(findBar.matchCountText, "1 / 10,000+")

        // Invalid regex state: "无效正则", navigation disabled.
        view.updateSearchSummary(
            TerminalSearchSummary(generation: 3, matchCount: 0, currentIndex: nil, truncated: false, status: .invalidRegex)
        )
        XCTAssertEqual(findBar.matchCountText, "无效正则")
        XCTAssertFalse(findBar.isNavigationEnabled)

        // No matches state: "0 / 0", navigation disabled.
        view.updateSearchSummary(
            TerminalSearchSummary(generation: 4, matchCount: 0, currentIndex: nil, truncated: false, status: .noMatches)
        )
        XCTAssertEqual(findBar.matchCountText, "0 / 0")
        XCTAssertFalse(findBar.isNavigationEnabled)

        // Ready generation 5 + Next/Prev navigation emit exact delegate calls with generation 5.
        view.updateSearchSummary(
            TerminalSearchSummary(generation: 5, matchCount: 3, currentIndex: 1, truncated: false, status: .ready)
        )
        XCTAssertEqual(findBar.matchCountText, "2 / 3")
        view.findNextMatch()
        view.findPreviousMatch()
        XCTAssertEqual(delegate.searchMoves.count, 2)
        XCTAssertEqual(delegate.searchMoves[0].step, .next)
        XCTAssertEqual(delegate.searchMoves[0].generation, 5)
        XCTAssertEqual(delegate.searchMoves[1].step, .previous)
        XCTAssertEqual(delegate.searchMoves[1].generation, 5)

        // Programmatic query (including wholeWord) & close emit TerminalSearchQuery and nil cleanly.
        findBar.setQuery(
            TerminalSearchQuery(text: "error", caseSensitive: true, isRegex: true, wholeWord: true),
            emit: true
        )
        XCTAssertTrue(findBar.isWholeWordEnabled)
        XCTAssertEqual(
            delegate.searchQueries.last ?? nil,
            TerminalSearchQuery(text: "error", caseSensitive: true, isRegex: true, wholeWord: true)
        )

        // Interactive whole-word toggle updates query and notifies delegate immediately.
        let wholeWordButton = try XCTUnwrap(
            findBar.subviews
                .flatMap { [$0] + $0.subviews }
                .compactMap { $0 as? NSButton }
                .first { $0.accessibilityLabel() == "全词匹配" }
        )
        wholeWordButton.performClick(nil)
        XCTAssertFalse(findBar.isWholeWordEnabled)
        XCTAssertEqual(
            delegate.searchQueries.last ?? nil,
            TerminalSearchQuery(text: "error", caseSensitive: true, isRegex: true, wholeWord: false)
        )

        // Tick bar tracks Core summary matchRows + activeRow, ignores .superseded, and hides on clear/hide/unbind.
        view.updateSearchSummary(
            TerminalSearchSummary(
                generation: 6,
                matchCount: 4,
                currentIndex: 2,
                truncated: false,
                status: .ready,
                matchRows: [2, 2, 10, 18],
                totalRows: 40
            )
        )
        let tickBar = try XCTUnwrap(view.searchTickBarView)
        XCTAssertFalse(tickBar.isHidden)
        XCTAssertEqual(tickBar.tickRows, [2, 10, 18])
        XCTAssertEqual(tickBar.activeRow, 10)
        XCTAssertEqual(tickBar.totalRows, 40)

        view.updateSearchSummary(
            TerminalSearchSummary(generation: 5, matchCount: 0, currentIndex: nil, truncated: false, status: .superseded)
        )
        XCTAssertFalse(tickBar.isHidden)
        XCTAssertEqual(tickBar.tickRows, [2, 10, 18])
        XCTAssertEqual(tickBar.activeRow, 10)

        view.hideFindBar()
        XCTAssertFalse(view.isFindBarVisible)
        XCTAssertTrue(tickBar.isHidden)
        XCTAssertNil(delegate.searchQueries.last ?? TerminalSearchQuery(text: "unexpected"))
    }

    // MARK: - 8. Reopening Find Bar Re-Searches Preserved Query Immediately

    func testReopeningFindBarWithExistingQueryImmediatelyReRequestsSearch() throws {
        let view = MacTerminalSurfaceView(frame: NSRect(x: 0, y: 0, width: 640, height: 240))
        let delegate = SpyEventDelegate()
        view.eventDelegate = delegate

        // Initial open with empty query emits nothing.
        view.showFindBar(focusField: false)
        XCTAssertTrue(delegate.searchQueries.isEmpty)
        let findBar = try XCTUnwrap(view.findBarView)

        let query = TerminalSearchQuery(text: "timeout", caseSensitive: true, isRegex: false, wholeWord: true)
        findBar.setQuery(query, emit: true)
        view.updateSearchSummary(
            TerminalSearchSummary(generation: 1, matchCount: 3, currentIndex: 0, truncated: false, status: .ready, matchRows: [1, 4, 8], totalRows: 20)
        )
        XCTAssertEqual(delegate.searchQueries, [query])

        // Hide clears active search while preserving query text and options in find bar.
        view.hideFindBar()
        XCTAssertFalse(view.isFindBarVisible)
        XCTAssertEqual(findBar.searchText, "timeout")
        XCTAssertEqual(delegate.searchQueries.count, 2)
        XCTAssertNil(delegate.searchQueries[1])

        // Reopen with preserved query must immediately trigger a fresh search request.
        delegate.searchQueries.removeAll()
        view.showFindBar(focusField: false)
        XCTAssertTrue(view.isFindBarVisible)
        XCTAssertEqual(delegate.searchQueries, [query], "Reopening find bar with preserved text must immediately re-search")

        // Clearing text and reopening must NOT emit a spurious search request.
        findBar.setQuery(nil, emit: true)
        view.hideFindBar()
        delegate.searchQueries.removeAll()
        view.showFindBar(focusField: false)
        XCTAssertTrue(delegate.searchQueries.isEmpty)
    }
}
#endif
