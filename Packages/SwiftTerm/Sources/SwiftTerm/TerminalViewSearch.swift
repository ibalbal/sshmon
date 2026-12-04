//
//  TerminalViewSearch.swift
//  SwiftTerm
//
//  Multi-match viewport search integration for TerminalView (decoupled from SelectionService).
//

#if os(macOS)
import Foundation

extension TerminalView {
    /// Current multi-match search snapshot (`term`, all `matches`, and `activeMatchIndex`).
    public var searchSnapshot: SearchMatchSnapshot {
        search?.currentSnapshot ?? .empty
    }

    /// Finds the next match for `term`, highlights all matches on canvas, focuses the active match,
    /// updates find-bar match count & scrollbar tick marks, and optionally scrolls it into view.
    /// Does NOT overwrite the user's `SelectionService` selection.
    @discardableResult
    public func findNext(_ term: String, options: SearchOptions = SearchOptions(), scrollToResult: Bool = true) -> Bool {
        performCanvasSearch(term: term, options: options, direction: .next, scrollToResult: scrollToResult)
    }

    /// Finds the previous match for `term`, highlights all matches on canvas, focuses the active match,
    /// updates find-bar match count & scrollbar tick marks, and optionally scrolls it into view.
    /// Does NOT overwrite the user's `SelectionService` selection.
    @discardableResult
    public func findPrevious(_ term: String, options: SearchOptions = SearchOptions(), scrollToResult: Bool = true) -> Bool {
        performCanvasSearch(term: term, options: options, direction: .previous, scrollToResult: scrollToResult)
    }

    /// Clears all search match highlights, scrollbar tick marks, and find-bar counter without clearing user selection.
    public func clearSearch() {
        search?.reset()
        refreshSearchPresentation()
    }

    private func performCanvasSearch(
        term: String,
        options: SearchOptions,
        direction: SearchService.SearchDirection,
        scrollToResult: Bool
    ) -> Bool {
        guard let search else { return false }
        let activeMatch = search.performSearch(term: term, options: options, direction: direction, anchorPosition: nil)
        if let activeMatch, scrollToResult {
            scrollToReveal(row: activeMatch.row)
        }
        refreshSearchPresentation()
        return activeMatch != nil
    }

    private func scrollToReveal(row: Int) {
        let displayBuffer = terminal.displayBuffer
        let rows = displayBuffer.rows
        guard rows > 0, !terminal.isDisplayBufferAlternate else {
            return
        }

        let upperVisible = displayBuffer.yDisp
        let lowerVisible = displayBuffer.yDisp + rows - 1
        if row >= upperVisible && row <= lowerVisible {
            return
        }

        let maxScrollback = max(0, displayBuffer.lines.count - rows)
        let target = min(maxScrollback, max(0, row - rows / 2))
        scrollTo(row: target)
    }
}
#endif
