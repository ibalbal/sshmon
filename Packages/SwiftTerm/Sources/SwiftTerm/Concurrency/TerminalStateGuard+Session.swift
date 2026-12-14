extension TerminalStateGuard {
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
    }

    /// Reads the active viewport selection under the short read-only viewport lock
    /// without emitting any `.content` render invalidation.
    public func selectionSnapshot() -> TerminalSelectionRange? {
        withViewportLock { $0.viewportSelection }
    }
}
