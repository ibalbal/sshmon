//
//  SemanticShellIntegration.swift
//  SwiftTerm
//
//  Reflow-safe OSC 133 semantic command block tracker backed directly by BufferLine markers.
//

import Foundation

/// Value-type semantic shell state attached to each `Buffer` (normal & snapshot).
struct BufferSemanticTracker {
    private(set) var nextBlockID: UInt64 = 1
    private(set) var activeBlockID: UInt64?
    private(set) var metadataByID: [UInt64: SemanticBlockMetadata] = [:]
    private(set) var revision: UInt64 = 0

    private struct CacheKey: Equatable {
        let revision: UInt64
        let linesTop: Int
        let linesCount: Int
        let cursorAbsY: Int
        let cursorX: Int
    }
    private var cachedKey: CacheKey?
    private var cachedBlocks: [SemanticCommandBlock] = []

    mutating func reset() {
        activeBlockID = nil
        metadataByID.removeAll()
        revision &+= 1
        cachedKey = nil
        cachedBlocks = []
    }

    mutating func invalidateCache() {
        revision &+= 1
        cachedKey = nil
    }

    // MARK: - OSC 133 Event Recording

    mutating func recordPromptStart(in buffer: Buffer, row: Int, col: Int, now: Date = Date()) {
        guard row >= 0, row < buffer.lines.count else { return }
        let line = buffer.lines[row]

        if let prevID = activeBlockID, var prevMeta = metadataByID[prevID] {
            if prevMeta.phase == .running {
                prevMeta.phase = .finished
                prevMeta.endTime = prevMeta.endTime ?? now
                metadataByID[prevID] = prevMeta
                appendMarker(.init(kind: .commandFinished(exitCode: nil), blockID: prevID, col: col), to: line)
            } else if prevMeta.phase == .prompt || prevMeta.phase == .commandInput {
                if line.semanticMarkers?.contains(where: { $0.blockID == prevID && $0.kind == .promptStart }) == true {
                    line.semanticMarkers?.removeAll(where: { $0.blockID == prevID })
                    appendMarker(.init(kind: .promptStart, blockID: prevID, col: col), to: line)
                    prevMeta.phase = .prompt
                    prevMeta.promptTime = now
                    metadataByID[prevID] = prevMeta
                    invalidateCache()
                    return
                }
            }
        }

        let id = nextBlockID
        nextBlockID &+= 1
        activeBlockID = id
        metadataByID[id] = SemanticBlockMetadata(
            id: id, phase: .prompt, commandText: nil, exitCode: nil,
            promptTime: now, startTime: nil, endTime: nil
        )
        appendMarker(.init(kind: .promptStart, blockID: id, col: col), to: line)
        pruneMetadataIfNeeded(in: buffer)
        invalidateCache()
    }

    mutating func recordCommandStart(in buffer: Buffer, row: Int, col: Int, now: Date = Date()) {
        guard row >= 0, row < buffer.lines.count else { return }
        if activeBlockID == nil || metadataByID[activeBlockID!]?.phase == .finished {
            recordPromptStart(in: buffer, row: row, col: 0, now: now)
        }
        guard let id = activeBlockID, var meta = metadataByID[id] else { return }
        removeMarkers(ofKind: .commandStart, forBlock: id, in: buffer, upToRow: row)
        appendMarker(.init(kind: .commandStart, blockID: id, col: col), to: buffer.lines[row])
        meta.phase = .commandInput
        metadataByID[id] = meta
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
            recordPromptStart(in: buffer, row: row, col: 0, now: now)
        }
        guard let id = activeBlockID, var meta = metadataByID[id] else { return }
        appendMarker(.init(kind: .commandExecuted, blockID: id, col: col), to: buffer.lines[row])
        meta.phase = .running
        meta.startTime = now
        meta.commandText = extractCommandTextSnapshot(
            forBlock: id, executedRow: row, executedCol: col, in: buffer, characterProvider: characterProvider
        )
        metadataByID[id] = meta
        invalidateCache()
    }

    mutating func recordCommandFinished(in buffer: Buffer, row: Int, col: Int, exitCode: Int?, now: Date = Date()) {
        guard row >= 0, row < buffer.lines.count else { return }
        guard let id = activeBlockID, var meta = metadataByID[id], meta.phase != .finished else { return }
        appendMarker(.init(kind: .commandFinished(exitCode: exitCode), blockID: id, col: col), to: buffer.lines[row])
        meta.phase = .finished
        meta.exitCode = exitCode
        meta.endTime = now
        metadataByID[id] = meta
        invalidateCache()
    }

    // MARK: - Block Reconstruction

    mutating func blocks(in buffer: Buffer, characterProvider: ((CharData) -> Character)?) -> [SemanticCommandBlock] {
        let totalLines = buffer.lines.count
        guard totalLines > 0, !metadataByID.isEmpty else { return [] }

        let cursorAbsY = min(max(0, buffer.yBase + buffer.y), totalLines - 1)
        let cursorX = max(0, buffer.x)
        let hasLiveBlock = activeBlockID.flatMap { metadataByID[$0] }.map { $0.phase != .finished } ?? false
        let key = CacheKey(
            revision: revision,
            linesTop: buffer.linesTop,
            linesCount: totalLines,
            cursorAbsY: hasLiveBlock ? cursorAbsY : -1,
            cursorX: hasLiveBlock ? cursorX : -1
        )
        if key == cachedKey {
            return cachedBlocks
        }

        struct RawAnchors {
            var prompt: (row: Int, col: Int)?
            var commandStart: (row: Int, col: Int)?
            var executed: (row: Int, col: Int)?
            var finished: (row: Int, col: Int, exitCode: Int?)?
        }

        var orderedIDs: [UInt64] = []
        var anchorsByID: [UInt64: RawAnchors] = [:]

        for row in 0..<totalLines {
            guard let markers = buffer.lines[row].semanticMarkers, !markers.isEmpty else { continue }
            for marker in markers {
                if anchorsByID[marker.blockID] == nil {
                    orderedIDs.append(marker.blockID)
                    anchorsByID[marker.blockID] = RawAnchors()
                }
                switch marker.kind {
                case .promptStart:
                    if anchorsByID[marker.blockID]?.prompt == nil {
                        anchorsByID[marker.blockID]?.prompt = (row, marker.col)
                    }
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

        for (idx, id) in orderedIDs.enumerated() {
            guard let raw = anchorsByID[id] else { continue }
            let meta = metadataByID[id]
            let phase = meta?.phase ?? (raw.finished != nil ? .finished : (raw.executed != nil ? .running : (raw.commandStart != nil ? .commandInput : .prompt)))

            let pStartRow = raw.prompt?.row ?? 0
            let pStartCol = raw.prompt?.col ?? 0
            let pEndRow: Int = {
                if let b = raw.commandStart {
                    return max(pStartRow, (b.col == 0 && b.row > pStartRow) ? (b.row - 1) : b.row)
                }
                if let c = raw.executed {
                    return max(pStartRow, (c.col == 0 && c.row > pStartRow) ? (c.row - 1) : c.row)
                }
                return pStartRow
            }()
            let promptRange = pStartRow...min(totalLines - 1, max(pStartRow, pEndRow))

            var commandRange: ClosedRange<Int>?
            if let b = raw.commandStart {
                let bRow = max(0, min(b.row, totalLines - 1))
                if let c = raw.executed {
                    let cmdEnd = (c.row > bRow && c.col == 0 && !buffer.lines[c.row].isWrapped) ? (c.row - 1) : c.row
                    commandRange = bRow...min(totalLines - 1, max(bRow, cmdEnd))
                } else if phase == .commandInput && id == activeBlockID {
                    commandRange = bRow...min(totalLines - 1, max(bRow, cursorAbsY))
                } else {
                    commandRange = bRow...bRow
                }
            }

            var outputRange: ClosedRange<Int>?
            var outStartCol: Int?
            var outEndCol: Int?
            if let c = raw.executed {
                var outStartRow = c.row
                var startCol = c.col
                if let b = raw.commandStart, c.row >= b.row, c.col > 0 {
                    if buffer.lines[c.row].getTrimmedLength() <= c.col && c.row + 1 < totalLines {
                        outStartRow = c.row + 1
                        startCol = 0
                    }
                }
                if let d = raw.finished {
                    if d.row > outStartRow {
                        if d.col == 0 {
                            let endRow = d.row - 1
                            if endRow >= outStartRow {
                                outputRange = outStartRow...min(totalLines - 1, endRow)
                                outStartCol = startCol
                            }
                        } else {
                            outputRange = outStartRow...min(totalLines - 1, d.row)
                            outStartCol = startCol
                            outEndCol = d.col
                        }
                    } else if d.row == outStartRow && d.col > startCol {
                        outputRange = outStartRow...outStartRow
                        outStartCol = startCol
                        outEndCol = d.col
                    }
                } else if phase == .running {
                    let ceilingRow: Int
                    if idx + 1 < orderedIDs.count, let nextPrompt = anchorsByID[orderedIDs[idx + 1]]?.prompt {
                        ceilingRow = max(outStartRow, nextPrompt.row - 1)
                    } else {
                        ceilingRow = cursorAbsY
                    }
                    if ceilingRow > outStartRow {
                        let endRow = (ceilingRow == cursorAbsY && cursorX == 0 && buffer.lines[ceilingRow].getTrimmedLength() == 0)
                            ? (ceilingRow - 1)
                            : ceilingRow
                        if endRow >= outStartRow {
                            outputRange = outStartRow...min(totalLines - 1, endRow)
                            outStartCol = startCol
                        }
                    } else if ceilingRow == outStartRow {
                        if buffer.lines[outStartRow].getTrimmedLength() > startCol || cursorX > startCol {
                            outputRange = outStartRow...outStartRow
                            outStartCol = startCol
                        }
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
                id: id,
                phase: phase,
                promptRowRange: promptRange,
                promptStartCol: pStartCol,
                commandRowRange: commandRange,
                commandStartCol: raw.commandStart?.col,
                outputRowRange: outputRange,
                commandText: cmdText,
                exitCode: meta?.exitCode ?? raw.finished?.exitCode,
                startTime: meta?.startTime,
                endTime: meta?.endTime,
                outputStartCol: outStartCol,
                outputEndColExclusive: outEndCol
            ))
        }

        cachedKey = key
        cachedBlocks = result
        return result
    }

    // MARK: - Reflow Remapping & Helpers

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
                for marker in markers {
                    collected.append((prefixCells + max(0, marker.col), marker))
                }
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
        if line.semanticMarkers != nil {
            line.semanticMarkers?.append(marker)
        } else {
            line.semanticMarkers = [marker]
        }
    }

    private func removeMarkers(ofKind kind: BufferLineSemanticMarker.Kind, forBlock blockID: UInt64, in buffer: Buffer, upToRow: Int) {
        let low = max(0, upToRow - 16)
        let high = min(buffer.lines.count - 1, upToRow)
        guard low <= high else { return }
        for r in low...high {
            buffer.lines[r].semanticMarkers?.removeAll { $0.blockID == blockID && $0.kind == kind }
            if buffer.lines[r].semanticMarkers?.isEmpty == true {
                buffer.lines[r].semanticMarkers = nil
            }
        }
    }

    private mutating func pruneMetadataIfNeeded(in buffer: Buffer) {
        let cap = max(256, buffer.lines.maxLength)
        guard metadataByID.count > cap else { return }
        var referenced = Set<UInt64>()
        for r in 0..<buffer.lines.count {
            if let markers = buffer.lines[r].semanticMarkers {
                for m in markers { referenced.insert(m.blockID) }
            }
        }
        if let activeBlockID { referenced.insert(activeBlockID) }
        metadataByID = metadataByID.filter { referenced.contains($0.key) }
    }

    private func extractCommandTextSnapshot(
        forBlock blockID: UInt64,
        executedRow: Int,
        executedCol: Int,
        in buffer: Buffer,
        characterProvider: ((CharData) -> Character)?
    ) -> String? {
        let searchStart = max(0, executedRow - 64)
        var cmdStart: (row: Int, col: Int)?
        for r in stride(from: executedRow, through: searchStart, by: -1) {
            if let markers = buffer.lines[r].semanticMarkers,
               let b = markers.last(where: { $0.blockID == blockID && $0.kind == .commandStart }) {
                cmdStart = (r, b.col)
                break
            }
        }
        guard let b = cmdStart else { return nil }
        let endRow: Int
        let endCol: Int?
        if executedRow > b.row && executedCol == 0 && !buffer.lines[executedRow].isWrapped {
            endRow = executedRow - 1
            endCol = nil
        } else {
            endRow = executedRow
            endCol = executedCol > 0 ? executedCol : nil
        }
        guard endRow >= b.row else { return "" }
        return Self.readSpanText(
            in: buffer, startRow: b.row, startCol: b.col, endRow: endRow,
            endColExclusive: endCol, characterProvider: characterProvider
        )?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func readSpanText(
        in buffer: Buffer,
        startRow: Int,
        startCol: Int,
        endRow: Int,
        endColExclusive: Int?,
        characterProvider: ((CharData) -> Character)?
    ) -> String? {
        let total = buffer.lines.count
        guard total > 0 else { return nil }
        let sRow = max(0, min(startRow, total - 1))
        let eRow = max(sRow, min(endRow, total - 1))
        var out = ""
        for r in sRow...eRow {
            let line = buffer.lines[r]
            if r > sRow && !line.isWrapped { out.append("\n") }
            let rowStart = (r == sRow) ? max(0, startCol) : 0
            let rowEnd = (r == eRow && endColExclusive != nil) ? max(rowStart, min(endColExclusive!, line.count)) : -1
            let nextIsWrapped = (r < eRow) && buffer.lines[r + 1].isWrapped
            let chunk = line.translateToString(
                trimRight: !nextIsWrapped && (r != eRow || endColExclusive == nil),
                startCol: rowStart,
                endCol: rowEnd,
                skipNullCellsFollowingWide: true,
                characterProvider: characterProvider
            )
            out.append(chunk)
        }
        return out
    }
}
