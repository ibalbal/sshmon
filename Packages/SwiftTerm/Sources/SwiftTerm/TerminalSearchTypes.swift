import Foundation

/// Immutable search query executed off-lock between parse slices (§3.1, §13.3).
/// Shared across `SwiftTerm` (macOS / iOS views) and `SSHMonCore`.
public struct TerminalSearchQuery: Equatable, Hashable, Sendable {
    public var text: String
    public var caseSensitive: Bool
    public var isRegex: Bool
    public var wholeWord: Bool

    public init(
        text: String,
        caseSensitive: Bool = false,
        isRegex: Bool = false,
        wholeWord: Bool = false
    ) {
        self.text = text
        self.caseSensitive = caseSensitive
        self.isRegex = isRegex
        self.wholeWord = wholeWord
    }
}

/// Search navigation direction (§13.3).
public enum TerminalSearchDirection: Equatable, Hashable, Sendable {
    case previous
    case next
}

/// Terminal search / navigation result status (§13.3).
public enum TerminalSearchStatus: Equatable, Hashable, Sendable {
    case ready
    case noMatches
    case cleared
    case invalidRegex
    case superseded
    case stale
}

/// Immutable search result summary with monotonic generation, current index,
/// hard hit ceiling (10,000), match row positions, and status (§13.3).
/// Shared across `SwiftTerm` (macOS / iOS views) and `SSHMonCore`.
public struct TerminalSearchSummary: Equatable, Hashable, Sendable {
    public let generation: UInt64
    public let matchCount: Int
    public let currentIndex: Int?
    public let truncated: Bool
    public let status: TerminalSearchStatus
    /// Absolute buffer row (`0 ..< totalRows`) of each recorded match in document order,
    /// 1-to-1 with `matchCount` (capped at 10,000, matching `truncated`).
    public let matchRows: [Int]
    /// Total line count in the searched buffer when `.ready` (`0` otherwise).
    public let totalRows: Int

    public init(
        generation: UInt64,
        matchCount: Int,
        currentIndex: Int?,
        truncated: Bool,
        status: TerminalSearchStatus,
        matchRows: [Int] = [],
        totalRows: Int = 0
    ) {
        self.generation = generation
        self.matchCount = matchCount
        self.currentIndex = currentIndex
        self.truncated = truncated
        self.status = status
        self.matchRows = matchRows
        self.totalRows = totalRows
    }
}
