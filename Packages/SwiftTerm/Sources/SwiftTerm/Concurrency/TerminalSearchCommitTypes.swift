import Foundation

/// Row-level history identity captured during a `readContent` search scan via `Terminal.sessionRow(at:)`.
public struct TerminalSearchRowAnchor: Sendable, Equatable {
    public let localRow: Int
    public let logicalLineID: UInt64
    public let logicalCellOffset: Int
    public let contentGeneration: UInt64

    public init(localRow: Int, logicalLineID: UInt64, logicalCellOffset: Int, contentGeneration: UInt64) {
        self.localRow = localRow
        self.logicalLineID = logicalLineID
        self.logicalCellOffset = logicalCellOffset
        self.contentGeneration = contentGeneration
    }
}

/// Immutable buffer/reflow/trim/row identity captured alongside search matches off-lock.
public struct TerminalSearchSnapshotIdentity: Sendable, Equatable {
    public let bufferGeneration: UInt64
    public let reflowGeneration: UInt64
    public let historyTrimBaseline: Int
    /// Unique matched rows sorted in strictly ascending `localRow` order.
    public let rowAnchors: [TerminalSearchRowAnchor]

    public init(
        bufferGeneration: UInt64,
        reflowGeneration: UInt64,
        historyTrimBaseline: Int,
        rowAnchors: [TerminalSearchRowAnchor]
    ) {
        self.bufferGeneration = bufferGeneration
        self.reflowGeneration = reflowGeneration
        self.historyTrimBaseline = historyTrimBaseline
        self.rowAnchors = rowAnchors
    }
}

public enum TerminalSearchStep: Sendable, Equatable {
    case previous
    case next
}

public enum TerminalSearchCommitKind: Sendable, Equatable {
    case matches(ranges: [TerminalHighlightRange], truncated: Bool, identity: TerminalSearchSnapshotIdentity)
    case noMatches
    case cleared
    case invalidRegex
}

public enum TerminalSearchCommitStatus: Sendable, Equatable {
    case ready
    case noMatches
    case cleared
    case invalidRegex
    case superseded
    case stale
}

public struct TerminalSearchCommitOutcome: Sendable, Equatable {
    public let generation: UInt64
    public let matchCount: Int
    public let currentIndex: Int?
    public let truncated: Bool
    public let status: TerminalSearchCommitStatus
    public let scrollState: TerminalScrollState
    /// Absolute buffer row (`0 ..< totalRows`) of each recorded match in document order,
    /// computed off-lock from the sole `TerminalStateGuard` highlight index.
    public let matchRows: [Int]
    /// Total line count in the active buffer at commit/navigation time (`0` when not `.ready`).
    public let totalRows: Int

    public init(
        generation: UInt64,
        matchCount: Int,
        currentIndex: Int?,
        truncated: Bool,
        status: TerminalSearchCommitStatus,
        scrollState: TerminalScrollState,
        matchRows: [Int] = [],
        totalRows: Int = 0
    ) {
        self.generation = generation
        self.matchCount = matchCount
        self.currentIndex = currentIndex
        self.truncated = truncated
        self.status = status
        self.scrollState = scrollState
        self.matchRows = matchRows
        self.totalRows = totalRows
    }

    func withMatchRows(_ matchRows: [Int], totalRows: Int) -> TerminalSearchCommitOutcome {
        TerminalSearchCommitOutcome(
            generation: generation,
            matchCount: matchCount,
            currentIndex: currentIndex,
            truncated: truncated,
            status: status,
            scrollState: scrollState,
            matchRows: matchRows,
            totalRows: totalRows
        )
    }
}

extension TerminalHighlightIndex {
    /// Extracts the absolute buffer row of every match off-lock after translating by `trimDelta`.
    func matchRows(trimDelta: Int) -> [Int] {
        guard count > 0 else { return [] }
        var rows: [Int] = []
        rows.reserveCapacity(count)
        for idx in 0..<count {
            rows.append(max(0, self[idx].startRow - trimDelta))
        }
        return rows
    }
}
