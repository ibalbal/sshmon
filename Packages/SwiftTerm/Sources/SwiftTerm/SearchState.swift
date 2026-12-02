//
//  SearchState.swift
//  SwiftTerm
//
//  Multi-match search state, public match snapshot models, and per-row highlight spans.
//

import Foundation

/// Buffer-relative coordinates of a single terminal search match.
public struct SearchMatchRange: Equatable, Hashable, Sendable {
    /// 0-based row in `terminal.displayBuffer` (`0 ..< displayBuffer.lines.count`).
    public let row: Int
    /// 0-based starting column on `row`.
    public let col: Int
    /// Match cell span length (`>= 1`, wrapping across subsequent rows when `col + length > cols`).
    public let length: Int

    public init(row: Int, col: Int, length: Int) {
        self.row = row
        self.col = col
        self.length = length
    }
}

/// Immutable snapshot of all current search matches and the active match index.
public struct SearchMatchSnapshot: Equatable, Sendable {
    public static let empty = SearchMatchSnapshot(term: "", matches: [], activeMatchIndex: nil)

    public let term: String
    public let matches: [SearchMatchRange]
    /// 0-based index into `matches` for the currently focused match, or `nil` when empty.
    public let activeMatchIndex: Int?

    public init(term: String, matches: [SearchMatchRange], activeMatchIndex: Int?) {
        self.term = term
        self.matches = matches
        self.activeMatchIndex = activeMatchIndex
    }

    public var totalCount: Int { matches.count }
    public var activeOneBasedIndex: Int? { activeMatchIndex.map { $0 + 1 } }
}

/// Per-row column span used by CoreGraphics and Metal row renderers to paint all matches simultaneously.
struct RowSearchHighlightSpan: Equatable, Hashable, Sendable {
    let columnRange: Range<Int>
    let isActive: Bool
}

final class SearchState {
    var cachedSearchTerm: String?
    var lastSearchOptions: SearchOptions?

    func isValidSearchTerm(_ term: String) -> Bool {
        !term.isEmpty
    }

    func didOptionsChange(_ newOptions: SearchOptions?) -> Bool {
        guard let lastSearchOptions else {
            return true
        }
        guard let newOptions else {
            return false
        }
        return lastSearchOptions.caseSensitive != newOptions.caseSensitive ||
            lastSearchOptions.regex != newOptions.regex ||
            lastSearchOptions.wholeWord != newOptions.wholeWord
    }

    func reset() {
        cachedSearchTerm = nil
        lastSearchOptions = nil
    }
}
