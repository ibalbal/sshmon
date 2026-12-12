import Foundation

/// Zero-based viewport coordinates. A hidden or off-screen cursor is nil.
public struct TerminalFrameCursor: Equatable {
    public var col: Int
    public var row: Int
}

public struct TerminalFrameModes: Equatable {
    public var altScreen: Bool
    public var reverseVideo: Bool
    public var cursorStyle: CursorStyle
    public var cursorBlink: Bool
}

/// Value snapshot. The renderer never has to dereference a live BufferLine,
/// consult the engine's grapheme table, or resolve a recycled OSC 8 token.
public struct TerminalFrameLine {
    public var identity: UInt64
    public var cells: [CharData]
    public var graphemes: [Int: String] = [:]
    public var hyperlinks: [Int: String] = [:]
    public var isWrapped: Bool
    public var semanticMark: TerminalSemanticMark?
    public var renderMode: BufferLine.RenderLineMode

    fileprivate let sourceID: UInt64

    fileprivate init(_ line: BufferLine?, terminal: Terminal) {
        sourceID = line?.cacheIdentity ?? 0
        identity = line?.contentGeneration ?? 0
        cells = line?.getData() ?? Array(repeating: .Null, count: terminal.cols)
        isWrapped = line?.isWrapped ?? false
        semanticMark = line?.semanticMarkers?.last.map { TerminalSemanticMark($0.kind) }
        renderMode = line?.renderMode ?? .single
        for index in cells.indices {
            let cell = cells[index]
            if !cell.isSimpleRune {
                graphemes[index] = String(terminal.getCharacter(for: cell))
            }
            if cell.hasPayload {
                hyperlinks[index] = cell.getPayload() as? String
            }
        }
    }

    fileprivate func matches(_ line: BufferLine?, cols: Int) -> Bool {
        guard let line else { return sourceID == 0 && cells.count == cols }
        return identity == line.contentGeneration
    }
}

/// Private to one render thread. Reuse this value across calls. Treat the
/// public fields as read-only between calls to preserve the incremental cache.
public struct TerminalRenderFrame {
    public var cols = 0
    public var rows = 0
    public var lines: [TerminalFrameLine] = []
    public var firstLineAbsoluteIndex = 0
    public var cursor: TerminalFrameCursor?
    public var modes = TerminalFrameModes(
        altScreen: false, reverseVideo: false, cursorStyle: .blinkBlock, cursorBlink: false)
    public var scroll = TerminalScrollState(
        topLine: 0, bottomLine: 0, isUserScrolling: false, unseenLinesBelow: 0, scrollbackLimit: 0)
    public var selection: TerminalSelectionRange?
    public var searchHighlights: [TerminalHighlightRange] = []
    /// Indices into lines (including overscan) whose cell snapshots were rebuilt.
    /// Reposition reused rows by identity even if their new index isn't dirty.
    public var dirtyLines = IndexSet()
    private var synchronizedOutputRevision: UInt64 = 0

    public init() {}

    /// Fast path for edits in place. If a row moved (scroll, splice, reflow),
    /// index the prior snapshots once and reuse the overlapping rows by ID.
    private mutating func updateLines(_ terminal: Terminal, range: Range<Int>) -> Bool {
        let source = terminal.buffer.lines
        dirtyLines.removeAll()
        let previousCount = lines.count
        var changed = previousCount != range.count
        var prior: [UInt64: Int]?
        var snapshots: [TerminalFrameLine] = []
        for (offset, absolute) in range.enumerated() {
            let line = source.existingLine(at: absolute)
            if offset < lines.count, lines[offset].matches(line, cols: terminal.cols) {
                continue
            }
            changed = true
            if prior == nil, let line, offset < previousCount, lines[offset].sourceID != line.cacheIdentity {
                snapshots = lines
                prior = Dictionary(minimumCapacity: snapshots.count)
                for i in snapshots.indices { prior?[snapshots[i].identity] = i }
            }
            let replacement: TerminalFrameLine
            if let line, let i = prior?[line.contentGeneration] {
                replacement = snapshots[i]
            } else {
                dirtyLines.insert(offset)
                replacement = TerminalFrameLine(line, terminal: terminal)
            }
            if offset < lines.count {
                lines[offset] = replacement
            } else {
                lines.append(replacement)
            }
        }
        if lines.count > range.count { lines.removeLast(lines.count - range.count) }
        return changed
    }

    /// Caller must hold the viewport lock. Kept separate to measure lock hold
    /// time independently of parser contention in the display benchmark.
    mutating func update(from terminal: Terminal) -> Bool {
        guard !terminal.isSynchronizedOutputActive else { return false }

        let buffer = terminal.buffer
        let top = buffer.yDisp
        let bottom = top + terminal.rows
        let start = max(0, top - 1)
        let end = max(start, min(buffer.lines.count, bottom + 1))
        let cursorRow = buffer.yBase + buffer.y - top
        let newCursor = terminal.cursorHidden || !(0..<terminal.rows).contains(cursorRow)
            ? nil : TerminalFrameCursor(col: min(buffer.x, terminal.cols - 1), row: cursorRow)
        let newModes = TerminalFrameModes(
            altScreen: terminal.isCurrentBufferAlternate, reverseVideo: terminal.reverseVideo,
            cursorStyle: terminal.options.cursorStyle, cursorBlink: terminal.cursorBlink)
        let newScroll = terminal.scrollState
        let newSelection = terminal.viewportSelection
        let highlights = terminal.viewportHighlights(intersecting: top..<bottom)
        let changed = updateLines(terminal, range: start..<end)
        guard changed || cols != terminal.cols || rows != terminal.rows
            || firstLineAbsoluteIndex != start || cursor != newCursor
            || modes != newModes || scroll != newScroll || selection != newSelection
            || searchHighlights != highlights
            || synchronizedOutputRevision != terminal.synchronizedOutputRevision
        else { return false }
        cols = terminal.cols
        rows = terminal.rows
        firstLineAbsoluteIndex = start
        cursor = newCursor
        modes = newModes
        scroll = newScroll
        selection = newSelection
        searchHighlights = highlights
        synchronizedOutputRevision = terminal.synchronizedOutputRevision
        return true
    }
}

public struct TerminalRenderSource: Sendable {
    private let state: TerminalStateGuard

    public init(state: TerminalStateGuard) {
        self.state = state
    }

    /// Call once per display tick. Keep glyph shaping, drawing and presentation
    /// outside this method. The parser owner drives the one-shot DEC 2026 timer.
    public func copyFrame(into frame: inout TerminalRenderFrame) -> Bool {
        copyFrame(into: &frame, onLock: {})
    }

    // Benchmark only. Mark entry to distinguish lock contention from copying.
    func copyFrame(into frame: inout TerminalRenderFrame, onLock: () -> Void) -> Bool {
        state.withViewportLock {
            onLock()
            return frame.update(from: $0)
        }
    }
}
