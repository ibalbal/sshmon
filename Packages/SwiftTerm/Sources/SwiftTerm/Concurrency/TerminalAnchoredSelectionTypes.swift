import Foundation

/// Explicit origin of a terminal palette slot (`default` theme fallback vs explicit OSC override).
///
/// The renderer MUST inspect this source state rather than comparing RGB values against defaults so
/// an explicit OSC 10/11/12/4 color equal to a default/theme RGB is still rendered verbatim and
/// never rewritten by `increasedContrast`.
public enum TerminalColorSource: UInt8, Equatable, Hashable, Sendable {
    case `default` = 0
    case explicit = 1
}

/// Compact 256-bit value-type bitset tracking which ANSI indices (`0...255`) carry explicit OSC 4 overrides.
/// Zero heap allocations, O(1) copy/equality under the viewport lock.
public struct TerminalAnsiOverrideMask: Equatable, Hashable, Sendable {
    private var w0: UInt64 = 0
    private var w1: UInt64 = 0
    private var w2: UInt64 = 0
    private var w3: UInt64 = 0

    public static let empty = TerminalAnsiOverrideMask()

    public init() {}

    public func contains(_ index: UInt8) -> Bool {
        let bit = UInt64(1) << UInt64(index & 63)
        switch index >> 6 {
        case 0: return (w0 & bit) != 0
        case 1: return (w1 & bit) != 0
        case 2: return (w2 & bit) != 0
        default: return (w3 & bit) != 0
        }
    }

    public mutating func insert(_ index: UInt8) {
        let bit = UInt64(1) << UInt64(index & 63)
        switch index >> 6 {
        case 0: w0 |= bit
        case 1: w1 |= bit
        case 2: w2 |= bit
        default: w3 |= bit
        }
    }

    public mutating func remove(_ index: UInt8) {
        let bit = ~(UInt64(1) << UInt64(index & 63))
        switch index >> 6 {
        case 0: w0 &= bit
        case 1: w1 &= bit
        case 2: w2 &= bit
        default: w3 &= bit
        }
    }

    public var isEmpty: Bool {
        (w0 | w1 | w2 | w3) == 0
    }
}

/// History-anchored selection request constructed from `TerminalPresentedSnapshot`.
///
/// Preserves BOTH endpoints' independent source `bufferGeneration`, `historyTrimBaseline`,
/// `reflowGeneration`, original mouse-down anchor coordinates, and optional logical-line anchors
/// (`logicalLineID` + `logicalCellOffset`) so concurrent scrollback eviction, buffer resets
/// (ED 3, alt-screen switch, restore), or width reflow either translate deterministically or reject
/// explicitly — NEVER clamping a trimmed anchor to row 0 or silently selecting recycled rows.
public struct TerminalAnchoredSelectionRequest: Equatable, Hashable, Sendable {
    /// Original mouse-down anchor's `bufferGeneration` (never overwritten from a later snapshot).
    public var bufferGeneration: UInt64
    /// Drag-end (extent) endpoint's `bufferGeneration`.
    public var endBufferGeneration: UInt64
    /// Original mouse-down anchor's scrollback trim baseline (`buffer.linesTop`).
    public var historyTrimBaseline: Int
    /// Drag-end endpoint's scrollback trim baseline.
    public var endHistoryTrimBaseline: Int
    /// Reflow generation when the start endpoint was captured.
    public var startReflowGeneration: UInt64
    /// Reflow generation when the end endpoint was captured.
    public var endReflowGeneration: UInt64
    public var startHistoryRow: Int
    public var startCol: Int
    public var endHistoryRow: Int
    public var endCol: Int
    /// Original mouse-down anchor coordinates prior to reverse-drag normalization.
    public var anchorHistoryRow: Int
    public var anchorCol: Int
    /// Optional deterministic logical-line identity & cell offset for reflow translation.
    public var startLogicalLineID: UInt64?
    public var startLogicalCellOffset: Int?
    public var endLogicalLineID: UInt64?
    public var endLogicalCellOffset: Int?
    public var startColumnSpan: Int
    public var endColumnSpan: Int
    public var isReverseDrag: Bool

    public init(
        bufferGeneration: UInt64,
        historyTrimBaseline: Int,
        startHistoryRow: Int,
        startCol: Int,
        endHistoryRow: Int,
        endCol: Int,
        endBufferGeneration: UInt64? = nil,
        endHistoryTrimBaseline: Int? = nil,
        startReflowGeneration: UInt64 = 0,
        endReflowGeneration: UInt64? = nil,
        anchorHistoryRow: Int? = nil,
        anchorCol: Int? = nil,
        startLogicalLineID: UInt64? = nil,
        startLogicalCellOffset: Int? = nil,
        endLogicalLineID: UInt64? = nil,
        endLogicalCellOffset: Int? = nil,
        startColumnSpan: Int = 1,
        endColumnSpan: Int = 1,
        isReverseDrag: Bool = false
    ) {
        self.bufferGeneration = bufferGeneration
        self.endBufferGeneration = endBufferGeneration ?? bufferGeneration
        self.historyTrimBaseline = historyTrimBaseline
        self.endHistoryTrimBaseline = endHistoryTrimBaseline ?? historyTrimBaseline
        self.startReflowGeneration = startReflowGeneration
        self.endReflowGeneration = endReflowGeneration ?? startReflowGeneration
        self.startHistoryRow = startHistoryRow
        self.startCol = startCol
        self.endHistoryRow = endHistoryRow
        self.endCol = endCol
        self.anchorHistoryRow = anchorHistoryRow ?? startHistoryRow
        self.anchorCol = anchorCol ?? startCol
        self.startLogicalLineID = startLogicalLineID
        self.startLogicalCellOffset = startLogicalCellOffset
        self.endLogicalLineID = endLogicalLineID
        self.endLogicalCellOffset = endLogicalCellOffset
        self.startColumnSpan = max(1, startColumnSpan)
        self.endColumnSpan = max(1, endColumnSpan)
        self.isReverseDrag = isReverseDrag
    }
}

/// Explicit outcome of applying a `TerminalAnchoredSelectionRequest` against `TerminalStateGuard`.
public enum TerminalAnchoredSelectionOutcome: Equatable, Sendable {
    /// Both endpoints validated and translated cleanly onto surviving buffer rows.
    case applied(TerminalSelectionRange)
    /// Rejected because buffer generation changed or a stale cross-reflow anchor could not be mapped.
    case rejectedBufferChanged
    /// Rejected because either the mouse-down anchor or extent was trimmed from scrollback.
    case rejectedTrimmed
}

/// Three-phase lock timing breakdown for B8 verification (separating wait, in-lock hold, and off-lock work).
public struct TerminalLockTimingMeasurement: Equatable, Sendable {
    public let totalWaitNs: UInt64
    public let totalHoldNs: UInt64
    public let maxSingleHoldNs: UInt64
    public let offLockNs: UInt64
    public let lockAcquisitions: Int

    public init(
        totalWaitNs: UInt64,
        totalHoldNs: UInt64,
        maxSingleHoldNs: UInt64,
        offLockNs: UInt64,
        lockAcquisitions: Int
    ) {
        self.totalWaitNs = totalWaitNs
        self.totalHoldNs = totalHoldNs
        self.maxSingleHoldNs = maxSingleHoldNs
        self.offLockNs = offLockNs
        self.lockAcquisitions = lockAcquisitions
    }
}
