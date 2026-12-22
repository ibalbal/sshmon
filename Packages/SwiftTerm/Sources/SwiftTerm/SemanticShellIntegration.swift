//
//  SemanticShellIntegration.swift
//  SwiftTerm
//
//  Reflow-safe OSC 133 semantic command block tracker backed directly by BufferLine markers
//  and PTY output-generation scoping.
//

import Foundation

/// Value-type semantic shell state attached to each `Buffer` (normal & snapshot).
struct BufferSemanticTracker {
    struct LiveActiveRangeSignature: Equatable {
        let blockID: UInt64?
        let phase: SemanticCommandPhase?
        let endHistoryRow: Int
        let hasOutput: Bool
    }

    private struct CacheKey: Equatable {
        let revision: UInt64
        let outputGeneration: UInt64
        let linesTop: Int
        let linesCount: Int
        let cursorAbsY: Int
        let cursorX: Int
    }

    private var idAllocator = SemanticBlockIDAllocator()
    var activeBlockID: UInt64?
    var metadataByID: [UInt64: SemanticBlockMetadata] = [:]
    var revision: UInt64 = 0
    private(set) var mutationVersion: UInt64 = 0

    private var cachedKey: CacheKey?
    private var cachedBlocks: [SemanticCommandBlock] = []

    /// Checkpoint-compatible computed property delegating directly to the shared allocator.
    /// Setting only raises the high-water mark and never regresses allocated IDs.
    var nextBlockID: UInt64 {
        get { idAllocator.currentNextID }
        set { idAllocator.raiseFloor(to: newValue) }
    }

    var currentOutputGeneration: UInt64 { idAllocator.outputGeneration }

    var hasTrackedBlocks: Bool { !metadataByID.isEmpty }

    /// Binds this tracker to `Terminal`'s unique allocator, absorbing any checkpoint high-water mark once.
    mutating func bind(idAllocator shared: SemanticBlockIDAllocator) {
        guard idAllocator !== shared else { return }
        shared.raiseFloor(to: idAllocator.currentNextID)
        idAllocator = shared
    }

    mutating func reset() {
        let hadState = activeBlockID != nil || !metadataByID.isEmpty
        activeBlockID = nil
        metadataByID.removeAll()
        if hadState { mutationVersion &+= 1 }
        revision &+= 1
        cachedKey = nil
        cachedBlocks = []
    }

    mutating func invalidateCache() {
        revision &+= 1
        cachedKey = nil
    }

    mutating func noteReflowInvalidated() {
        if hasTrackedBlocks { mutationVersion &+= 1 }
        invalidateCache()
    }

    mutating func noteLayoutInvalidated() {
        if hasTrackedBlocks { mutationVersion &+= 1 }
        invalidateCache()
    }

    /// Detaches any active block when the producing PTY / shell output generation advances,
    /// preserving screen content, existing block metadata, and monotonic IDs without writing
    /// any synthetic disconnect marker.
    @discardableResult
    mutating func clearActiveBlockOnGenerationAdvance() -> Bool {
        let hadState = activeBlockID != nil || !metadataByID.isEmpty
        activeBlockID = nil
        if hadState {
            mutationVersion &+= 1
            invalidateCache()
        }
        return hadState
    }

    /// Marks the currently active `.running` block as having entered the alternate screen.
    mutating func markActiveRunningEnteredAlternateScreen() {
        guard let id = activeBlockID, var meta = metadataByID[id], meta.phase == .running else { return }
        if !meta.enteredAlternateScreen {
            meta.enteredAlternateScreen = true
            metadataByID[id] = meta
            mutationVersion &+= 1
            invalidateCache()
        }
    }

    /// Garbage-collects metadata and invalidates cache/revision when markers scroll off the buffer
    /// (including DECSTBM scroll-region shifts where `linesTop` does not change).
    mutating func noteEvictedMarkers(_ markers: [BufferLineSemanticMarker]) {
        guard !markers.isEmpty else { return }
        for marker in markers {
            switch marker.kind {
            case .commandFinished:
                if metadataByID[marker.blockID]?.phase == .finished {
                    metadataByID.removeValue(forKey: marker.blockID)
                    if activeBlockID == marker.blockID { activeBlockID = nil }
                }
            case .promptStart, .commandStart:
                if activeBlockID != marker.blockID,
                   let meta = metadataByID[marker.blockID],
                   meta.phase == .prompt || meta.phase == .commandInput {
                    metadataByID.removeValue(forKey: marker.blockID)
                }
            case .commandExecuted:
                if activeBlockID != marker.blockID,
                   metadataByID[marker.blockID]?.phase == .running {
                    metadataByID.removeValue(forKey: marker.blockID)
                }
            }
        }
        mutationVersion &+= 1
        invalidateCache()
    }

    // MARK: - Single Completion Transition & OSC 133 Recording

    private mutating func finishBlockIfUnfinished(
        id: UInt64, in buffer: Buffer, row: Int, col: Int, exitCode: Int?, now: Date
    ) -> (changed: Bool, completion: TerminalSemanticCommandFinished?) {
        guard var meta = metadataByID[id], meta.phase != .finished else { return (false, nil) }
        let wasRunning = (meta.phase == .running)
        appendMarker(.init(kind: .commandFinished(exitCode: exitCode), blockID: id, col: col), to: buffer.lines[row])
        meta.phase = .finished
        meta.exitCode = exitCode
        meta.endTime = meta.endTime ?? now
        metadataByID[id] = meta
        let completion = wasRunning
            ? TerminalSemanticCommandFinished(blockID: id, command: meta.commandText, exitCode: exitCode)
            : nil
        return (true, completion)
    }

    @discardableResult
    mutating func recordPromptStart(
        in buffer: Buffer,
        row: Int,
        col: Int,
        now: Date = Date()
    ) -> TerminalSemanticCommandFinished? {
        guard row >= 0, row < buffer.lines.count else { return nil }
        let line = buffer.lines[row]
        let outputGeneration = idAllocator.outputGeneration
        var implicitCompletion: TerminalSemanticCommandFinished?

        if let prevID = activeBlockID, var prevMeta = metadataByID[prevID] {
            if prevMeta.phase == .running {
                implicitCompletion = finishBlockIfUnfinished(
                    id: prevID, in: buffer, row: row, col: col, exitCode: nil, now: now
                ).completion
            } else if prevMeta.phase == .prompt || prevMeta.phase == .commandInput {
                if line.semanticMarkers?.contains(where: { $0.blockID == prevID && $0.kind == .promptStart }) == true {
                    line.semanticMarkers?.removeAll(where: { $0.blockID == prevID })
                    appendMarker(.init(kind: .promptStart, blockID: prevID, col: col), to: line)
                    prevMeta.phase = .prompt
                    prevMeta.promptTime = now
                    prevMeta.outputGeneration = outputGeneration
                    prevMeta.enteredAlternateScreen = false
                    prevMeta.hadCommandStart = false
                    metadataByID[prevID] = prevMeta
                    mutationVersion &+= 1
                    invalidateCache()
                    return nil
                }
            }
        }

        let id = idAllocator.allocate()
        activeBlockID = id
        metadataByID[id] = SemanticBlockMetadata(
            id: id, phase: .prompt, commandText: nil, exitCode: nil,
            promptTime: now, startTime: nil, endTime: nil,
            outputGeneration: outputGeneration
        )
        appendMarker(.init(kind: .promptStart, blockID: id, col: col), to: line)
        pruneMetadataIfNeeded(in: buffer)
        mutationVersion &+= 1
        invalidateCache()
        return implicitCompletion
    }

    mutating func recordCommandStart(
        in buffer: Buffer,
        row: Int,
        col: Int,
        now: Date = Date()
    ) {
        guard row >= 0, row < buffer.lines.count else { return }
        if activeBlockID == nil || metadataByID[activeBlockID!]?.phase == .finished {
            _ = recordPromptStart(in: buffer, row: row, col: 0, now: now)
        }
        guard let id = activeBlockID, var meta = metadataByID[id] else { return }
        removeMarkers(ofKind: .commandStart, forBlock: id, in: buffer, upToRow: row)
        appendMarker(.init(kind: .commandStart, blockID: id, col: col), to: buffer.lines[row])
        meta.phase = .commandInput
        meta.hadCommandStart = true
        metadataByID[id] = meta
        mutationVersion &+= 1
        invalidateCache()
    }

    mutating func recordCommandExecuted(
        in buffer: Buffer,
        row: Int,
        col: Int,
        now: Date = Date(),
        characterProvider: ((CharData) -> Character)?
    ) {
        guard row >= 0, row < buffer.lines.count else { return }
        if activeBlockID == nil || metadataByID[activeBlockID!]?.phase == .finished {
            _ = recordPromptStart(in: buffer, row: row, col: 0, now: now)
        }
        guard let id = activeBlockID, var meta = metadataByID[id] else { return }
        appendMarker(.init(kind: .commandExecuted, blockID: id, col: col), to: buffer.lines[row])
        meta.phase = .running
        meta.startTime = now
        meta.commandText = extractCommandTextSnapshot(
            forBlock: id, executedRow: row, executedCol: col, in: buffer, characterProvider: characterProvider
        )
        metadataByID[id] = meta
        mutationVersion &+= 1
        invalidateCache()
    }

    @discardableResult
    mutating func recordCommandFinished(
        in buffer: Buffer, row: Int, col: Int, exitCode: Int?, now: Date = Date()
    ) -> TerminalSemanticCommandFinished? {
        guard row >= 0, row < buffer.lines.count, let id = activeBlockID else { return nil }
        let outcome = finishBlockIfUnfinished(id: id, in: buffer, row: row, col: col, exitCode: exitCode, now: now)
        guard outcome.changed else { return nil }
        mutationVersion &+= 1
        invalidateCache()
        return outcome.completion
    }

    // MARK: - Cached Block Query & Reflow Helpers

    mutating func blocks(
        in buffer: Buffer,
        characterProvider: ((CharData) -> Character)?
    ) -> [SemanticCommandBlock] {
        let totalLines = buffer.lines.count
        guard totalLines > 0, !metadataByID.isEmpty else { return [] }

        let cursorAbsY = min(max(0, buffer.yBase + buffer.y), totalLines - 1)
        let cursorX = max(0, buffer.x)
        let hasLiveBlock = activeBlockID.flatMap { metadataByID[$0] }.map { $0.phase != .finished } ?? false
        let key = CacheKey(
            revision: revision, outputGeneration: idAllocator.outputGeneration,
            linesTop: buffer.linesTop, linesCount: totalLines,
            cursorAbsY: hasLiveBlock ? cursorAbsY : -1, cursorX: hasLiveBlock ? cursorX : -1
        )
        if key == cachedKey { return cachedBlocks }

        let result = snapshotBlocks(in: buffer, characterProvider: characterProvider)
        cachedKey = key
        cachedBlocks = result
        return result
    }

    static func remapParagraphMarkers(
        sourceMarkersByRow: [[BufferLineSemanticMarker]?],
        sourceRowLengths: [Int],
        destLines: [BufferLine],
        destRowLengths: [Int],
        newCols: Int
    ) {
        var collected: [(logicalOffset: Int, marker: BufferLineSemanticMarker)] = []
        var prefixCells = 0
        for r in 0..<sourceMarkersByRow.count {
            let rowLen = r < sourceRowLengths.count ? sourceRowLengths[r] : 0
            if let markers = sourceMarkersByRow[r], !markers.isEmpty {
                for marker in markers { collected.append((prefixCells + max(0, marker.col), marker)) }
            }
            prefixCells += rowLen
        }
        for line in destLines { line.semanticMarkers = nil }
        guard !collected.isEmpty, !destLines.isEmpty else { return }

        let activeRowCount = max(1, min(destLines.count, destRowLengths.count))
        for item in collected {
            var remaining = item.logicalOffset
            var targetRow = 0
            while targetRow < activeRowCount - 1 {
                let len = destRowLengths[targetRow]
                if remaining < len { break }
                remaining -= len
                targetRow += 1
            }
            var updated = item.marker
            updated.col = min(max(0, remaining), max(0, newCols))
            if destLines[targetRow].semanticMarkers != nil {
                destLines[targetRow].semanticMarkers?.append(updated)
            } else {
                destLines[targetRow].semanticMarkers = [updated]
            }
        }
    }

    private func appendMarker(_ marker: BufferLineSemanticMarker, to line: BufferLine) {
        if line.semanticMarkers != nil { line.semanticMarkers?.append(marker) }
        else { line.semanticMarkers = [marker] }
    }

    private func removeMarkers(ofKind kind: BufferLineSemanticMarker.Kind, forBlock blockID: UInt64, in buffer: Buffer, upToRow: Int) {
        let low = max(0, upToRow - 16)
        let high = min(buffer.lines.count - 1, upToRow)
        guard low <= high else { return }
        for r in low...high {
            buffer.lines[r].semanticMarkers?.removeAll { $0.blockID == blockID && $0.kind == kind }
            if buffer.lines[r].semanticMarkers?.isEmpty == true { buffer.lines[r].semanticMarkers = nil }
        }
    }

    private mutating func pruneMetadataIfNeeded(in buffer: Buffer) {
        let cap = max(256, buffer.lines.maxLength)
        guard metadataByID.count > cap else { return }
        var referenced = Set<UInt64>()
        for r in 0..<buffer.lines.count {
            if let markers = buffer.lines.existingLine(at: r)?.semanticMarkers {
                for m in markers { referenced.insert(m.blockID) }
            }
        }
        if let activeBlockID { referenced.insert(activeBlockID) }
        metadataByID = metadataByID.filter { referenced.contains($0.key) }
    }

    private func extractCommandTextSnapshot(
        forBlock blockID: UInt64, executedRow: Int, executedCol: Int,
        in buffer: Buffer, characterProvider: ((CharData) -> Character)?
    ) -> String? {
        let searchStart = max(0, executedRow - 64)
        var cmdStart: (row: Int, col: Int)?
        for r in stride(from: executedRow, through: searchStart, by: -1) {
            if let markers = buffer.lines.existingLine(at: r)?.semanticMarkers,
               let b = markers.last(where: { $0.blockID == blockID && $0.kind == .commandStart }) {
                cmdStart = (r, b.col)
                break
            }
        }
        guard let b = cmdStart else { return nil }
        let endRow: Int
        let endCol: Int?
        if executedRow > b.row && executedCol == 0 && !(buffer.lines.existingLine(at: executedRow)?.isWrapped ?? false) {
            endRow = executedRow - 1; endCol = nil
        } else {
            endRow = executedRow; endCol = executedCol > 0 ? executedCol : nil
        }
        guard endRow >= b.row else { return "" }
        return Self.readSpanText(
            in: buffer, startRow: b.row, startCol: b.col, endRow: endRow,
            endColExclusive: endCol, characterProvider: characterProvider
        )?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func readSpanText(
        in buffer: Buffer, startRow: Int, startCol: Int, endRow: Int,
        endColExclusive: Int?, characterProvider: ((CharData) -> Character)?
    ) -> String? {
        let total = buffer.lines.count
        guard total > 0 else { return nil }
        let sRow = max(0, min(startRow, total - 1))
        let eRow = max(sRow, min(endRow, total - 1))
        var out = ""
        for r in sRow...eRow {
            guard let line = buffer.lines.existingLine(at: r) else { continue }
            if r > sRow && !line.isWrapped { out.append("\n") }
            let rowStart = (r == sRow) ? max(0, startCol) : 0
            let rowEnd = (r == eRow && endColExclusive != nil) ? max(rowStart, min(endColExclusive!, line.count)) : -1
            let chunk = line.translateToString(
                trimRight: true, startCol: rowStart, endCol: rowEnd, skipNullCellsFollowingWide: true
            ) { cell in
                let ch = characterProvider?(cell) ?? cell.getCharacter()
                return ch == "\0" ? " " : ch
            }
            out.append(chunk)
        }
        return out
    }
}
