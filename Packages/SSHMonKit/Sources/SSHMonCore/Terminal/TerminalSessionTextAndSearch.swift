import Foundation
import SwiftTerm

/// Pure `readContent`-based text extraction, word/line selection, buffer search, and paste encoding.
/// Uses ONLY `terminal.getScrollInvariantLine(row:)` and `terminal.getCharacter(for:)`; never calls
/// `terminal.getText(start:end:)` or mutating `CircularList` subscripts, and never accesses `yDisp`.
enum TerminalSessionTextAndSearch {
    static let defaultMaxSearchMatches = 10_000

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

    // MARK: - Text Extraction

    static func extractText(terminal: Terminal, range: TerminalTextRange) -> String {
        let totalRows = lineCount(in: terminal)
        let cols = max(0, terminal.cols)
        guard totalRows > 0, cols > 0 else { return "" }

        let p1 = (row: range.startRow, col: range.startCol)
        let p2 = (row: range.endRow, col: range.endCol)
        var (start, end) = p1 <= p2 ? (p1, p2) : (p2, p1)

        if end.row < 0 || start.row >= totalRows {
            return ""
        }
        if start.row < 0 {
            start = (0, 0)
        }
        if end.row >= totalRows {
            end = (totalRows - 1, cols)
        }
        start.col = max(0, min(cols, start.col))
        end.col = max(0, min(cols, end.col))

        if start.row == end.row && start.col >= end.col {
            return ""
        }

        var outputLines: [String] = []
        outputLines.reserveCapacity(end.row - start.row + 1)

        for row in start.row...end.row {
            guard let line = bufferLine(in: terminal, localRow: row) else {
                outputLines.append("")
                continue
            }
            let rowStart = (row == start.row) ? start.col : 0
            let rowEnd = (row == end.row) ? min(end.col, line.count) : line.count
            if rowStart >= rowEnd {
                outputLines.append("")
                continue
            }
            var text = line.translateToString(
                trimRight: true,
                startCol: rowStart,
                endCol: rowEnd,
                skipNullCellsFollowingWide: true
            ) { TerminalSessionScreenReader.cellCharacter($0, in: terminal) }
            if row < end.row || end.col >= line.getTrimmedLength() {
                while text.last == " " {
                    text.removeLast()
                }
            }
            outputLines.append(text)
        }

        while outputLines.count > 1, outputLines.last?.isEmpty == true {
            outputLines.removeLast()
        }
        return outputLines.joined(separator: "\n")
    }

    // MARK: - Word & Line Selection

    static func computeLineSelection(terminal: Terminal, row: Int) -> TerminalSelectionRange? {
        let totalRows = lineCount(in: terminal)
        guard totalRows > 0 else { return nil }
        let clampedRow = max(0, min(totalRows - 1, row))
        let endCol = max(0, bufferLine(in: terminal, localRow: clampedRow)?.count ?? terminal.cols)
        return TerminalSelectionRange(
            startRow: clampedRow,
            startCol: 0,
            endRow: clampedRow,
            endCol: endCol
        )
    }

    static func computeWordSelection(terminal: Terminal, row: Int, col: Int) -> TerminalSelectionRange? {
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

    // MARK: - Search

    static func performSearch(
        terminal: Terminal,
        query: TerminalSearchQuery,
        maxMatches: Int = defaultMaxSearchMatches
    ) -> (matches: [TerminalHighlightRange], truncated: Bool) {
        guard !query.text.isEmpty, maxMatches > 0 else {
            return ([], false)
        }

        let compiledRegex: NSRegularExpression?
        if query.isRegex {
            let options: NSRegularExpression.Options = query.caseSensitive ? [] : [.caseInsensitive]
            do {
                compiledRegex = try NSRegularExpression(pattern: query.text, options: options)
            } catch {
                return ([], false)
            }
        } else {
            compiledRegex = nil
        }

        let totalRows = lineCount(in: terminal)
        let compareOptions: NSString.CompareOptions = query.caseSensitive ? [] : [.caseInsensitive]
        var matches: [TerminalHighlightRange] = []
        var utf16StartCol: [Int] = []
        var utf16EndCol: [Int] = []

        for localRow in 0..<totalRows {
            guard let line = bufferLine(in: terminal, localRow: localRow) else { continue }
            let trimmedLen = min(line.count, line.getTrimmedLength())
            guard trimmedLen > 0 else { continue }

            utf16StartCol.removeAll(keepingCapacity: true)
            utf16EndCol.removeAll(keepingCapacity: true)
            var rowString = ""
            rowString.reserveCapacity(trimmedLen)

            var col = 0
            while col < trimmedLen {
                let cell = line[col]
                let ch = TerminalSessionScreenReader.cellCharacter(cell, in: terminal)
                let width = (cell.width == 2 && col + 1 < line.count) ? 2 : 1
                let colEnd = min(line.count, col + width)
                rowString.append(ch)
                for _ in 0..<ch.utf16.count {
                    utf16StartCol.append(col)
                    utf16EndCol.append(colEnd)
                }
                col += width
            }

            let utf16Len = utf16StartCol.count
            guard utf16Len > 0 else { continue }

            if let regex = compiledRegex {
                var hitLimit = false
                regex.enumerateMatches(
                    in: rowString,
                    options: [],
                    range: NSRange(location: 0, length: utf16Len)
                ) { result, _, stop in
                    guard let match = result, match.range.length > 0 else { return }
                    let lo = match.range.location
                    let hi = lo + match.range.length - 1
                    guard lo >= 0, hi < utf16Len else { return }
                    if matches.count >= maxMatches {
                        hitLimit = true
                        stop.pointee = true
                        return
                    }
                    matches.append(
                        TerminalHighlightRange(
                            startRow: localRow,
                            startCol: utf16StartCol[lo],
                            endRow: localRow,
                            endCol: utf16EndCol[hi]
                        )
                    )
                }
                if hitLimit {
                    return (matches, true)
                }
            } else {
                let nsRow = rowString as NSString
                var cursor = 0
                while cursor < utf16Len {
                    let found = nsRow.range(
                        of: query.text,
                        options: compareOptions,
                        range: NSRange(location: cursor, length: utf16Len - cursor)
                    )
                    guard found.location != NSNotFound, found.length > 0 else { break }
                    let lo = found.location
                    let hi = lo + found.length - 1
                    guard lo >= 0, hi < utf16Len else { break }
                    if matches.count >= maxMatches {
                        return (matches, true)
                    }
                    matches.append(
                        TerminalHighlightRange(
                            startRow: localRow,
                            startCol: utf16StartCol[lo],
                            endRow: localRow,
                            endCol: utf16EndCol[hi]
                        )
                    )
                    cursor = found.location + found.length
                }
            }
        }

        return (matches, false)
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
        for token in pasteBreakoutTokens where work.contains(token) {
            work = work.replacingOccurrences(of: token, with: "")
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
        completion: @escaping @Sendable (TerminalSelectionRange?) -> Void
    ) {
        parserQueue.async { [stateGuard] in
            let range = stateGuard.readContent { terminal in
                switch kind {
                case .word(let row, let col):
                    return TerminalSessionTextAndSearch.computeWordSelection(terminal: terminal, row: row, col: col)
                case .line(let row):
                    return TerminalSessionTextAndSearch.computeLineSelection(terminal: terminal, row: row)
                }
            }
            completion(range)
        }
    }

    func selectedText() async -> String? {
        await withCheckedContinuation { cont in
            parserQueue.async { [stateGuard] in
                guard let selection = stateGuard.selectionSnapshot() else { cont.resume(returning: nil); return }
                let text = stateGuard.readContent { TerminalSessionTextAndSearch.extractText(terminal: $0, range: selection) }
                cont.resume(returning: text)
            }
        }
    }

    func screenText(range: TerminalTextRange) async -> String {
        await withCheckedContinuation { cont in
            parserQueue.async { [stateGuard] in
                let text = stateGuard.readContent { TerminalSessionTextAndSearch.extractText(terminal: $0, range: range) }
                cont.resume(returning: text)
            }
        }
    }

    func recordSearchGeneration(_ generation: UInt64) { searchGenLock.withLock { $0 = generation } }

    func search(_ query: TerminalSearchQuery?, generation: UInt64) async -> TerminalSearchSummary {
        await withCheckedContinuation { cont in
            parserQueue.async { [stateGuard, searchGenLock, scope = checkpointController.scope] in
                guard searchGenLock.withLock({ $0 == generation }) else {
                    cont.resume(returning: TerminalSearchSummary(matchCount: 0, truncated: false))
                    return
                }
                guard let query, !query.text.isEmpty else {
                    if searchGenLock.withLock({ $0 == generation }) { stateGuard.setSearchHighlights([], current: nil) }
                    cont.resume(returning: TerminalSearchSummary(matchCount: 0, truncated: false))
                    return
                }
                let result = stateGuard.readContent { TerminalSessionTextAndSearch.performSearch(terminal: $0, query: query) }
                if scope.isLive && searchGenLock.withLock({ $0 == generation }) {
                    stateGuard.setSearchHighlights(result.matches, current: result.matches.first)
                }
                cont.resume(returning: TerminalSearchSummary(matchCount: result.matches.count, truncated: result.truncated))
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
