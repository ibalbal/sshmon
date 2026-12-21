import Foundation
import SwiftTerm

/// Pure `readContent`-based text extraction, word/line selection, and paste encoding.
/// Buffer search, navigation, and positioning live in `TerminalSessionSearch.swift`.
enum TerminalSessionTextAndSearch {
    private struct CellSpan {
        let startCol: Int
        let endCol: Int
        let char: Character
    }

    private static let openingBrackets: [Character: Character] = [
        "(": ")", "[": "]", "{": "}", "<": ">",
    ]
    private static let closingBrackets: [Character: Character] = [
        ")": "(", "]": "[", "}": "{", ">": "<",
    ]
    private static let pasteBreakoutTokens: [String] = [
        "\u{001B}[200~",
        "\u{001B}[201~",
        "\u{009B}200~",
        "\u{009B}201~",
    ]

    // MARK: - Buffer Row Indexing

    /// Counts buffer-local rows (`0 ..< count`) without touching `buffer.lines` directly.
    static func lineCount(in terminal: Terminal) -> Int {
        let linesTop = terminal.buffer.linesTop
        var count = max(0, terminal.buffer.yBase + terminal.rows)
        while terminal.getScrollInvariantLine(row: linesTop + count) != nil {
            count += 1
        }
        return count
    }

    /// Fetches a buffer-local row (`0 ..< lineCount`) via history-invariant indexing (`linesTop + localRow`).
    static func bufferLine(in terminal: Terminal, localRow: Int) -> BufferLine? {
        guard localRow >= 0 else { return nil }
        return terminal.getScrollInvariantLine(row: terminal.buffer.linesTop + localRow)
    }

    // MARK: - Word & Line Selection

    static func computedRequest(
        terminal: Terminal, kind: TerminalSessionSelectionComputeKind
    ) -> TerminalAnchoredSelectionRequest? {
        let range: TerminalSelectionRange
        switch kind {
        case .word(let row, let col):
            guard let word = computeWordSelection(terminal: terminal, row: row, col: col) else { return nil }
            range = word
        case .line(let row):
            range = .init(startRow: row, startCol: 0, endRow: row, endCol: terminal.cols)
        }
        guard let row = terminal.sessionRow(at: range.startRow) else { return nil }
        // Both computations are single-row. Pin the oldest retained row as the
        // additional anchor so even a trim above the target invalidates the result.
        // Omit remapping hints: a reflow must reject this computation under the same lock.
        return TerminalAnchoredSelectionRequest(
            bufferGeneration: row.bufferGeneration, historyTrimBaseline: row.historyTrimBaseline,
            startHistoryRow: row.historyRow, startCol: range.startCol,
            endHistoryRow: row.historyRow, endCol: range.endCol,
            startReflowGeneration: row.reflowGeneration, anchorHistoryRow: row.historyTrimBaseline
        )
    }

    private static func computeWordSelection(terminal: Terminal, row: Int, col: Int) -> TerminalSelectionRange? {
        let totalRows = lineCount(in: terminal)
        guard totalRows > 0, row >= 0, row < totalRows,
              let line = bufferLine(in: terminal, localRow: row),
              line.count > 0 else {
            return nil
        }

        let spans = buildCellSpans(line: line, terminal: terminal)
        guard !spans.isEmpty else { return nil }

        let clampedCol = max(0, min(line.count - 1, col))
        let targetIdx = spans.firstIndex { clampedCol >= $0.startCol && clampedCol < $0.endCol }
            ?? (spans.count - 1)
        let targetChar = spans[targetIdx].char

        if let closing = openingBrackets[targetChar],
           let matchIdx = findMatchingForward(spans: spans, from: targetIdx, open: targetChar, close: closing) {
            return TerminalSelectionRange(
                startRow: row,
                startCol: spans[targetIdx].startCol,
                endRow: row,
                endCol: spans[matchIdx].endCol
            )
        }

        if let opening = closingBrackets[targetChar],
           let matchIdx = findMatchingBackward(spans: spans, from: targetIdx, open: opening, close: targetChar) {
            return TerminalSelectionRange(
                startRow: row,
                startCol: spans[matchIdx].startCol,
                endRow: row,
                endCol: spans[targetIdx].endCol
            )
        }

        if isWordCharacter(targetChar) {
            var left = targetIdx
            while left > 0 && isWordCharacter(spans[left - 1].char) {
                left -= 1
            }
            var right = targetIdx
            while right + 1 < spans.count && isWordCharacter(spans[right + 1].char) {
                right += 1
            }
            return TerminalSelectionRange(
                startRow: row,
                startCol: spans[left].startCol,
                endRow: row,
                endCol: spans[right].endCol
            )
        }

        if targetChar.isWhitespace {
            var left = targetIdx
            while left > 0 && spans[left - 1].char.isWhitespace {
                left -= 1
            }
            var right = targetIdx
            while right + 1 < spans.count && spans[right + 1].char.isWhitespace {
                right += 1
            }
            return TerminalSelectionRange(
                startRow: row,
                startCol: spans[left].startCol,
                endRow: row,
                endCol: spans[right].endCol
            )
        }

        return TerminalSelectionRange(
            startRow: row,
            startCol: spans[targetIdx].startCol,
            endRow: row,
            endCol: spans[targetIdx].endCol
        )
    }

    private static func buildCellSpans(line: BufferLine, terminal: Terminal) -> [CellSpan] {
        var spans: [CellSpan] = []
        spans.reserveCapacity(line.count)
        var col = 0
        while col < line.count {
            let cell = line[col]
            let ch = TerminalSessionScreenReader.cellCharacter(cell, in: terminal)
            let isWide = cell.width == 2 && col + 1 < line.count
            let width = isWide ? 2 : 1
            spans.append(CellSpan(startCol: col, endCol: col + width, char: ch))
            col += width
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

    // MARK: - Input Classification & Paste Encoding

    static func classifyUserInput(_ data: Data) -> TerminalInputKind {
        if data.contains(0x03) { return .interrupt }
        if data.contains(0x04) { return .eof }
        if data.contains(0x0D) || data.contains(0x0A) { return .enter }
        return .typing
    }

    static func encodePastePayload(
        _ raw: String,
        bracketedPasteMode: Bool
    ) -> (data: Data, inputKind: TerminalInputKind)? {
        guard !raw.isEmpty else { return nil }
        var work = raw
        if raw.utf8.contains(0x7E) {
            // Keep the prefix marker-free. Each '~' can finish a marker across
            // any number of removed inner markers, without rescanning the prefix.
            var clean: [UInt8] = []
            clean.reserveCapacity(raw.utf8.count)
            for byte in raw.utf8 {
                clean.append(byte)
                guard byte == 0x7E else { continue }
                for token in pasteBreakoutTokens {
                    let length = token.utf8.count
                    if clean.suffix(length).elementsEqual(token.utf8) {
                        clean.removeLast(length)
                        break
                    }
                }
            }
            work = String(decoding: clean, as: UTF8.self)
        }
        let normalized = work
            .replacingOccurrences(of: "\r\n", with: "\r")
            .replacingOccurrences(of: "\n", with: "\r")
        guard !normalized.isEmpty else { return nil }

        var bytes: [UInt8] = []
        bytes.reserveCapacity(normalized.utf8.count + (bracketedPasteMode ? 12 : 0))
        if bracketedPasteMode {
            bytes.append(contentsOf: EscapeSequences.bracketedPasteStart)
        }
        bytes.append(contentsOf: normalized.utf8)
        if bracketedPasteMode {
            bytes.append(contentsOf: EscapeSequences.bracketedPasteEnd)
        }
        let kind: TerminalInputKind = (!bracketedPasteMode && normalized.contains("\r")) ? .enter : .typing
        return (Data(bytes), kind)
    }
}

extension TerminalSessionParserDriver {
    func computeSelection(
        kind: TerminalSessionSelectionComputeKind,
        completion: @escaping @Sendable (TerminalAnchoredSelectionRequest?) -> Void
    ) {
        parserQueue.async { [stateGuard] in
            completion(stateGuard.readContent { TerminalSessionTextAndSearch.computedRequest(terminal: $0, kind: kind) })
        }
    }

    func selectedText() async -> String? {
        await withCheckedContinuation { cont in
            parserQueue.async { [stateGuard] in
                guard let selection = stateGuard.selectionSnapshot() else { cont.resume(returning: nil); return }
                let text = stateGuard.readContent { terminal -> String? in
                    guard terminal.sessionRow(at: selection.startRow) != nil,
                          terminal.sessionRow(at: selection.endRow) != nil else { return nil }
                    return terminal.logicalText(in: selection)
                }
                cont.resume(returning: text)
            }
        }
    }

    func screenText(range: TerminalTextRange) async -> String {
        await withCheckedContinuation { cont in
            parserQueue.async { [stateGuard] in
                let text = stateGuard.readContent { $0.logicalText(in: range) }
                cont.resume(returning: text)
            }
        }
    }

    func clearNotice(_ kind: TerminalSessionNoticeKind, expectedGen: UInt64) {
        parserQueue.async { [weak self] in
            guard let self else { return }
            switch kind {
            case .inputNotice: if self.inputNoticeGen == expectedGen { self.state.inputNotice = nil }
            case .restoreGap: if self.restoreGapGen == expectedGen { self.state.restoreGap = false }
            case .shellReplacedNotice: if self.shellReplacedNoticeGen == expectedGen { self.state.shellReplacedNotice = false }
            }
        }
    }
}
