//
//  SemanticCommandBlock.swift
//  SwiftTerm
//
//  Public OSC 133 semantic shell command block models and buffer-line marker primitives.
//

import Foundation

/// Lifecycle phase of an OSC 133 semantic shell command block.
public enum SemanticCommandPhase: Sendable, Equatable {
    /// `OSC 133 ; A` received: primary prompt is being rendered.
    case prompt
    /// `OSC 133 ; B` received: interactive command input region has begun.
    case commandInput
    /// `OSC 133 ; C` received: command has started executing and emitting output.
    case running
    /// `OSC 133 ; D [; exitCode]` received (or superseded by a subsequent prompt): execution finished.
    case finished
}

/// Structured command block reconstructed from OSC 133 semantic markers in a terminal `Buffer`.
/// All row indices are 0-based buffer coordinates in `0 ..< displayBuffer.lines.count`.
public struct SemanticCommandBlock: Identifiable, Equatable, Sendable {
    public let id: UInt64
    public let phase: SemanticCommandPhase
    public let promptRowRange: ClosedRange<Int>
    public let promptStartCol: Int
    public let commandRowRange: ClosedRange<Int>?
    public let commandStartCol: Int?
    public let outputRowRange: ClosedRange<Int>?
    public let commandText: String?
    public let exitCode: Int?
    public let startTime: Date?
    public let endTime: Date?

    /// Internal exact column anchors used for precise output/command text extraction.
    let outputStartCol: Int?
    let outputEndColExclusive: Int?

    public init(
        id: UInt64,
        phase: SemanticCommandPhase,
        promptRowRange: ClosedRange<Int>,
        promptStartCol: Int,
        commandRowRange: ClosedRange<Int>?,
        commandStartCol: Int?,
        outputRowRange: ClosedRange<Int>?,
        commandText: String?,
        exitCode: Int?,
        startTime: Date?,
        endTime: Date?,
        outputStartCol: Int? = nil,
        outputEndColExclusive: Int? = nil
    ) {
        self.id = id
        self.phase = phase
        self.promptRowRange = promptRowRange
        self.promptStartCol = promptStartCol
        self.commandRowRange = commandRowRange
        self.commandStartCol = commandStartCol
        self.outputRowRange = outputRowRange
        self.commandText = commandText
        self.exitCode = exitCode
        self.startTime = startTime
        self.endTime = endTime
        self.outputStartCol = outputStartCol
        self.outputEndColExclusive = outputEndColExclusive
    }

    /// 0-based buffer row where the prompt started.
    public var promptStartRow: Int { promptRowRange.lowerBound }

    /// Full buffer row span covering prompt, command input, and output.
    public var fullRowRange: ClosedRange<Int> {
        let lower = promptRowRange.lowerBound
        var upper = promptRowRange.upperBound
        if let cmd = commandRowRange {
            upper = max(upper, cmd.upperBound)
        }
        if let out = outputRowRange {
            upper = max(upper, out.upperBound)
        }
        return lower...max(lower, upper)
    }

    /// Wall-clock execution duration once the command has finished.
    public var duration: TimeInterval? {
        guard let startTime, let endTime else { return nil }
        return max(0, endTime.timeIntervalSince(startTime))
    }

    /// `true` when `exitCode == 0`, `false` when non-zero, `nil` while running or when exit status was omitted.
    public var isSuccess: Bool? {
        exitCode.map { $0 == 0 }
    }

    /// Returns finished duration or live elapsed runtime if the command is currently `.running`.
    public func liveDuration(now: Date = Date()) -> TimeInterval? {
        if let duration {
            return duration
        }
        guard phase == .running, let startTime else { return nil }
        return max(0, now.timeIntervalSince(startTime))
    }
}

/// Value event emitted once by the engine when an OSC 133 command block transitions
/// into `.finished` for the first time (via explicit `OSC 133;D` or implicit `OSC 133;A`
/// superseding a `.running` block with `exitCode == nil`).
public struct TerminalSemanticCommandFinished: Sendable, Equatable {
    public let blockID: UInt64
    public let command: String?
    public let exitCode: Int?

    public init(blockID: UInt64, command: String?, exitCode: Int?) {
        self.blockID = blockID
        self.command = command
        self.exitCode = exitCode
    }
}

struct BufferLineSemanticMarker: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case promptStart
        case commandStart
        case commandExecuted
        case commandFinished(exitCode: Int?)
    }

    var kind: Kind
    var blockID: UInt64
    var col: Int
}

struct SemanticBlockMetadata: Equatable, Sendable {
    /// Sentinel output generation assigned to blocks decoded from checkpoints.
    /// Live `Terminal.semanticOutputGeneration` is strictly `>= 1`, so cold-restored blocks
    /// can never collide with any live process generation.
    static let restoredOutputGeneration: UInt64 = 0

    var id: UInt64
    var phase: SemanticCommandPhase
    var commandText: String?
    var exitCode: Int?
    var promptTime: Date
    var startTime: Date?
    var endTime: Date?
    var outputGeneration: UInt64
    var enteredAlternateScreen: Bool
    var hadCommandStart: Bool

    init(
        id: UInt64,
        phase: SemanticCommandPhase,
        commandText: String?,
        exitCode: Int?,
        promptTime: Date,
        startTime: Date?,
        endTime: Date?,
        outputGeneration: UInt64 = Self.restoredOutputGeneration,
        enteredAlternateScreen: Bool = false,
        hadCommandStart: Bool = false
    ) {
        self.id = id
        self.phase = phase
        self.commandText = commandText
        self.exitCode = exitCode
        self.promptTime = promptTime
        self.startTime = startTime
        self.endTime = endTime
        self.outputGeneration = outputGeneration
        self.enteredAlternateScreen = enteredAlternateScreen
        self.hadCommandStart = hadCommandStart
    }
}

/// Reference-type monotonic block ID and PTY output-generation owner held exclusively by `Terminal`
/// and shared by both buffers across resizes, snapshots, and resets.
final class SemanticBlockIDAllocator {
    private var nextID: UInt64
    private(set) var outputGeneration: UInt64 = 1

    init(nextID: UInt64 = 1) {
        self.nextID = max(1, nextID)
    }

    var currentNextID: UInt64 { nextID }

    func allocate() -> UInt64 {
        let id = nextID
        nextID &+= 1
        if nextID == 0 { nextID = 1 }
        return id
    }

    func raiseFloor(to candidate: UInt64) {
        if candidate > nextID {
            nextID = candidate
        }
    }

    /// Advances the live output generation, skipping `0` (`SemanticBlockMetadata.restoredOutputGeneration`).
    func advanceOutputGeneration() {
        outputGeneration &+= 1
        if outputGeneration == 0 { outputGeneration = 1 }
    }
}

// MARK: - Block Output Range Resolution (Own C/D Markers & Active Cursor Only)

extension BufferSemanticTracker {
    struct ValidatedOutputRange {
        let startRow: Int
        let startCol: Int
        let endRow: Int
        let endColExclusive: Int?
    }

    enum OutputRangeOutcome {
        case range(ValidatedOutputRange)
        case empty
        case unavailable
    }

    /// O(1) live active block range fingerprint derived directly from cursor + line markers (no shadow state).
    func liveActiveRangeSignature(in buffer: Buffer) -> LiveActiveRangeSignature {
        guard let id = activeBlockID, let meta = metadataByID[id],
              meta.phase == .commandInput || meta.phase == .running,
              buffer.lines.count > 0 else {
            return LiveActiveRangeSignature(blockID: nil, phase: nil, endHistoryRow: -1, hasOutput: false)
        }
        let totalLines = buffer.lines.count
        let cursorAbsY = min(max(0, buffer.yBase + buffer.y), totalLines - 1)
        let cursorX = max(0, buffer.x)
        let cursorHistoryRow = buffer.linesTop + cursorAbsY

        if meta.phase == .commandInput {
            return LiveActiveRangeSignature(
                blockID: id, phase: .commandInput, endHistoryRow: cursorHistoryRow, hasOutput: false
            )
        }

        guard let cursorLine = buffer.lines.existingLine(at: cursorAbsY) else {
            return LiveActiveRangeSignature(blockID: id, phase: .running, endHistoryRow: -1, hasOutput: false)
        }
        let trimmed = cursorLine.getTrimmedLength()
        let cursorIsEmptyLine = (cursorX == 0 && trimmed == 0)

        if let c = cursorLine.semanticMarkers?.last(where: { $0.blockID == id && $0.kind == .commandExecuted }) {
            let hasInline = trimmed > c.col || cursorX > c.col
            return LiveActiveRangeSignature(
                blockID: id, phase: .running,
                endHistoryRow: hasInline ? cursorHistoryRow : -1, hasOutput: hasInline
            )
        }

        let effectiveEnd = cursorIsEmptyLine ? (cursorHistoryRow - 1) : cursorHistoryRow
        let hasOutput: Bool
        if cursorIsEmptyLine, cursorAbsY > 0,
           let prevLine = buffer.lines.existingLine(at: cursorAbsY - 1),
           let c = prevLine.semanticMarkers?.last(where: { $0.blockID == id && $0.kind == .commandExecuted }) {
            let prevTrimmed = prevLine.getTrimmedLength()
            hasOutput = !(meta.hadCommandStart && c.col > 0 && prevTrimmed <= c.col) && prevTrimmed > c.col
        } else {
            hasOutput = !cursorIsEmptyLine || cursorAbsY > 0
        }
        return LiveActiveRangeSignature(
            blockID: id, phase: .running,
            endHistoryRow: hasOutput ? effectiveEnd : -1, hasOutput: hasOutput
        )
    }

    static func resolveOutputStart(
        cRow: Int, cCol: Int, hadCommandStart: Bool, maxEndRow: Int, in buffer: Buffer
    ) -> (row: Int, col: Int) {
        var outStartRow = cRow, startCol = cCol
        if hadCommandStart, cCol > 0,
           (buffer.lines.existingLine(at: cRow)?.getTrimmedLength() ?? 0) <= cCol,
           cRow + 1 <= maxEndRow, cRow + 1 < buffer.lines.count {
            outStartRow = cRow + 1; startCol = 0
        }
        return (outStartRow, startCol)
    }

    /// Resolves a finished block's output range strictly between its own C and D markers.
    /// Returns `.empty` for valid zero-length output (`C == D`) and `.unavailable` if `D` lies before `C`.
    static func resolveFinishedOutputRange(
        cRow: Int, cCol: Int, hadCommandStart: Bool, dRow: Int, dCol: Int, in buffer: Buffer
    ) -> OutputRangeOutcome {
        if dRow < cRow || (dRow == cRow && dCol < cCol) {
            return .unavailable
        }
        let (outStartRow, startCol) = resolveOutputStart(
            cRow: cRow, cCol: cCol, hadCommandStart: hadCommandStart, maxEndRow: dRow, in: buffer
        )
        if dRow == outStartRow {
            if dCol == startCol { return .empty }
            if dCol < startCol { return .unavailable }
            return .range(ValidatedOutputRange(
                startRow: outStartRow, startCol: startCol, endRow: outStartRow, endColExclusive: dCol
            ))
        }
        if dCol == 0 {
            let endRow = dRow - 1
            guard endRow >= outStartRow else { return .empty }
            return .range(ValidatedOutputRange(
                startRow: outStartRow, startCol: startCol, endRow: endRow, endColExclusive: nil
            ))
        }
        return .range(ValidatedOutputRange(
            startRow: outStartRow, startCol: startCol, endRow: dRow, endColExclusive: dCol
        ))
    }

    /// Resolves an active running block's output range from its own C marker to the current cursor.
    /// Returns `.unavailable` if the cursor moved before `C` so the endpoint cannot be located.
    static func liveRunningRange(
        cRow: Int, cCol: Int, hadCommandStart: Bool, in buffer: Buffer
    ) -> OutputRangeOutcome {
        let totalLines = buffer.lines.count
        guard totalLines > 0 else { return .empty }
        let cursorAbsY = min(max(0, buffer.yBase + buffer.y), totalLines - 1)
        let cursorX = max(0, buffer.x)
        let cRowTrimmed = buffer.lines.existingLine(at: cRow)?.getTrimmedLength() ?? 0
        if cursorAbsY < cRow || (cursorAbsY == cRow && cursorX < cCol && cRowTrimmed <= cCol) {
            return .unavailable
        }
        let (outStartRow, startCol) = resolveOutputStart(
            cRow: cRow, cCol: cCol, hadCommandStart: hadCommandStart, maxEndRow: cursorAbsY, in: buffer
        )
        if cursorAbsY > outStartRow {
            let isLiveEmptyCursor = (cursorX == 0 && (buffer.lines.existingLine(at: cursorAbsY)?.getTrimmedLength() ?? 0) == 0)
            let endRow = isLiveEmptyCursor ? (cursorAbsY - 1) : cursorAbsY
            guard endRow >= outStartRow else { return .empty }
            return .range(ValidatedOutputRange(
                startRow: outStartRow, startCol: startCol, endRow: min(totalLines - 1, endRow), endColExclusive: nil
            ))
        }
        let rowTrimmed = buffer.lines.existingLine(at: outStartRow)?.getTrimmedLength() ?? 0
        if rowTrimmed > startCol || cursorX > startCol {
            return .range(ValidatedOutputRange(
                startRow: outStartRow, startCol: startCol, endRow: outStartRow, endColExclusive: nil
            ))
        }
        return .empty
    }
}
