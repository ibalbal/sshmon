import Foundation

struct CheckpointScreen: Codable {
    let count, base: Int
    private let top, x, y, savedX, savedY, scrollTop, scrollBottom, left, right: Int
    private let savedOrigin, savedMargin, savedWrap, savedReverse, pending: Bool
    private let attribute: CheckpointAttribute
    private let charset: [UInt8: String]?
    private let stops: [Bool]
    private let lastY, lastX, lastCols, lastRows: Int
    private let nextID: UInt64
    private let activeID: UInt64?
    private let blocks: [Block]

    private struct Block: Codable {
        let id: UInt64
        let phase: Int
        let command: String?
        let exit: Int?
        let prompt: Date
        let start, end: Date?

        static var phases: [SemanticCommandPhase] { [.prompt, .commandInput, .running, .finished] }

        init(_ value: SemanticBlockMetadata) {
            id = value.id
            phase = Self.phases.firstIndex(of: value.phase) ?? 0
            command = value.commandText
            exit = value.exitCode
            prompt = value.promptTime
            start = value.startTime
            end = value.endTime
        }

        func restore() throws -> SemanticBlockMetadata {
            guard Self.phases.indices.contains(phase) else { throw TerminalCheckpointError.corrupt }
            return .init(id: id, phase: Self.phases[phase], commandText: command, exitCode: exit,
                         promptTime: prompt, startTime: start, endTime: end)
        }
    }

    init(_ b: Buffer) {
        count = b.lines.count
        base = b.yBase
        top = b.linesTop
        x = b.x
        y = b.y
        savedX = b.savedX
        savedY = b.savedY
        scrollTop = b.scrollTop
        scrollBottom = b.scrollBottom
        left = b.marginLeft
        right = b.marginRight
        savedOrigin = b.savedOriginMode
        savedMargin = b.savedMarginMode
        savedWrap = b.savedWraparound
        savedReverse = b.savedReverseWraparound
        pending = b.hasPendingWrap
        attribute = CheckpointAttribute(b.savedAttr)
        charset = b.savedCharset
        stops = b.tabStops
        (lastY, lastX, lastCols, lastRows) = b.lastBufferStorage
        nextID = b.semanticTracker.nextBlockID
        activeID = b.semanticTracker.activeBlockID
        blocks = b.semanticTracker.metadataByID.values.map(Block.init)
    }

    func makeBuffer(_ meta: CheckpointMetadata, history: Int?, display: Int, dropped: Int) throws -> Buffer {
        let cols = meta.cols
        let rows = meta.rows
        // An inactive alternate screen can retain its saved cursor from
        // before a shrink. DECRC clamps it against the then-current size.
        guard (0...cols + 1).contains(x), (0..<rows).contains(y),
              (0...65_536).contains(savedX), (0..<65_535).contains(savedY),
              (0..<rows).contains(scrollTop), (scrollTop..<rows).contains(scrollBottom),
              (0..<cols).contains(left), (left..<cols).contains(right),
              (0...Int.max / 2).contains(top), (0...count).contains(base),
              charset?.values.contains("") != true,
              stops.count == cols, lastY >= 0, lastX >= 0, lastX <= cols + 1
        else { throw TerminalCheckpointError.corrupt }
        let b = Buffer(cols: cols, rows: rows, tabStopWidth: meta.tabs, scrollback: history)
        b.yBase = base - dropped
        b.yDisp = min(b.yBase, max(0, display - dropped))
        b.linesTop = top + dropped
        b.x = x
        b.y = y
        b.savedX = savedX
        b.savedY = savedY
        b.scrollTop = scrollTop
        b.scrollBottom = scrollBottom
        b.marginLeft = left
        b.marginRight = right
        b.savedOriginMode = savedOrigin
        b.savedMarginMode = savedMargin
        b.savedWraparound = savedWrap
        b.savedReverseWraparound = savedReverse
        b.hasPendingWrap = pending
        b.savedAttr = try attribute.decode()
        b.savedCharset = charset
        b.tabStops = stops
        if lastY >= dropped, lastY < count {
            b.lastBufferStorage = (lastY - dropped, lastX, lastCols, lastRows)
        }
        b.semanticTracker.nextBlockID = nextID
        b.semanticTracker.activeBlockID = activeID
        for value in blocks { b.semanticTracker.metadataByID[value.id] = try value.restore() }
        return b
    }
}
