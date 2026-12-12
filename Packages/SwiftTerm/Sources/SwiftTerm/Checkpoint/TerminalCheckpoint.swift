import Foundation
import Compression
import os

public enum TerminalCheckpointError: Error, Sendable, Equatable {
    case encodingFailed
    case unsupportedVersion(UInt16)
    case corrupt
    case payloadLimit
}

/// Wire order: "ATTY", UInt16 version, UInt32 dropped rows, metadata,
/// alternate rows, main rows, newest first. Each block contains a UInt32
/// decoded byte count, UInt32 encoded count and exactly one LZFSE stream.
private enum CheckpointFormat {
    static let magic: UInt32 = 0x59545441
    static let version: UInt16 = 1
    static let limit = 32 * 1024 * 1024

    static func header(_ reader: inout CheckpointReader) throws -> Int {
        guard try reader.get(UInt32.self) == magic else { throw TerminalCheckpointError.corrupt }
        let actual = try reader.get(UInt16.self)
        guard actual == version else { throw TerminalCheckpointError.unsupportedVersion(actual) }
        return Int(try reader.get(UInt32.self))
    }

    static func compress(_ bytes: [UInt8]) throws -> [UInt8] {
        guard !bytes.isEmpty, bytes.count <= limit else { throw TerminalCheckpointError.encodingFailed }
        let size = bytes.count + 4096
        return try [UInt8](unsafeUninitializedCapacity: size + 8) { target, initialized in
            let length = bytes.withUnsafeBufferPointer { source in
                compression_encode_buffer(target.baseAddress! + 8, size, source.baseAddress!, source.count,
                                          nil, COMPRESSION_LZFSE)
            }
            guard length > 0 else { throw TerminalCheckpointError.encodingFailed }
            let raw = UnsafeMutableRawBufferPointer(target)
            raw.storeBytes(of: UInt32(bytes.count).littleEndian, as: UInt32.self)
            raw.storeBytes(of: UInt32(length).littleEndian, toByteOffset: 4, as: UInt32.self)
            initialized = 8 + length
        }
    }

    static func expand(_ reader: inout CheckpointReader) throws -> Data {
        let length = Int(try reader.get(UInt32.self))
        let compressed = Int(try reader.get(UInt32.self))
        guard length > 0, length <= limit, compressed > 0 else { throw TerminalCheckpointError.corrupt }
        let bytes = try reader.take(compressed).bindMemory(to: UInt8.self)
        var output = Data(count: length + 1)
        let actual = output.withUnsafeMutableBytes { target in
            compression_decode_buffer(target.bindMemory(to: UInt8.self).baseAddress!, target.count,
                                      bytes.baseAddress!, bytes.count, nil, COMPRESSION_LZFSE)
        }
        guard actual == length else { throw TerminalCheckpointError.corrupt }
        output.removeLast()
        return output
    }
}

private struct LineBlock {
    var writer = CheckpointWriter()
    var ends: [Int] = []

    /// Fit the largest newest prefix that leaves the image within budget.
    func fitting(_ capacity: Int) throws -> (bytes: [UInt8], lines: Int) {
        var lower = 0, upper = ends.count
        var best: [UInt8] = []
        while lower + 1 < upper {
            let middle = (lower + upper) / 2
            let encoded = try CheckpointFormat.compress(Array(writer.bytes.prefix(ends[middle - 1])))
            if encoded.count <= capacity {
                lower = middle
                best = encoded
            } else {
                upper = middle
            }
        }
        return (best, lower)
    }
}

private struct CheckpointEncoder {
    let t: Terminal
    let limit: Int
    var output: [UInt8] = []

    mutating func serialize(_ viewport: CheckpointViewport) throws -> Data {
        let metadata = CheckpointMetadata(t, viewport: viewport)
        let json: Data
        do {
            json = try JSONEncoder().encode(metadata)
        } catch {
            throw TerminalCheckpointError.encodingFailed
        }
        let block = try CheckpointFormat.compress(Array(json))
        guard block.count + 10 <= limit else { throw TerminalCheckpointError.encodingFailed }
        output = Array(repeating: 0, count: 10)
        output.append(contentsOf: block)
        guard try append(t.altBuffer) == 0 else { throw TerminalCheckpointError.encodingFailed }
        let dropped = try append(t.normalBuffer)
        guard dropped <= metadata.normal.base, let count = UInt32(exactly: dropped) else {
            throw TerminalCheckpointError.encodingFailed
        }
        var header = CheckpointWriter()
        header.put(CheckpointFormat.magic)
        header.put(CheckpointFormat.version)
        header.put(count)
        output.replaceSubrange(0..<10, with: header.bytes)
        return Data(output)
    }

    private mutating func append(_ buffer: Buffer) throws -> Int {
        let blank = BufferLine(cols: t.cols)
        var cursor = buffer.lines.count
        while cursor > 0 {
            var batch: [LineBlock] = []
            var total = 0
            repeat {
                var block = LineBlock()
                block.writer.bytes.reserveCapacity(256 * 1024)
                repeat {
                    cursor -= 1
                    let line = buffer.lines.existingLine(at: cursor) ?? blank
                    guard line.count == t.cols else { throw TerminalCheckpointError.encodingFailed }
                    block.writer.line(line, terminal: t)
                    block.ends.append(block.writer.bytes.count)
                } while cursor > 0 && block.writer.bytes.count < 192 * 1024
                total += block.writer.bytes.count
                batch.append(block)
            } while cursor > 0 && total < 12 * 1024 * 1024

            // Compression workers receive only immutable bytes. Terminal
            // reads above execute exclusively on the parser queue.
            let chunks = batch
            let result = OSAllocatedUnfairLock(initialState: Array(
                repeating: Result<[UInt8], Error>.failure(TerminalCheckpointError.encodingFailed),
                count: chunks.count))
            DispatchQueue.concurrentPerform(iterations: chunks.count) { i in
                let encoded = Result { try CheckpointFormat.compress(chunks[i].writer.bytes) }
                result.withLock { $0[i] = encoded }
            }
            // Check every worker before truncation can skip an older block.
            let compressed = try result.withLock { try $0.map { try $0.get() } }
            var left = cursor + chunks.reduce(0) { $0 + $1.ends.count }
            for (index, bytes) in compressed.enumerated() {
                if output.count + bytes.count > limit {
                    let fit = try chunks[index].fitting(limit - output.count)
                    output.append(contentsOf: fit.bytes)
                    return left - fit.lines
                }
                output.append(contentsOf: bytes)
                left -= chunks[index].ends.count
            }
        }
        return 0
    }
}

/// Decode into detached buffers, checking all boundaries before publishing.
private struct CheckpointImage {
    let meta: CheckpointMetadata
    let normal, alternate: Buffer
    let attr: Attribute
    let dropped: Int
    let symbols = CheckpointSymbols()

    init(_ reader: inout CheckpointReader) throws {
        dropped = try CheckpointFormat.header(&reader)
        meta = try JSONDecoder().decode(CheckpointMetadata.self, from: CheckpointFormat.expand(&reader))
        attr = try meta.validatedAttribute(dropped: dropped)
        normal = try meta.normal.makeBuffer(meta, history: meta.scrollback, display: meta.viewport.normal, dropped: dropped)
        alternate = try meta.alternate.makeBuffer(meta, history: nil, display: meta.viewport.alternate, dropped: 0)
        try readLines(&reader, buffer: alternate, count: meta.alternate.count)
        try readLines(&reader, buffer: normal, count: meta.normal.count - dropped)
        guard reader.remaining == 0 else { throw TerminalCheckpointError.corrupt }
    }

    private func readLines(_ reader: inout CheckpointReader, buffer: Buffer, count: Int) throws {
        buffer.lines.count = count
        var index = count
        while index > 0 {
            let data = try CheckpointFormat.expand(&reader)
            try data.withUnsafeBytes { raw in
                var part = CheckpointReader(input: raw)
                while part.remaining > 0 {
                    guard index > 0 else { throw TerminalCheckpointError.corrupt }
                    index -= 1
                    buffer.lines[index] = try part.line(cols: meta.cols, symbols: symbols)
                }
            }
        }
    }

    static func decode(_ data: Data) throws -> Self {
        guard data.count <= CheckpointFormat.limit else { throw TerminalCheckpointError.corrupt }
        return try data.withUnsafeBytes { bytes in
            var reader = CheckpointReader(input: bytes)
            return try Self(&reader)
        }
    }

    /// Keep old rows alive through lock release. Their deinitializers can
    /// otherwise free a full 100k-line history while the renderer waits.
    func install(_ t: Terminal) -> [Buffer] {
        let previous = [t.normalBuffer, t.altBuffer]
        t.endSynchronizedOutput(notifyDelegate: false)
        normal.scroll = { [weak t] wrap in t?.scroll(isWrapped: wrap) }
        alternate.scroll = normal.scroll
        t.normalBuffer = normal
        t.altBuffer = alternate
        t.buffer = meta.isAlternate ? alternate : normal
        t.indexToCharMap = symbols.graphemes
        t.charToIndexMap = symbols.codes
        t.lastCharIndex = symbols.next
        swap(&t.ownedPayloads, &symbols.owned)
        meta.install(t, dropped: dropped, attr: attr)
        return previous
    }
}

extension TerminalStateGuard {
    /// Run on the parser queue between slices, outside withLock. Throws
    /// encodingFailed if the live screens cannot be archived within the limit.
    public func serializeState() throws -> Data {
        try readContent { terminal in
            let viewport = withViewportLock { CheckpointViewport($0) }
            var encoder = CheckpointEncoder(t: terminal, limit: CheckpointFormat.limit)
            return try encoder.serialize(viewport)
        }
    }

    /// Parser queue only. Decode off-lock, then publish both screens together.
    public func restoreState(_ data: Data) throws {
        let image = try CheckpointImage.decode(data)
        let old = withLock { terminal in
            let previous = image.install(terminal)
            didRestoreState()
            return previous
        }
        withExtendedLifetime(old) {}
    }
}

extension Terminal {
    /// For an exclusively owned engine. Once guarded, call the matching
    /// TerminalStateGuard method outside withLock to keep long reads off-lock.
    public func serializeState() throws -> Data {
        try serializeState(limit: CheckpointFormat.limit)
    }

    func serializeState(limit: Int) throws -> Data {
        precondition(!guardedParser, "Use TerminalStateGuard.serializeState()")
        var encoder = CheckpointEncoder(t: self, limit: min(limit, CheckpointFormat.limit))
        return try encoder.serialize(CheckpointViewport(self))
    }

    public func restoreState(_ data: Data) throws {
        precondition(!guardedParser, "Use TerminalStateGuard.restoreState(_:)")
        _ = try CheckpointImage.decode(data).install(self)
    }

    /// Inspect the v1 header without decompressing the state.
    public static func truncatedScrollbackLines(in state: Data) throws -> Int {
        try state.withUnsafeBytes { bytes in
            var reader = CheckpointReader(input: bytes)
            return try CheckpointFormat.header(&reader)
        }
    }
}
