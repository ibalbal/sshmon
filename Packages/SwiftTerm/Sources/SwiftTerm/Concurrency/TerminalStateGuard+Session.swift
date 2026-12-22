extension TerminalStateGuard {
    private static func resetParserLocked(
        _ terminal: Terminal,
        retiredDcs: inout (any DcsHandler)?,
        retiredOsc: inout [UInt8],
        retiredApc: inout [UInt8],
        retiredReadingBuffer: inout Terminal.ReadingBuffer?
    ) {
        let parser = terminal.parser
        parser.currentState = .ground
        parser._pars = [0]
        parser._parsTxt = []
        parser._collect = []
        swap(&retiredOsc, &parser._osc)
        swap(&retiredApc, &parser._apc)
        retiredDcs = parser.activeDcsHandler
        parser.activeDcsHandler = nil
        retiredReadingBuffer = terminal.readingBuffer
        terminal.readingBuffer = Terminal.ReadingBuffer()
    }

    /// Discards any incomplete escape sequence, active DCS handler, or partial UTF-8
    /// continuation bytes at a stream gap without altering committed screen content,
    /// cursor state, viewport scroll, or terminal modes, and without emitting a
    /// `.content` render invalidation.
    public func resetParserState() {
        var retiredDcs: (any DcsHandler)?
        var retiredOsc: [UInt8] = []
        var retiredApc: [UInt8] = []
        var retiredReadingBuffer: Terminal.ReadingBuffer?
        defer {
            withExtendedLifetime(retiredDcs) {}
            withExtendedLifetime(retiredOsc) {}
            withExtendedLifetime(retiredApc) {}
            withExtendedLifetime(retiredReadingBuffer) {}
        }
        withParserLock { terminal in
            Self.resetParserLocked(
                terminal,
                retiredDcs: &retiredDcs,
                retiredOsc: &retiredOsc,
                retiredApc: &retiredApc,
                retiredReadingBuffer: &retiredReadingBuffer
            )
        }
    }

    /// Clears the normal screen's scrollback history (everything above the active viewport)
    /// without altering active screen rows, and notifies bound renderers.
    public func clearScrollback() {
        withLock { terminal in
            terminal.eraseScrollback()
        }
    }

    /// Resets transient VT/DEC/Kitty modes and parser continuation state while preserving
    /// normal scrollback history, and notifies bound renderers.
    public func resetModesPreservingHistory() {
        var retiredDcs: (any DcsHandler)?
        var retiredOsc: [UInt8] = []
        var retiredApc: [UInt8] = []
        var retiredReadingBuffer: Terminal.ReadingBuffer?
        defer {
            withExtendedLifetime(retiredDcs) {}
            withExtendedLifetime(retiredOsc) {}
            withExtendedLifetime(retiredApc) {}
            withExtendedLifetime(retiredReadingBuffer) {}
        }
        withLock { terminal in
            terminal.resetTransientModes()
            Self.resetParserLocked(
                terminal,
                retiredDcs: &retiredDcs,
                retiredOsc: &retiredOsc,
                retiredApc: &retiredApc,
                retiredReadingBuffer: &retiredReadingBuffer
            )
            terminal.updateFullScreen()
        }
    }

    /// Reads the active viewport selection under the short read-only viewport lock
    /// without emitting any `.content` render invalidation.
    public func selectionSnapshot() -> TerminalSelectionRange? {
        withViewportLock { $0.viewportSelection }
    }
}

/// Immutable coordinates of one buffer-local row at the time of a content read.
public struct TerminalSessionRow: Sendable {
    public let isWrapped: Bool
    public let logicalLineID: UInt64
    public let logicalCellOffset: Int
    public let bufferGeneration: UInt64
    public let reflowGeneration: UInt64
    public let historyTrimBaseline: Int
    public let historyRow: Int
}

extension Terminal {
    /// For use inside TerminalStateGuard.readContent, independent of viewport scrolling.
    public func sessionRow(at row: Int) -> TerminalSessionRow? {
        guard row >= 0, row < buffer.lines.count,
              let line = buffer.lines.existingLine(at: row) else { return nil }
        return TerminalSessionRow(
            isWrapped: line.isWrapped, logicalLineID: line.logicalLineID,
            logicalCellOffset: line.logicalCellOffset, bufferGeneration: bufferGeneration,
            reflowGeneration: reflowGeneration, historyTrimBaseline: buffer.linesTop,
            historyRow: buffer.linesTop + row
        )
    }

    /// Reads buffer-local cells inside readContent. The end column is exclusive.
    public func logicalText(in range: TerminalSelectionRange) -> String {
        let a = (range.startRow, range.startCol)
        let b = (range.endRow, range.endCol)
        let (start, end) = a <= b ? (a, b) : (b, a)
        let first = max(0, start.0)
        let last = min(buffer.lines.count - 1, end.0)
        guard first <= last else { return "" }

        var text = ""
        for row in first...last {
            guard let line = buffer.lines.existingLine(at: row) else { continue }
            if row > first && !line.isWrapped { text.append("\n") }
            let left = row == start.0 ? max(0, start.1) : 0
            let right = row == end.0 ? min(line.count, end.1) : line.count
            guard left < right else { continue }

            // Null padding (including the gap before a wrapped wide cell) is not text.
            // An explicit space at a soft boundary is part of the paragraph.
            var part = line.translateToString(
                trimRight: true, startCol: left, endCol: right, skipNullCellsFollowingWide: true
            ) { cell in
                let character = self.getCharacter(for: cell)
                return character == "\0" ? " " : character
            }
            if right >= line.getTrimmedLength(),
               !(row + 1 < buffer.lines.count && buffer.lines.existingLine(at: row + 1)?.isWrapped == true) {
                while part.last == " " { part.removeLast() }
            }
            text += part
        }
        return text
    }
}
