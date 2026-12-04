//
//  SearchService.swift
//  SwiftTerm
//
//  Multi-match search service with O(1) active-match stepping and pre-indexed per-row highlight spans.
//

import Foundation

final class SearchService {
    private enum Constants {
        static let defaultHighlightLimit = 4096
    }

    private let terminal: Terminal
    private let state = SearchState()
    private let lineCache: SearchLineCache
    private let engine: SearchEngine
    private var lastSelection: SearchSelection?
    private var needsMatchRebuild = true

    private(set) var lastResult: SearchResult?
    private(set) var snapshot: SearchMatchSnapshot = .empty
    private var spansByRow: [Int: [RowSearchHighlightSpan]] = [:]

    init(terminal: Terminal) {
        self.terminal = terminal
        let cache = SearchLineCache(terminal: terminal)
        self.lineCache = cache
        self.engine = SearchEngine(terminal: terminal, lineCache: cache)
    }

    var activeTerm: String {
        state.cachedSearchTerm ?? ""
    }

    var activeOptions: SearchOptions {
        state.lastSearchOptions ?? SearchOptions()
    }

    /**
     * Invalidates the cached line text snapshot due to buffer content or dimension changes.
     * Preserves `cachedSearchTerm` and `lastSearchOptions` so active find bars can refresh live.
     */
    func invalidate() {
        lineCache.invalidate()
        needsMatchRebuild = true
    }

    func reset() {
        lineCache.invalidate()
        state.reset()
        lastResult = nil
        lastSelection = nil
        snapshot = .empty
        spansByRow.removeAll()
        needsMatchRebuild = true
    }

    func updateLastSelection(_ selection: SearchSelection?) {
        lastSelection = selection
    }

    func rowSpans(forRow row: Int) -> [RowSearchHighlightSpan] {
        if needsMatchRebuild, let term = state.cachedSearchTerm, !term.isEmpty {
            rebuildMatchesPreservingAnchor(term: term, options: state.lastSearchOptions ?? SearchOptions())
        }
        return spansByRow[row] ?? []
    }

    var currentSnapshot: SearchMatchSnapshot {
        if needsMatchRebuild, let term = state.cachedSearchTerm, !term.isEmpty {
            rebuildMatchesPreservingAnchor(term: term, options: state.lastSearchOptions ?? SearchOptions())
        }
        return snapshot
    }

    @discardableResult
    func performSearch(
        term: String,
        options: SearchOptions = SearchOptions(),
        direction: SearchDirection,
        anchorPosition: Position? = nil
    ) -> SearchMatchRange? {
        guard state.isValidSearchTerm(term) else {
            reset()
            return nil
        }

        let termChanged = state.cachedSearchTerm != term
        let optionsChanged = state.didOptionsChange(options)
        state.cachedSearchTerm = term
        state.lastSearchOptions = options

        if termChanged || optionsChanged || needsMatchRebuild {
            let results = findAll(term: term, options: options, limit: Constants.defaultHighlightLimit)
            let ranges = results.map { SearchMatchRange(row: $0.row, col: $0.col, length: max(1, $0.size)) }
            needsMatchRebuild = false

            guard !ranges.isEmpty else {
                lastResult = nil
                snapshot = SearchMatchSnapshot(term: term, matches: [], activeMatchIndex: nil)
                spansByRow.removeAll()
                return nil
            }

            let chosenIndex = selectInitialIndex(
                in: ranges,
                direction: direction,
                anchor: anchorPosition,
                previousActive: (!termChanged && !optionsChanged) ? snapshot.activeMatchIndex.flatMap { $0 < snapshot.matches.count ? snapshot.matches[$0] : nil } : nil
            )
            applySnapshot(term: term, matches: ranges, activeIndex: chosenIndex)
            return ranges[chosenIndex]
        }

        let ranges = snapshot.matches
        guard !ranges.isEmpty else {
            lastResult = nil
            return nil
        }

        let nextIndex: Int
        if let current = snapshot.activeMatchIndex, current >= 0, current < ranges.count {
            switch direction {
            case .next:
                nextIndex = (current + 1) % ranges.count
            case .previous:
                nextIndex = (current - 1 + ranges.count) % ranges.count
            }
        } else {
            nextIndex = selectInitialIndex(in: ranges, direction: direction, anchor: anchorPosition, previousActive: nil)
        }
        applySnapshot(term: term, matches: ranges, activeIndex: nextIndex)
        return ranges[nextIndex]
    }

    enum SearchDirection {
        case next
        case previous
    }

    @discardableResult
    func findNext(term: String, options: SearchOptions = SearchOptions()) -> SearchResult? {
        guard let match = performSearch(term: term, options: options, direction: .next, anchorPosition: lastSelection?.end) else {
            return nil
        }
        let res = SearchResult(term: term, col: match.col, row: match.row, size: match.length)
        lastResult = res
        lastSelection = selection(for: res)
        return res
    }

    @discardableResult
    func findPrevious(term: String, options: SearchOptions = SearchOptions()) -> SearchResult? {
        guard let match = performSearch(term: term, options: options, direction: .previous, anchorPosition: lastSelection?.start) else {
            return nil
        }
        let res = SearchResult(term: term, col: match.col, row: match.row, size: match.length)
        lastResult = res
        lastSelection = selection(for: res)
        return res
    }

    func findAll(term: String, options: SearchOptions = SearchOptions(), limit: Int = Constants.defaultHighlightLimit) -> [SearchResult] {
        guard state.isValidSearchTerm(term) else {
            return []
        }

        lineCache.initLinesCache()

        var results: [SearchResult] = []
        var prevResult: SearchResult?
        var result = engine.find(term: term, startRow: 0, startCol: 0, searchOptions: options)

        while let match = result {
            if results.count >= limit {
                break
            }
            if let prevResult, prevResult.row == match.row && prevResult.col == match.col {
                break
            }
            results.append(match)
            prevResult = match

            let nextPosition = advancePosition(from: Position(col: match.col, row: match.row), by: max(match.size, 1))
            result = engine.find(term: term, startRow: nextPosition.row, startCol: nextPosition.col, searchOptions: options)
        }

        return results
    }

    func selectionRange(for result: SearchResult) -> (start: Position, end: Position) {
        let start = Position(col: result.col, row: result.row)
        let end = advancePosition(from: start, by: max(result.size, 0))
        return (start, end)
    }

    // MARK: - Private Indexing

    private func rebuildMatchesPreservingAnchor(term: String, options: SearchOptions) {
        let previousMatch: SearchMatchRange? = {
            guard let idx = snapshot.activeMatchIndex, idx >= 0, idx < snapshot.matches.count else { return nil }
            return snapshot.matches[idx]
        }()
        let results = findAll(term: term, options: options, limit: Constants.defaultHighlightLimit)
        let ranges = results.map { SearchMatchRange(row: $0.row, col: $0.col, length: max(1, $0.size)) }
        needsMatchRebuild = false
        guard !ranges.isEmpty else {
            snapshot = SearchMatchSnapshot(term: term, matches: [], activeMatchIndex: nil)
            spansByRow.removeAll()
            return
        }
        let activeIdx = selectInitialIndex(in: ranges, direction: .next, anchor: nil, previousActive: previousMatch)
        applySnapshot(term: term, matches: ranges, activeIndex: activeIdx)
    }

    private func selectInitialIndex(
        in ranges: [SearchMatchRange],
        direction: SearchDirection,
        anchor: Position?,
        previousActive: SearchMatchRange?
    ) -> Int {
        if let previousActive {
            if let exact = ranges.firstIndex(of: previousActive) {
                return exact
            }
            if let nearest = ranges.firstIndex(where: {
                $0.row > previousActive.row || ($0.row == previousActive.row && $0.col >= previousActive.col)
            }) {
                return nearest
            }
        }
        guard let refPos = anchor else {
            return direction == .next ? 0 : (ranges.count - 1)
        }
        switch direction {
        case .next:
            if let idx = ranges.firstIndex(where: { $0.row > refPos.row || ($0.row == refPos.row && $0.col >= refPos.col) }) {
                return idx
            }
            return 0
        case .previous:
            if let idx = ranges.lastIndex(where: { $0.row < refPos.row || ($0.row == refPos.row && $0.col <= refPos.col) }) {
                return idx
            }
            return ranges.count - 1
        }
    }

    private func applySnapshot(term: String, matches: [SearchMatchRange], activeIndex: Int?) {
        snapshot = SearchMatchSnapshot(term: term, matches: matches, activeMatchIndex: activeIndex)
        var map: [Int: [RowSearchHighlightSpan]] = [:]
        let cols = max(1, terminal.cols)
        let totalLines = max(1, terminal.displayBuffer.lines.count)

        for (idx, match) in matches.enumerated() {
            let isActive = (idx == activeIndex)
            var remaining = max(1, match.length)
            var curRow = match.row
            var curCol = max(0, match.col)
            while remaining > 0 && curRow < totalLines {
                let take = min(remaining, max(1, cols - curCol))
                let endCol = min(cols, curCol + take)
                if curCol < endCol {
                    map[curRow, default: []].append(RowSearchHighlightSpan(columnRange: curCol..<endCol, isActive: isActive))
                }
                remaining -= take
                curRow += 1
                curCol = 0
            }
        }
        spansByRow = map
        if let activeIndex, activeIndex >= 0, activeIndex < matches.count {
            let m = matches[activeIndex]
            lastResult = SearchResult(term: term, col: m.col, row: m.row, size: m.length)
        } else {
            lastResult = nil
        }
    }

    private func selection(for result: SearchResult) -> SearchSelection {
        let range = selectionRange(for: result)
        return SearchSelection(start: range.start, end: range.end)
    }

    private func advancePosition(from position: Position, by cells: Int) -> Position {
        guard cells > 0 else {
            return position
        }
        let cols = max(terminal.cols, 1)
        let linearStart = position.row * cols + position.col
        let linearEnd = linearStart + cells
        let newRow = linearEnd / cols
        let newCol = linearEnd % cols
        return Position(col: newCol, row: newRow)
    }
}
