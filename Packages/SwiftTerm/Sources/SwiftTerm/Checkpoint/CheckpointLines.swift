import Foundation

/// Integer encodings use fixed little-endian widths. Swift ABI layout, atom
/// IDs, pointer values and enum memory representations never go on disk.
struct CheckpointWriter {
    var bytes: [UInt8] = []

    @inline(__always)
    mutating func put<T: FixedWidthInteger>(_ value: T) {
        withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) }
    }

    mutating func string(_ text: String) {
        put(UInt32(text.utf8.count))
        bytes.append(contentsOf: text.utf8)
    }

    mutating func line(_ line: BufferLine, terminal: Terminal) {
        var flags: UInt8 = line.isWrapped ? 1 : 0
        switch line.renderMode {
        case .single: break
        case .doubleWidth: flags |= 2
        case .doubledTop: flags |= 4
        case .doubledDown: flags |= 6
        }
        if let markers = line.semanticMarkers, !markers.isEmpty {
            flags |= 8
            bytes.append(flags)
            put(UInt32(markers.count))
            for marker in markers {
                put(marker.blockID)
                put(UInt32(marker.col))
                switch marker.kind {
                case .promptStart: bytes.append(0)
                case .commandStart: bytes.append(1)
                case .commandExecuted: bytes.append(2)
                case .commandFinished(nil): bytes.append(3)
                case .commandFinished(let exit?): bytes.append(4); put(Int64(exit))
                }
            }
        } else {
            bytes.append(flags)
        }
        line.withCells { cells in
            // A very common run consists of cols default-style single-byte cells.
            // Reserve exactly one byte per cell. Fall back if any differ.
            let start = bytes.count
            bytes.append(contentsOf: repeatElement(0, count: cells.count + 1))
            let plain = bytes.withUnsafeMutableBufferPointer { storage in
                let output = storage.baseAddress! + start + 1
                for i in cells.indices {
                    let cell = cells[i]
                    guard UInt32(bitPattern: cell.code) <= 127, cell.width == 1, !cell.hasPayload,
                          case .defaultColor = cell.attribute.fg, case .defaultColor = cell.attribute.bg,
                          cell.attribute.style.isEmpty, cell.attribute.underlineStyle == .none,
                          cell.attribute.underlineColor == nil else { return false }
                    output[i] = UInt8(truncatingIfNeeded: cell.code)
                }
                return true
            }
            if !plain {
                bytes.removeLast(bytes.count - start)
                runs(cells, terminal: terminal)
            }
        }
    }

    private mutating func runs(_ cells: UnsafeBufferPointer<CharData>, terminal: Terminal) {
        bytes.append(1)
        var index = 0
        while index < cells.count {
            let first = cells[index]
            var end = index + 1
            while end < cells.count && cells[end].attribute == first.attribute
                && cells[end].payload.code == first.payload.code { end += 1 }
            put(UInt32(end - index))
            let a = CheckpointAttribute(first.attribute)
            put(a.foreground)
            put(a.background)
            put(a.stroke ?? UInt32.max)
            bytes.append(a.style)
            bytes.append(a.underline)
            string(first.getPayload() as? String ?? "")
            while index < end {
                let cell = cells[index]
                let grapheme = cell.isSimpleRune ? nil : terminal.indexToCharMap[cell.code]
                if cell.code == Int32(KittyPlaceholder.baseScalar)
                    || grapheme?.unicodeScalars.first?.value == KittyPlaceholder.baseScalar {
                    put(Int32(0))
                    bytes.append(1)
                } else {
                    put(cell.code)
                    bytes.append(UInt8(bitPattern: cell.width))
                    if !cell.isSimpleRune { string(grapheme.map(String.init) ?? " ") }
                }
                index += 1
            }
        }
    }
}

/// Keeps newly allocated atoms alive during a transactional decode. Release
/// them if validation fails before ownership transfers to the terminal.
final class CheckpointSymbols {
    var graphemes: [Int32: Character] = [:]
    var codes: [Character: Int32] = [:]
    var next = Int32(CharData.maxRune + 1)
    var atoms: [String: TinyAtom] = [:]
    var owned = Set<UInt16>()

    deinit {
        for id in owned { TinyAtom.release(code: id) }
    }

    // Re-intern on decode. A stale or corrupt external index must never
    // advance the terminal's next grapheme ID to the Int32 overflow boundary.
    func code(for grapheme: Character) -> Int32 {
        if let code = codes[grapheme] { return code }
        let code = next
        next += 1 // The image is bounded to 100 million cells.
        graphemes[code] = grapheme
        codes[grapheme] = code
        return code
    }

    func atom(_ text: String) throws -> TinyAtom {
        if text.isEmpty { return .empty }
        if let existing = atoms[text] { return existing }
        guard let value = TinyAtom.lookup(value: text) else { throw TerminalCheckpointError.payloadLimit }
        atoms[text] = value
        owned.insert(value.code)
        return value
    }
}

struct CheckpointReader {
    let input: UnsafeRawBufferPointer
    var offset = 0
    var remaining: Int { input.count - offset }

    mutating func take(_ count: Int) throws -> UnsafeRawBufferPointer {
        guard count >= 0, remaining >= count else { throw TerminalCheckpointError.corrupt }
        defer { offset += count }
        return UnsafeRawBufferPointer(rebasing: input[offset..<(offset + count)])
    }

    @inline(__always)
    mutating func get<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
        guard remaining >= MemoryLayout<T>.size else { throw TerminalCheckpointError.corrupt }
        defer { offset += MemoryLayout<T>.size }
        return T(littleEndian: input.loadUnaligned(fromByteOffset: offset, as: T.self))
    }

    mutating func string() throws -> String {
        let length = try get(UInt32.self)
        let raw = try take(Int(length))
        guard let text = String(bytes: raw, encoding: .utf8) else { throw TerminalCheckpointError.corrupt }
        return text
    }

    mutating func line(cols: Int, symbols: CheckpointSymbols) throws -> BufferLine {
        let flags = try get(UInt8.self)
        guard flags < 16 else { throw TerminalCheckpointError.corrupt }
        let line = BufferLine(cols: cols, isWrapped: flags & 1 != 0)
        switch flags & 6 {
        case 2: line.renderMode = .doubleWidth
        case 4: line.renderMode = .doubledTop
        case 6: line.renderMode = .doubledDown
        default: break
        }
        if flags & 8 != 0 {
            var markers = [BufferLineSemanticMarker]()
            for _ in 0..<(try get(UInt32.self)) {
                let id = try get(UInt64.self)
                let col = Int(try get(UInt32.self))
                let kind: BufferLineSemanticMarker.Kind
                switch try get(UInt8.self) {
                case 0: kind = .promptStart
                case 1: kind = .commandStart
                case 2: kind = .commandExecuted
                case 3: kind = .commandFinished(exitCode: nil)
                case 4: kind = .commandFinished(exitCode: Int(try get(Int64.self)))
                default: throw TerminalCheckpointError.corrupt
                }
                markers.append(.init(kind: kind, blockID: id, col: col))
            }
            line.semanticMarkers = markers
        }
        switch try get(UInt8.self) {
        case 0:
            let raw = try take(cols)
            line.loadCells { cells in
                for i in cells.indices { cells[i].code = Int32(raw[i]) }
            }
        case 1:
            try line.loadCells { try runs($0, symbols: symbols) }
        default: throw TerminalCheckpointError.corrupt
        }
        return line
    }

    private mutating func runs(_ cells: UnsafeMutableBufferPointer<CharData>, symbols: CheckpointSymbols) throws {
        var index = 0
        while index < cells.count {
            let count = Int(try get(UInt32.self))
            guard count > 0, count <= cells.count - index else { throw TerminalCheckpointError.corrupt }
            let fg = try CheckpointAttribute.unpack(get(UInt32.self))
            let bg = try CheckpointAttribute.unpack(get(UInt32.self))
            let stroke = try get(UInt32.self)
            let style = CharacterStyle(rawValue: try get(UInt8.self))
            guard let kind = UnderlineStyle(rawValue: try get(UInt8.self)) else { throw TerminalCheckpointError.corrupt }
            let attribute = try Attribute(fg: fg, bg: bg, style: style, underlineStyle: kind,
                                          underlineColor: stroke == .max ? nil : CheckpointAttribute.unpack(stroke))
            let atom = try symbols.atom(string())
            for _ in 0..<count {
                var code = try get(Int32.self)
                let width = try get(Int8.self)
                guard (0...2).contains(width) else { throw TerminalCheckpointError.corrupt }
                if code > CharData.maxRune {
                    let text = try string()
                    guard text.count == 1, let grapheme = text.first else { throw TerminalCheckpointError.corrupt }
                    code = symbols.code(for: grapheme)
                } else if Unicode.Scalar(Int(code)) == nil {
                    throw TerminalCheckpointError.corrupt
                }
                cells[index] = CharData(attribute: attribute, code: code, size: width)
                cells[index].payload = atom
                index += 1
            }
        }
    }
}
