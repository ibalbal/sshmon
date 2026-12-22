import AppKit
import Foundation
import SSHMonCore
import SwiftTerm

/// Pure stateless snapshot-based word, line, and Shift-click selection calculator.
/// Constructs `TerminalAnchoredSelectionRequest` directly from `TerminalPresentedSnapshot` so
/// `driver.select(request)` commits synchronously before copy-on-select reads `selectedText()`.
enum MacTerminalSnapshotSelection {
    private struct CellSpan {
        let startCol: Int
        let endCol: Int
        let char: Character
    }

    private static let openingBrackets: [Character: Character] = [
        "(": ")", "[": "]", "{": "}", "<": ">"
    ]
    private static let closingBrackets: [Character: Character] = [
        ")": "(", "]": "[", "}": "{", ">": "<"
    ]

    static func hitResult(
        column: Int,
        columnSpan: Int = 1,
        on line: TerminalPresentedLine,
        in snapshot: TerminalPresentedSnapshot
    ) -> TerminalHitTestResult {
        let maxCol = max(0, snapshot.layout.columns - 1)
        let clampedCol = max(0, min(maxCol, column))
        let clampedSpan = max(1, min(snapshot.layout.columns - clampedCol, columnSpan))
        let utf16Offset = line.mapping(forColumn: clampedCol)?.utf16Range.lowerBound ?? line.text.utf16.count
        let rect = line.cellRectPoints(column: clampedCol, columnSpan: clampedSpan, layout: snapshot.layout, clipped: false)
        return TerminalHitTestResult(
            bufferGeneration: snapshot.bufferGeneration,
            historyTrimBaseline: snapshot.historyTrimBaseline,
            absoluteRow: line.absoluteRow,
            historyRow: line.historyRow,
            viewportRow: line.viewportRow,
            column: clampedCol,
            utf16Offset: utf16Offset,
            hyperlink: line.hyperlinks[clampedCol],
            cellRect: rect,
            reflowGeneration: snapshot.reflowGeneration,
            columnSpan: clampedSpan,
            logicalLineID: line.logicalLineID,
            logicalCellOffset: line.logicalCellOffset + clampedCol
        )
    }

    static func lineEndpoints(
        on line: TerminalPresentedLine,
        in snapshot: TerminalPresentedSnapshot
    ) -> (start: TerminalHitTestResult, end: TerminalHitTestResult) {
        let lastCol = max(0, snapshot.layout.columns - 1)
        let start = hitResult(column: 0, columnSpan: 1, on: line, in: snapshot)
        let end = hitResult(column: lastCol, columnSpan: 1, on: line, in: snapshot)
        return (start, end)
    }

    static func wordEndpoints(
        atColumn column: Int,
        on line: TerminalPresentedLine,
        in snapshot: TerminalPresentedSnapshot
    ) -> (start: TerminalHitTestResult, end: TerminalHitTestResult)? {
        let totalCols = max(1, snapshot.layout.columns)
        let spans = buildCellSpans(for: line, columns: totalCols)
        guard !spans.isEmpty else { return nil }

        let clampedCol = max(0, min(totalCols - 1, column))
        let targetIdx = spans.firstIndex { clampedCol >= $0.startCol && clampedCol < $0.endCol }
            ?? (spans.count - 1)
        let targetChar = spans[targetIdx].char

        let leftIdx: Int
        let rightIdx: Int
        if let closing = openingBrackets[targetChar],
           let matchIdx = findMatchingForward(spans: spans, from: targetIdx, open: targetChar, close: closing) {
            leftIdx = targetIdx
            rightIdx = matchIdx
        } else if let opening = closingBrackets[targetChar],
                  let matchIdx = findMatchingBackward(spans: spans, from: targetIdx, open: opening, close: targetChar) {
            leftIdx = matchIdx
            rightIdx = targetIdx
        } else if isWordCharacter(targetChar) {
            var left = targetIdx
            while left > 0 && isWordCharacter(spans[left - 1].char) { left -= 1 }
            var right = targetIdx
            while right + 1 < spans.count && isWordCharacter(spans[right + 1].char) { right += 1 }
            leftIdx = left
            rightIdx = right
        } else if targetChar.isWhitespace {
            var left = targetIdx
            while left > 0 && spans[left - 1].char.isWhitespace { left -= 1 }
            var right = targetIdx
            while right + 1 < spans.count && spans[right + 1].char.isWhitespace { right += 1 }
            leftIdx = left
            rightIdx = right
        } else {
            leftIdx = targetIdx
            rightIdx = targetIdx
        }

        let startSpan = spans[leftIdx]
        let endSpan = spans[rightIdx]
        let startHit = hitResult(
            column: startSpan.startCol,
            columnSpan: startSpan.endCol - startSpan.startCol,
            on: line,
            in: snapshot
        )
        let endHit = hitResult(
            column: endSpan.startCol,
            columnSpan: endSpan.endCol - endSpan.startCol,
            on: line,
            in: snapshot
        )
        return (startHit, endHit)
    }

    private static func buildCellSpans(for line: TerminalPresentedLine, columns: Int) -> [CellSpan] {
        var spans: [CellSpan] = []
        spans.reserveCapacity(columns)
        let utf16 = line.text.utf16
        var cursorCol = 0

        for entry in line.cellMappings where !entry.isPlaceholder {
            guard entry.column >= cursorCol, entry.column < columns else { continue }
            while cursorCol < entry.column {
                spans.append(CellSpan(startCol: cursorCol, endCol: cursorCol + 1, char: " "))
                cursorCol += 1
            }
            let lower = min(entry.utf16Range.lowerBound, utf16.count)
            let upper = min(max(lower, entry.utf16Range.upperBound), utf16.count)
            let startIdx = utf16.index(utf16.startIndex, offsetBy: lower)
            let endIdx = utf16.index(utf16.startIndex, offsetBy: upper)
            let slice = String(line.text[startIdx..<endIdx])
            let ch = slice.first ?? " "
            let endCol = min(columns, entry.column + max(1, entry.columnSpan))
            spans.append(CellSpan(startCol: entry.column, endCol: endCol, char: ch))
            cursorCol = endCol
        }

        while cursorCol < columns {
            spans.append(CellSpan(startCol: cursorCol, endCol: cursorCol + 1, char: " "))
            cursorCol += 1
        }
        return spans
    }

    private static func isWordCharacter(_ ch: Character) -> Bool {
        ch.isLetter || ch.isNumber || ch == "_" || ch == "-" || ch == "."
    }

    private static func findMatchingForward(
        spans: [CellSpan],
        from start: Int,
        open: Character,
        close: Character
    ) -> Int? {
        var depth = 0
        for idx in start..<spans.count {
            let ch = spans[idx].char
            if ch == open {
                depth += 1
            } else if ch == close {
                depth -= 1
                if depth == 0 { return idx }
            }
        }
        return nil
    }

    private static func findMatchingBackward(
        spans: [CellSpan],
        from start: Int,
        open: Character,
        close: Character
    ) -> Int? {
        var depth = 0
        for idx in stride(from: start, through: 0, by: -1) {
            let ch = spans[idx].char
            if ch == close {
                depth += 1
            } else if ch == open {
                depth -= 1
                if depth == 0 { return idx }
            }
        }
        return nil
    }
}

extension SSHShellView {
    // MARK: - Synchronous Anchored Selection, Shift-Click Extension & Safe Auto-Copy

    func clearLocalSelectionAnchors() {
        selectionCopyGeneration &+= 1
        activeSelectionAnchorHit = nil
        activeSelectionExtentHit = nil
        activeSelectionBindingGeneration = 0
        activeSelectionSceneRevision = 0
    }

    func recordAppliedSelection(
        anchor: TerminalHitTestResult,
        extent: TerminalHitTestResult,
        in snapshot: TerminalPresentedSnapshot
    ) {
        activeSelectionAnchorHit = anchor
        activeSelectionExtentHit = extent
        activeSelectionBindingGeneration = snapshot.bindingGeneration
        activeSelectionSceneRevision = snapshot.sceneRevision
    }

    @discardableResult
    func applySnapshotWordSelection(
        atAbsoluteRow absoluteRow: Int,
        column: Int,
        line: TerminalPresentedLine,
        in snapshot: TerminalPresentedSnapshot
    ) -> Bool {
        _ = absoluteRow
        guard let driver,
              let endpoints = MacTerminalSnapshotSelection.wordEndpoints(atColumn: column, on: line, in: snapshot) else {
            dragAnchorHit = nil
            dragAnchorBindingGeneration = 0
            isSelectionDragging = false
            selectNone()
            return false
        }
        let request = snapshot.makeAnchoredSelectionRequest(from: endpoints.start, to: endpoints.end)
        let outcome = driver.select(request)
        guard case .applied = outcome else {
            dragAnchorHit = nil
            dragAnchorBindingGeneration = 0
            isSelectionDragging = false
            selectNone()
            return false
        }
        dragAnchorHit = nil
        dragAnchorBindingGeneration = 0
        isSelectionDragging = false
        recordAppliedSelection(anchor: endpoints.start, extent: endpoints.end, in: snapshot)
        selectionDidChange?(true)
        autoCopySelectionIfEnabled()
        return true
    }

    @discardableResult
    func applySnapshotLineSelection(
        line: TerminalPresentedLine,
        in snapshot: TerminalPresentedSnapshot
    ) -> Bool {
        guard let driver else {
            selectNone()
            return false
        }
        let endpoints = MacTerminalSnapshotSelection.lineEndpoints(on: line, in: snapshot)
        let request = snapshot.makeAnchoredSelectionRequest(from: endpoints.start, to: endpoints.end)
        let outcome = driver.select(request)
        guard case .applied = outcome else {
            dragAnchorHit = nil
            dragAnchorBindingGeneration = 0
            isSelectionDragging = false
            selectNone()
            return false
        }
        dragAnchorHit = nil
        dragAnchorBindingGeneration = 0
        isSelectionDragging = false
        recordAppliedSelection(anchor: endpoints.start, extent: endpoints.end, in: snapshot)
        selectionDidChange?(true)
        autoCopySelectionIfEnabled()
        return true
    }

    enum ShiftSelectionExtendOutcome {
        case applied
        case noExistingSelection
        case rejected
    }

    func applyShiftExtendedSelection(
        to hit: TerminalHitTestResult,
        in snapshot: TerminalPresentedSnapshot
    ) -> ShiftSelectionExtendOutcome {
        guard let driver, let existing = resolveExistingSelectionEndpoints(in: snapshot) else {
            return .noExistingSelection
        }
        let startPos = (existing.anchor.historyRow, existing.anchor.column)
        let endPos = (existing.extent.historyRow, existing.extent.column)
        let newPos = (hit.historyRow, hit.column)

        // Match HEAD `SelectionService.shiftExtend`: swap anchor to prior extent when clicking past start.
        let effectiveAnchor: TerminalHitTestResult
        if startPos < endPos && newPos < startPos {
            effectiveAnchor = existing.extent
        } else if startPos > endPos && newPos > startPos {
            effectiveAnchor = existing.extent
        } else {
            effectiveAnchor = existing.anchor
        }

        let request = snapshot.makeAnchoredSelectionRequest(from: effectiveAnchor, to: hit)
        let outcome = driver.select(request)
        guard case .applied = outcome else {
            dragAnchorHit = nil
            dragAnchorBindingGeneration = 0
            isSelectionDragging = false
            selectNone()
            return .rejected
        }
        dragAnchorHit = effectiveAnchor
        dragAnchorBindingGeneration = snapshot.bindingGeneration
        isSelectionDragging = false
        recordAppliedSelection(anchor: effectiveAnchor, extent: hit, in: snapshot)
        selectionDidChange?(true)
        autoCopySelectionIfEnabled()
        return .applied
    }

    func resolveExistingSelectionEndpoints(
        in snapshot: TerminalPresentedSnapshot
    ) -> (anchor: TerminalHitTestResult, extent: TerminalHitTestResult)? {
        if let anchor = activeSelectionAnchorHit,
           let extent = activeSelectionExtentHit,
           activeSelectionBindingGeneration == snapshot.bindingGeneration,
           (snapshot.selection != nil || activeSelectionSceneRevision == snapshot.sceneRevision) {
            return (anchor, extent)
        }
        guard let sel = snapshot.selection,
              let startLine = snapshot.line(forAbsoluteRow: sel.startRow),
              let endLine = snapshot.line(forAbsoluteRow: sel.endRow) else {
            return nil
        }
        let endCol = max(0, sel.endCol - 1)
        let startMapping = startLine.mapping(forColumn: sel.startCol)
        let endMapping = endLine.mapping(forColumn: endCol)
        let startHit = MacTerminalSnapshotSelection.hitResult(
            column: startMapping?.column ?? sel.startCol,
            columnSpan: startMapping?.columnSpan ?? 1,
            on: startLine,
            in: snapshot
        )
        let endHit = MacTerminalSnapshotSelection.hitResult(
            column: endMapping?.column ?? endCol,
            columnSpan: endMapping?.columnSpan ?? 1,
            on: endLine,
            in: snapshot
        )
        return (startHit, endHit)
    }

    func autoCopySelectionIfEnabled() {
        guard copyOnSelectEnabled else { return }
        selectionCopyGeneration &+= 1
        let expectedGeneration = selectionCopyGeneration
        Task { @MainActor [weak self] in
            guard let self, self.selectionCopyGeneration == expectedGeneration else { return }
            _ = await self.copySelectionToClipboard(ifGenerationMatches: expectedGeneration)
        }
    }
}
