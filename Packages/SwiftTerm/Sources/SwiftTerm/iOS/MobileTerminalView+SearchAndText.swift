#if os(iOS) || os(visionOS)
import UIKit
import CoreGraphics

// MARK: - Selection Text Extraction, Snapshot Export & Multi-Match Search

extension MobileTerminalView {
    public func copySelectionOrScreen() -> String {
        let text = selectedText() ?? visibleScreenText()
        if !text.isEmpty {
            UIPasteboard.general.string = text
        }
        return text
    }

    public func selectedText() -> String? {
        guard let range = orderedSelection() else { return nil }
        let disp = terminal.displayBuffer
        var linesOut: [String] = []
        for bRow in range.start.bufferRow...range.end.bufferRow {
            guard bRow >= 0, bRow < disp.lines.count else { continue }
            let bufLine = disp.lines[bRow]
            let cStart = (bRow == range.start.bufferRow) ? max(0, range.start.col) : 0
            let cEnd = (bRow == range.end.bufferRow) ? min(terminal.cols - 1, range.end.col) : (terminal.cols - 1)
            guard cStart <= cEnd else { continue }
            linesOut.append(extractLineText(bufLine, colStart: cStart, colEnd: cEnd))
        }
        let joined = linesOut.joined(separator: "\n").trimmingCharacters(in: .newlines)
        return joined.isEmpty ? nil : joined
    }

    public func visibleScreenText() -> String {
        let disp = terminal.displayBuffer
        var out: [String] = []
        for row in 0..<terminal.rows {
            let bRow = disp.yDisp + row
            guard bRow >= 0, bRow < disp.lines.count else { continue }
            out.append(extractLineText(disp.lines[bRow], colStart: 0, colEnd: terminal.cols - 1))
        }
        while let last = out.last, last.isEmpty { out.removeLast() }
        return out.joined(separator: "\n")
    }

    /// Exports recent scrollback + visible screen lines for the 1-tap Freeze / Text Snapshot Copy Sheet.
    public func scrollbackSnapshotText(maxLines: Int = 400) -> String {
        let disp = terminal.displayBuffer
        let total = min(disp.lines.count, disp.yBase + terminal.rows)
        guard total > 0 else { return "" }
        let startRow = max(0, total - max(1, maxLines))
        var out: [String] = []
        out.reserveCapacity(total - startRow)
        for bRow in startRow..<total {
            out.append(extractLineText(disp.lines[bRow], colStart: 0, colEnd: terminal.cols - 1))
        }
        while let last = out.last, last.isEmpty { out.removeLast() }
        while let first = out.first, first.isEmpty { out.removeFirst() }
        return out.joined(separator: "\n")
    }

    private func extractLineText(_ bufLine: BufferLine, colStart: Int, colEnd: Int) -> String {
        var s = ""
        var col = max(0, colStart)
        let limit = min(terminal.cols - 1, colEnd)
        while col <= limit {
            let cd = bufLine[col]
            if cd.width == 0 { col += 1; continue }
            let ch = terminal.getCharacter(for: cd)
            s.append(ch == "\0" ? " " : ch)
            col += max(1, Int(cd.width))
        }
        return s.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
    }

    public func clearSelection() {
        if selectionAnchor != nil || selectionFocus != nil {
            selectionAnchor = nil
            selectionFocus = nil
            layoutSelectionHandles()
            dismissEditMenu()
            setNeedsDisplay()
        }
    }

    func orderedSelection() -> (start: GridPoint, end: GridPoint)? {
        guard let a = selectionAnchor, let b = selectionFocus else { return nil }
        if a.bufferRow < b.bufferRow || (a.bufferRow == b.bufferRow && a.col <= b.col) {
            return (a, b)
        }
        return (b, a)
    }

    func wordBounds(at gp: GridPoint) -> (Int, Int) {
        let disp = terminal.displayBuffer
        guard gp.bufferRow >= 0, gp.bufferRow < disp.lines.count else {
            return (gp.col, gp.col)
        }
        let line = disp.lines[gp.bufferRow]
        let delimiters: Set<Character> = [" ", "\t", "\"", "'", "(", ")", "[", "]", "{", "}", "<", ">", ",", ";"]
        func isTokenChar(_ col: Int) -> Bool {
            guard col >= 0, col < terminal.cols else { return false }
            let ch = terminal.getCharacter(for: line[col])
            return ch != "\0" && !ch.isWhitespace && !delimiters.contains(ch)
        }
        guard isTokenChar(gp.col) else { return (gp.col, gp.col) }
        var left = gp.col
        var right = gp.col
        while left > 0 && isTokenChar(left - 1) { left -= 1 }
        while right + 1 < terminal.cols && isTokenChar(right + 1) { right += 1 }
        return (left, right)
    }

    // MARK: - Scrollback Multi-Match Search

    @discardableResult
    public func updateSearch(query: String, caseSensitive: Bool = false, regex: Bool = false) -> (current: Int, total: Int) {
        activeSearchQuery = query
        guard !query.isEmpty else {
            clearSearch()
            return (0, 0)
        }
        searchService.invalidate()
        let opts = SearchOptions(caseSensitive: caseSensitive, regex: regex, wholeWord: false)
        let rawMatches = searchService.findAll(term: query, options: opts, limit: 1_000)
        searchMatches = rawMatches.map { SearchMatch(bufferRow: $0.row, col: $0.col, length: max(1, $0.size)) }
        if searchMatches.isEmpty {
            activeSearchMatchIndex = nil
            setNeedsDisplay()
            return (0, 0)
        }
        let lastIdx = searchMatches.count - 1
        activeSearchMatchIndex = lastIdx
        revealSearchMatch(at: lastIdx)
        setNeedsDisplay()
        return (lastIdx + 1, searchMatches.count)
    }

    func refreshSearchMatches(keepCurrentIndex: Bool) {
        guard !activeSearchQuery.isEmpty else { return }
        let prevIdx = activeSearchMatchIndex
        searchService.invalidate()
        let rawMatches = searchService.findAll(term: activeSearchQuery, options: SearchOptions(), limit: 1_000)
        searchMatches = rawMatches.map { SearchMatch(bufferRow: $0.row, col: $0.col, length: max(1, $0.size)) }
        if searchMatches.isEmpty {
            activeSearchMatchIndex = nil
        } else if keepCurrentIndex, let prevIdx {
            activeSearchMatchIndex = min(prevIdx, searchMatches.count - 1)
        } else {
            activeSearchMatchIndex = searchMatches.count - 1
        }
    }

    @discardableResult
    public func findNextSearchMatch() -> (current: Int, total: Int) {
        guard !searchMatches.isEmpty else { return (0, 0) }
        let next = ((activeSearchMatchIndex ?? -1) + 1) % searchMatches.count
        activeSearchMatchIndex = next
        revealSearchMatch(at: next)
        setNeedsDisplay()
        return (next + 1, searchMatches.count)
    }

    @discardableResult
    public func findPreviousSearchMatch() -> (current: Int, total: Int) {
        guard !searchMatches.isEmpty else { return (0, 0) }
        let cur = activeSearchMatchIndex ?? 0
        let prev = (cur - 1 + searchMatches.count) % searchMatches.count
        activeSearchMatchIndex = prev
        revealSearchMatch(at: prev)
        setNeedsDisplay()
        return (prev + 1, searchMatches.count)
    }

    public func clearSearch() {
        activeSearchQuery = ""
        searchMatches.removeAll()
        activeSearchMatchIndex = nil
        searchService.reset()
        setNeedsDisplay()
    }

    private func revealSearchMatch(at index: Int) {
        guard index >= 0, index < searchMatches.count else { return }
        let match = searchMatches[index]
        let targetDisp = min(terminal.buffer.yBase, max(0, match.bufferRow - terminal.rows / 2))
        if targetDisp != terminal.buffer.yDisp {
            terminal.buffer.yDisp = targetDisp
            subRowPixelOffset = 0
            terminal.userScrolling = isScrollbackLocked || (targetDisp < terminal.buffer.yBase)
            notifyScrollState()
        }
    }

    func drawSearchAndSelectionHighlights(forBufferRow bufferRow: Int, rowY: CGFloat, cols: Int, in ctx: CGContext) {
        if !searchMatches.isEmpty {
            for (idx, m) in searchMatches.enumerated() where m.bufferRow == bufferRow {
                let x = horizontalInset + CGFloat(m.col) * cellWidth
                let w = CGFloat(min(cols - m.col, m.length)) * cellWidth
                let rect = CGRect(x: x, y: rowY, width: max(cellWidth, w), height: cellHeight)
                if idx == activeSearchMatchIndex {
                    let path = UIBezierPath(roundedRect: rect, cornerRadius: 3.0)
                    ctx.setFillColor(colorPalette.activeSearchMatchTint.cgColor)
                    ctx.addPath(path.cgPath)
                    ctx.fillPath()
                } else {
                    ctx.setFillColor(colorPalette.searchMatchTint.cgColor)
                    ctx.fill(rect)
                }
            }
        }

        if let (s, e) = orderedSelection(), bufferRow >= s.bufferRow && bufferRow <= e.bufferRow {
            let startCol = (bufferRow == s.bufferRow) ? max(0, s.col) : 0
            let endCol = (bufferRow == e.bufferRow) ? min(cols - 1, e.col) : (cols - 1)
            if startCol <= endCol {
                let x = horizontalInset + CGFloat(startCol) * cellWidth
                let w = CGFloat(endCol - startCol + 1) * cellWidth
                ctx.setFillColor(colorPalette.selectionTint.cgColor)
                ctx.fill(CGRect(x: x, y: rowY, width: w, height: cellHeight))
            }
        }
    }

    func drawScrollbarOverlays(in ctx: CGContext, displayBuffer: Buffer) {
        let totalRows = max(1, displayBuffer.yBase + terminal.rows)
        let trackTop = verticalInset
        let trackH = max(20.0, bounds.height - verticalInset * 2)

        if !searchMatches.isEmpty {
            for (idx, m) in searchMatches.enumerated() {
                let frac = CGFloat(min(totalRows - 1, max(0, m.bufferRow))) / CGFloat(max(1, totalRows - 1))
                let y = trackTop + frac * (trackH - 3.0)
                let color = (idx == activeSearchMatchIndex)
                    ? colorPalette.activeSearchMatchTint.withAlphaComponent(0.95)
                    : colorPalette.searchMatchTint.withAlphaComponent(0.75)
                ctx.setFillColor(color.cgColor)
                ctx.fill(CGRect(x: bounds.width - 4.0, y: y, width: 3.0, height: 3.0))
            }
        }

        if displayBuffer.yBase > 0 && (displayBuffer.yDisp < displayBuffer.yBase || abs(scrollVelocityPointsPerSec) > 15.0) {
            let thumbH = max(24.0, trackH * CGFloat(terminal.rows) / CGFloat(totalRows))
            let maxDispPx = max(1.0, CGFloat(displayBuffer.yBase) * cellHeight)
            let curDispPx = CGFloat(displayBuffer.yDisp) * cellHeight + subRowPixelOffset
            let frac = min(1.0, max(0.0, curDispPx / maxDispPx))
            let thumbY = trackTop + frac * (trackH - thumbH)
            let thumbColor = colorPalette.defaultForeground.withAlphaComponent(0.28)
            let pill = UIBezierPath(roundedRect: CGRect(x: bounds.width - 3.5, y: thumbY, width: 2.5, height: thumbH), cornerRadius: 1.25)
            ctx.setFillColor(thumbColor.cgColor)
            ctx.addPath(pill.cgPath)
            ctx.fillPath()
        }
    }
}
#endif
