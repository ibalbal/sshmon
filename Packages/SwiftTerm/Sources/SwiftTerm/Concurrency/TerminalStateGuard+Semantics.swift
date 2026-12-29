import Foundation
import os

/// Process-unique monotonic revision sequence so cross-Core revision misuse naturally yields `.stale`.
enum TerminalSemanticRevisionSequence {
    private static let lock = OSAllocatedUnfairLock(initialState: UInt64(0))

    static func next() -> UInt64 {
        lock.withLock { value in
            value &+= 1
            if value == 0 { value = 1 }
            return value
        }
    }
}

extension BufferSemanticTracker {
    private struct RawAnchors {
        var prompt: (row: Int, col: Int)?
        var commandStart: (row: Int, col: Int)?
        var executed: (row: Int, col: Int)?
        var finished: (row: Int, col: Int, exitCode: Int?)?

        var hasStartAnchor: Bool {
            prompt != nil || commandStart != nil || executed != nil
        }
    }

    private func scanAnchors(forBlock targetID: UInt64, in buffer: Buffer) -> RawAnchors {
        var raw = RawAnchors()
        for row in 0..<buffer.lines.count {
            guard let markers = buffer.lines.existingLine(at: row)?.semanticMarkers, !markers.isEmpty else { continue }
            for marker in markers where marker.blockID == targetID {
                switch marker.kind {
                case .promptStart: if raw.prompt == nil { raw.prompt = (row, marker.col) }
                case .commandStart: raw.commandStart = (row, marker.col)
                case .commandExecuted: raw.executed = (row, marker.col)
                case .commandFinished(let code): raw.finished = (row, marker.col, code)
                }
            }
        }
        return raw
    }

    /// Resolves currently displayed output between this block's own C and D (or live cursor) markers
    /// within the same PTY output generation. Missing C/D -> `.notFound`; prior generation,
    /// alternate-screen entry while running, or unlocatable endpoint -> `.unavailable`.
    func validatedOutput(
        for blockID: UInt64,
        in buffer: Buffer,
        characterProvider: ((CharData) -> Character)?
    ) throws -> (commandText: String?, range: ValidatedOutputRange?) {
        let currentOutputGeneration = self.currentOutputGeneration
        guard buffer.lines.count > 0, let meta = metadataByID[blockID] else {
            throw TerminalGuardSemanticReadError.notFound
        }
        let raw = scanAnchors(forBlock: blockID, in: buffer)
        guard raw.hasStartAnchor else {
            throw TerminalGuardSemanticReadError.notFound
        }

        let cmdText: String? = meta.commandText ?? {
            guard let b = raw.commandStart else { return nil }
            let endRow: Int
            if let c = raw.executed {
                endRow = (c.row > b.row && c.col == 0 && !(buffer.lines.existingLine(at: c.row)?.isWrapped ?? false)) ? (c.row - 1) : c.row
            } else if meta.phase == .commandInput && blockID == activeBlockID {
                endRow = min(buffer.lines.count - 1, max(b.row, buffer.yBase + buffer.y))
            } else {
                endRow = b.row
            }
            return Self.readSpanText(
                in: buffer, startRow: b.row, startCol: b.col, endRow: max(b.row, endRow),
                endColExclusive: nil, characterProvider: characterProvider
            )?.trimmingCharacters(in: .whitespacesAndNewlines)
        }()

        let hadB = meta.hadCommandStart || raw.commandStart != nil
        switch meta.phase {
        case .prompt, .commandInput:
            guard meta.outputGeneration == currentOutputGeneration else {
                throw TerminalGuardSemanticReadError.unavailable
            }
            return (cmdText, nil)

        case .running:
            guard let c = raw.executed else {
                throw TerminalGuardSemanticReadError.notFound
            }
            guard meta.outputGeneration == currentOutputGeneration,
                  blockID == activeBlockID,
                  !meta.enteredAlternateScreen else {
                throw TerminalGuardSemanticReadError.unavailable
            }
            switch Self.liveRunningRange(cRow: c.row, cCol: c.col, hadCommandStart: hadB, in: buffer) {
            case .range(let range): return (cmdText, range)
            case .empty: return (cmdText, nil)
            case .unavailable: throw TerminalGuardSemanticReadError.unavailable
            }

        case .finished:
            let didExecute = (meta.startTime != nil || raw.executed != nil)
            if !didExecute {
                guard raw.finished != nil else { throw TerminalGuardSemanticReadError.notFound }
                guard meta.outputGeneration == currentOutputGeneration else {
                    throw TerminalGuardSemanticReadError.unavailable
                }
                return (cmdText, nil)
            }
            guard let c = raw.executed, let d = raw.finished else {
                throw TerminalGuardSemanticReadError.notFound
            }
            guard meta.outputGeneration == currentOutputGeneration,
                  !meta.enteredAlternateScreen else {
                throw TerminalGuardSemanticReadError.unavailable
            }
            switch Self.resolveFinishedOutputRange(
                cRow: c.row, cCol: c.col, hadCommandStart: hadB, dRow: d.row, dCol: d.col, in: buffer
            ) {
            case .range(let range): return (cmdText, range)
            case .empty: return (cmdText, nil)
            case .unavailable: throw TerminalGuardSemanticReadError.unavailable
            }
        }
    }

    /// Non-mutating reconstruction safe inside `TerminalStateGuard.readContent` under TSan.
    /// Every block's output range comes strictly from its own C/D markers (or live cursor for the
    /// active running block) within the current PTY output generation.
    func snapshotBlocks(
        in buffer: Buffer,
        characterProvider: ((CharData) -> Character)?
    ) -> [SemanticCommandBlock] {
        let currentOutputGeneration = self.currentOutputGeneration
        let totalLines = buffer.lines.count
        guard totalLines > 0, !metadataByID.isEmpty else { return [] }
        let cursorAbsY = min(max(0, buffer.yBase + buffer.y), totalLines - 1)

        var orderedIDs: [UInt64] = []
        var anchorsByID: [UInt64: RawAnchors] = [:]
        for row in 0..<totalLines {
            guard let markers = buffer.lines.existingLine(at: row)?.semanticMarkers, !markers.isEmpty else { continue }
            for marker in markers {
                if anchorsByID[marker.blockID] == nil {
                    orderedIDs.append(marker.blockID)
                    anchorsByID[marker.blockID] = RawAnchors()
                }
                switch marker.kind {
                case .promptStart:
                    if anchorsByID[marker.blockID]?.prompt == nil { anchorsByID[marker.blockID]?.prompt = (row, marker.col) }
                case .commandStart:
                    anchorsByID[marker.blockID]?.commandStart = (row, marker.col)
                case .commandExecuted:
                    anchorsByID[marker.blockID]?.executed = (row, marker.col)
                case .commandFinished(let code):
                    anchorsByID[marker.blockID]?.finished = (row, marker.col, code)
                }
            }
        }

        orderedIDs.sort()
        var result: [SemanticCommandBlock] = []
        result.reserveCapacity(orderedIDs.count)

        for id in orderedIDs {
            guard let raw = anchorsByID[id], raw.hasStartAnchor else { continue }
            let meta = metadataByID[id]
            let phase = meta?.phase ?? (raw.finished != nil ? .finished : (raw.executed != nil ? .running : (raw.commandStart != nil ? .commandInput : .prompt)))

            let pStartRow = raw.prompt?.row ?? raw.commandStart?.row ?? raw.executed?.row ?? 0
            let pStartCol = raw.prompt?.col ?? 0
            let pEndRow: Int = {
                if let b = raw.commandStart { return max(pStartRow, (b.col == 0 && b.row > pStartRow) ? (b.row - 1) : b.row) }
                if let c = raw.executed { return max(pStartRow, (c.col == 0 && c.row > pStartRow) ? (c.row - 1) : c.row) }
                return pStartRow
            }()
            let promptRange = pStartRow...min(totalLines - 1, max(pStartRow, pEndRow))

            var commandRange: ClosedRange<Int>?
            if let b = raw.commandStart {
                let bRow = max(0, min(b.row, totalLines - 1))
                if let c = raw.executed {
                    let cmdEnd = (c.row > bRow && c.col == 0 && !(buffer.lines.existingLine(at: c.row)?.isWrapped ?? false)) ? (c.row - 1) : c.row
                    commandRange = bRow...min(totalLines - 1, max(bRow, cmdEnd))
                } else if phase == .commandInput && id == activeBlockID {
                    commandRange = bRow...min(totalLines - 1, max(bRow, cursorAbsY))
                } else {
                    commandRange = bRow...bRow
                }
            }

            let outputEligible = (meta?.outputGeneration == currentOutputGeneration)
                && !(meta?.enteredAlternateScreen ?? false)
            let hadB = (meta?.hadCommandStart ?? false) || raw.commandStart != nil
            var outputRange: ClosedRange<Int>?
            var outStartCol: Int?
            var outEndCol: Int?

            if outputEligible {
                if phase == .finished, let c = raw.executed, let d = raw.finished {
                    if case .range(let resolved) = Self.resolveFinishedOutputRange(
                        cRow: c.row, cCol: c.col, hadCommandStart: hadB, dRow: d.row, dCol: d.col, in: buffer
                    ) {
                        outputRange = resolved.startRow...min(totalLines - 1, resolved.endRow)
                        outStartCol = resolved.startCol
                        outEndCol = resolved.endColExclusive
                    }
                } else if phase == .running, id == activeBlockID, let c = raw.executed {
                    if case .range(let live) = Self.liveRunningRange(
                        cRow: c.row, cCol: c.col, hadCommandStart: hadB, in: buffer
                    ) {
                        outputRange = live.startRow...live.endRow
                        outStartCol = live.startCol
                        outEndCol = live.endColExclusive
                    }
                }
            }

            let cmdText: String? = meta?.commandText ?? {
                guard let b = raw.commandStart, let cmdRange = commandRange else { return nil }
                return Self.readSpanText(
                    in: buffer, startRow: b.row, startCol: b.col, endRow: cmdRange.upperBound,
                    endColExclusive: nil, characterProvider: characterProvider
                )?.trimmingCharacters(in: .whitespacesAndNewlines)
            }()

            result.append(SemanticCommandBlock(
                id: id, phase: phase, promptRowRange: promptRange, promptStartCol: pStartCol,
                commandRowRange: commandRange, commandStartCol: raw.commandStart?.col,
                outputRowRange: outputRange, commandText: cmdText,
                exitCode: meta?.exitCode ?? raw.finished?.exitCode,
                startTime: meta?.startTime, endTime: meta?.endTime,
                outputStartCol: outStartCol, outputEndColExclusive: outEndCol
            ))
        }
        return result
    }
}

extension Terminal {
    /// Returns a line from the specified buffer's active screen (`yBase + row`), unaffected by `yDisp`.
    public func getActiveLine(row: Int, in kind: BufferKind) -> BufferLine? {
        guard row >= 0, row < rows else { return nil }
        let target = bufferFromKind(kind: kind)
        let absRow = row + target.yBase
        guard absRow >= 0, absRow < target.lines.count else { return nil }
        return target.lines.existingLine(at: absRow)
    }

    /// True ONLY when `BufferSemanticTracker.activeBlockID` is currently `.running` in `currentOutputGeneration`.
    /// Historical `.running` blocks left behind by prior PTY generations never report as live running commands.
    public func hasLiveRunningSemanticCommand() -> Bool {
        guard !isCurrentBufferAlternate else { return false }
        let tracker = buffer.semanticTracker
        guard let id = tracker.activeBlockID, let meta = tracker.metadataByID[id] else { return false }
        return meta.phase == .running && meta.outputGeneration == tracker.currentOutputGeneration
    }

    /// Authoritative current-generation OSC 133 `133;B` live command-input edit region.
    /// Returns `nil` on alternate screen, after PTY generation advance or checkpoint cold restore, or without live `133;B`.
    public func liveCommandEditRegion() -> TerminalLiveCommandEditRegion? {
        guard !isCurrentBufferAlternate else { return nil }
        let buf = buffer, tracker = buf.semanticTracker, totalLines = buf.lines.count
        guard totalLines > 0, let id = tracker.activeBlockID, let meta = tracker.metadataByID[id],
              meta.phase == .commandInput, meta.outputGeneration == tracker.currentOutputGeneration,
              !meta.enteredAlternateScreen else { return nil }
        var bAnchor: (row: Int, col: Int)?
        for row in 0..<totalLines {
            guard let markers = buf.lines.existingLine(at: row)?.semanticMarkers, !markers.isEmpty else { continue }
            for marker in markers where marker.blockID == id {
                switch marker.kind {
                case .commandStart: bAnchor = (row, marker.col)
                case .commandExecuted, .commandFinished: return nil
                case .promptStart: break
                }
            }
        }
        guard let b = bAnchor, b.row >= 0, b.row < totalLines else { return nil }
        let screenRow = rows > 0 ? max(0, min(rows - 1, buf.y)) : 0
        let cursorCol = max(0, min(cols, buf.x))
        let cursorAbsRow = min(max(0, buf.yBase + screenRow), totalLines - 1)
        guard cursorAbsRow > b.row || (cursorAbsRow == b.row && cursorCol >= b.col) else { return nil }

        var endRow = max(b.row, cursorAbsRow)
        while endRow + 1 < totalLines, buf.lines.existingLine(at: endRow + 1)?.isWrapped == true { endRow += 1 }
        let before = extractEditSpan(in: buf, startRow: b.row, startCol: b.col, endRow: cursorAbsRow, endColExclusive: cursorCol, trimEnd: false)
        let after = extractEditSpan(in: buf, startRow: cursorAbsRow, startCol: cursorCol, endRow: endRow, endColExclusive: nil, trimEnd: true)
        let afterEditScreenRow = max(screenRow + 1, (endRow - buf.yBase) + 1)
        var hasRowsBelow = false
        if afterEditScreenRow < rows {
            for r in max(0, afterEditScreenRow)..<rows where (getActiveLine(row: r, in: .active)?.getTrimmedLength() ?? 0) > 0 {
                hasRowsBelow = true; break
            }
        }
        return TerminalLiveCommandEditRegion(
            blockID: id, startRow: b.row, startCol: b.col, endRow: endRow,
            textBeforeCursor: before, textAfterCursor: after, hasNonEmptyScreenRowsBelowEdit: hasRowsBelow
        )
    }

    private func extractEditSpan(
        in buf: Buffer, startRow: Int, startCol: Int, endRow: Int, endColExclusive: Int?, trimEnd: Bool
    ) -> String {
        let total = buf.lines.count
        guard total > 0, startRow <= endRow else { return "" }
        let s = max(0, min(startRow, total - 1)), e = max(s, min(endRow, total - 1))
        var out = ""
        for row in s...e {
            guard let line = buf.lines.existingLine(at: row) else { continue }
            if row > s && !line.isWrapped { out.append("\n") }
            let left = (row == s) ? min(max(0, startCol), line.count) : 0
            let right = (row == e && endColExclusive != nil) ? min(max(left, endColExclusive!), line.count) : line.count
            guard left < right else { continue }
            let nextWrapped = (row + 1 < total) && (buf.lines.existingLine(at: row + 1)?.isWrapped == true)
            let trim = (row < e) ? !nextWrapped : trimEnd
            out.append(line.translateToString(trimRight: trim, startCol: left, endCol: right, skipNullCellsFollowingWide: true) {
                let ch = self.getCharacter(for: $0)
                return ch == "\0" ? " " : ch
            })
        }
        return out
    }
}

/// Authoritative live OSC 133 `133;B` active command-input region verified by `BufferSemanticTracker`
/// (`activeBlockID == blockID` and `outputGeneration == currentOutputGeneration`).
public struct TerminalLiveCommandEditRegion: Sendable, Equatable {
    public let blockID: UInt64
    public let startRow: Int
    public let startCol: Int
    public let endRow: Int
    public let textBeforeCursor: String
    public let textAfterCursor: String
    public let hasNonEmptyScreenRowsBelowEdit: Bool

    public init(
        blockID: UInt64, startRow: Int, startCol: Int, endRow: Int,
        textBeforeCursor: String, textAfterCursor: String, hasNonEmptyScreenRowsBelowEdit: Bool
    ) {
        self.blockID = blockID
        self.startRow = startRow
        self.startCol = startCol
        self.endRow = endRow
        self.textBeforeCursor = textBeforeCursor
        self.textAfterCursor = textAfterCursor
        self.hasNonEmptyScreenRowsBelowEdit = hasNonEmptyScreenRowsBelowEdit
    }
}

/// Immutable point-in-time snapshot of parser-owned interaction modes.
public struct TerminalGuardModeSnapshot: Sendable, Equatable {
    public let alternateScreen: Bool
    public let bracketedPasteMode: Bool
    public let mouseReportingEnabled: Bool
    public let mouseButtonMotionEnabled: Bool
    public let mouseAnyMotionEnabled: Bool
    public let cursorHidden: Bool
    public let synchronizedOutput: Bool

    public init(
        alternateScreen: Bool = false, bracketedPasteMode: Bool = false,
        mouseReportingEnabled: Bool = false,
        mouseButtonMotionEnabled: Bool = false,
        mouseAnyMotionEnabled: Bool = false,
        cursorHidden: Bool = false, synchronizedOutput: Bool = false
    ) {
        self.alternateScreen = alternateScreen
        self.bracketedPasteMode = bracketedPasteMode
        self.mouseReportingEnabled = mouseReportingEnabled
        self.mouseButtonMotionEnabled = mouseButtonMotionEnabled
        self.mouseAnyMotionEnabled = mouseAnyMotionEnabled
        self.cursorHidden = cursorHidden
        self.synchronizedOutput = synchronizedOutput
    }
}

/// O(1) mode + semantic revision summary readable from any thread under the short viewport lock.
public struct TerminalGuardSemanticSummary: Sendable, Equatable {
    public let modes: TerminalGuardModeSnapshot
    public let revision: UInt64

    public init(modes: TerminalGuardModeSnapshot, revision: UInt64) {
        self.modes = modes
        self.revision = revision
    }
}

/// Point-in-time semantic snapshot read atomically from `terminal.buffer` between parse slices.
public struct TerminalGuardSemanticSnapshot: Sendable, Equatable {
    public let revision: UInt64
    public let bufferGeneration: UInt64
    public let reflowGeneration: UInt64
    public let historyTrimBaseline: Int
    public let blocks: [SemanticCommandBlock]

    public init(
        revision: UInt64, bufferGeneration: UInt64, reflowGeneration: UInt64,
        historyTrimBaseline: Int, blocks: [SemanticCommandBlock]
    ) {
        self.revision = revision
        self.bufferGeneration = bufferGeneration
        self.reflowGeneration = reflowGeneration
        self.historyTrimBaseline = historyTrimBaseline
        self.blocks = blocks
    }
}

public enum TerminalGuardSemanticReadError: Error, Sendable, Equatable {
    case stale
    case notFound
    case unavailable
}

extension TerminalStateGuard {
    /// O(1) snapshot of current parser modes and process-unique semantic revision.
    public func semanticStateSummary() -> TerminalGuardSemanticSummary {
        withViewportLock { terminal in
            TerminalGuardSemanticSummary(
                modes: TerminalGuardModeSnapshot(
                    alternateScreen: terminal.isCurrentBufferAlternate,
                    bracketedPasteMode: terminal.bracketedPasteMode,
                    mouseReportingEnabled: terminal.mouseMode != .off,
                    mouseButtonMotionEnabled: terminal.mouseMode.sendButtonTracking(),
                    mouseAnyMotionEnabled: terminal.mouseMode.sendMotionEvent(),
                    cursorHidden: terminal.cursorHidden,
                    synchronizedOutput: terminal.isSynchronizedOutputActive
                ),
                revision: terminal.semanticRevision
            )
        }
    }

    /// Advances the semantic output generation and detaches any active running block when the
    /// producing PTY or shell process changes (new remote session, new local process, cold restore),
    /// invalidating prior-generation output reads while keeping screen content, metadata, and IDs.
    public func advanceSemanticOutputGeneration() {
        withParserLock { $0.advanceSemanticOutputGenerationLocked() }
    }

    /// Parser-queue-only atomic semantic snapshot from `terminal.buffer` at a single instant.
    public func semanticSnapshot() -> TerminalGuardSemanticSnapshot {
        readContent { terminal in
            let activeBuffer = terminal.buffer
            let revision = terminal.semanticRevision
            let bufferGeneration = terminal.bufferGeneration
            let reflowGeneration = terminal.reflowGeneration
            let historyTrimBaseline = activeBuffer.linesTop
            if terminal.isCurrentBufferAlternate {
                return TerminalGuardSemanticSnapshot(
                    revision: revision, bufferGeneration: bufferGeneration,
                    reflowGeneration: reflowGeneration, historyTrimBaseline: historyTrimBaseline, blocks: []
                )
            }
            let blocks = activeBuffer.semanticTracker.snapshotBlocks(
                in: activeBuffer,
                characterProvider: { terminal.getCharacter(for: $0) }
            )
            return TerminalGuardSemanticSnapshot(
                revision: revision, bufferGeneration: bufferGeneration,
                reflowGeneration: reflowGeneration, historyTrimBaseline: historyTrimBaseline,
                blocks: blocks
            )
        }
    }

    /// Parser-queue-only extraction of a command block's currently displayed logical text between
    /// its own C and D (or active cursor) markers within the current PTY output generation.
    public func extractCommandOutput(blockID: UInt64, revision: UInt64, includeCommand: Bool) throws -> String {
        try readContent { terminal in
            guard terminal.semanticRevision == revision else { throw TerminalGuardSemanticReadError.stale }
            guard !terminal.isCurrentBufferAlternate else { throw TerminalGuardSemanticReadError.notFound }
            let activeBuffer = terminal.buffer
            let validated = try activeBuffer.semanticTracker.validatedOutput(
                for: blockID,
                in: activeBuffer,
                characterProvider: { terminal.getCharacter(for: $0) }
            )
            let outputText: String
            if let range = validated.range {
                guard range.startRow >= 0, range.endRow < activeBuffer.lines.count,
                      let endLine = activeBuffer.lines.existingLine(at: range.endRow) else {
                    throw TerminalGuardSemanticReadError.notFound
                }
                outputText = terminal.logicalText(in: TerminalSelectionRange(
                    startRow: range.startRow, startCol: range.startCol,
                    endRow: range.endRow, endCol: range.endColExclusive ?? endLine.count
                ))
            } else {
                outputText = ""
            }
            guard includeCommand, let cmd = validated.commandText, !cmd.isEmpty else { return outputText }
            return outputText.isEmpty ? "$ \(cmd)" : "$ \(cmd)\n\(outputText)"
        }
    }
}
