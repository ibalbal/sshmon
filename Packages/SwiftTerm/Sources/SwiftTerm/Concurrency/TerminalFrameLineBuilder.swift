import Foundation

struct ResolvedGrapheme {
    let text: String
    let kittyPlaceholder: Character?
}

struct PendingLineMetadata {
    let offset: Int
    let graphemeCount: Int
    let hyperlinkCount: Int
}

/// Frame-scoped lookup caches populated under the viewport lock so each unique complex grapheme
/// and OSC 8 payload atom is resolved at most once per `copyFrame`, while per-cell dictionaries
/// are materialized off-lock immediately after the viewport lock is released.
struct FrameCopyScratch {
    var lastComplexCode: Int32 = 0
    var lastComplex: ResolvedGrapheme?
    var graphemes: [Int32: ResolvedGrapheme] = [:]

    var lastPayloadCode: UInt16 = 0
    var lastPayload: String?
    var payloads: [UInt16: String?] = [:]

    var pendingLines: [PendingLineMetadata] = []

    mutating func resolveGrapheme(code: Int32, cell: CharData, terminal: Terminal) -> ResolvedGrapheme {
        if code == lastComplexCode, let cached = lastComplex {
            return cached
        }
        if let cached = graphemes[code] {
            lastComplexCode = code
            lastComplex = cached
            return cached
        }
        let ch = terminal.getCharacter(for: cell)
        let isPlaceholder = ch.unicodeScalars.first?.value == KittyPlaceholder.baseScalar
        let entry = ResolvedGrapheme(text: String(ch), kittyPlaceholder: isPlaceholder ? ch : nil)
        graphemes[code] = entry
        lastComplexCode = code
        lastComplex = entry
        return entry
    }

    mutating func resolvePayload(code: UInt16, cell: CharData) -> String? {
        if code == lastPayloadCode {
            return lastPayload
        }
        if let cached = payloads[code] {
            lastPayloadCode = code
            lastPayload = cached
            return cached
        }
        let resolved = cell.getPayload() as? String
        payloads.updateValue(resolved, forKey: code)
        lastPayloadCode = code
        lastPayload = resolved
        return resolved
    }
}

extension TerminalFrameLine {
    /// Captures the row cells, Kitty placeholder references, and unique complex/payload token tables
    /// while holding the viewport lock. Per-cell `graphemes` and `hyperlinks` dictionaries are filled
    /// off-lock by `TerminalRenderFrame.materializePendingLines(using:)`.
    init(
        _ line: BufferLine?,
        terminal: Terminal,
        scratch: inout FrameCopyScratch,
        graphemeCount: inout Int,
        hyperlinkCount: inout Int
    ) {
        let cells = line?.getData() ?? Array(repeating: .Null, count: terminal.cols)
        var placeholderRefs: [KittyPlaceholderRef] = []
        var prevPlaceholder: KittyPlaceholderCell?
        var prevAttribute: Attribute?
        let placeholderScalar = Int32(KittyPlaceholder.baseScalar)
        var complexCells = 0
        var linkCells = 0

        cells.withUnsafeBufferPointer { buffer in
            for index in 0..<buffer.count {
                let cell = buffer[index]
                var decodedCharacter: Character?
                let code = cell.code
                if code >= CharData.maxRune {
                    complexCells &+= 1
                    decodedCharacter = scratch.resolveGrapheme(
                        code: code, cell: cell, terminal: terminal
                    ).kittyPlaceholder
                } else if code == placeholderScalar {
                    decodedCharacter = Character(UnicodeScalar(KittyPlaceholder.baseScalar)!)
                }

                if let ch = decodedCharacter {
                    if let decoded = KittyPlaceholderDecoder.decode(
                        character: ch,
                        attribute: cell.attribute,
                        row: 0,
                        col: index,
                        previous: prevPlaceholder,
                        previousAttribute: prevAttribute
                    ) {
                        let ref = KittyPlaceholderRef(imageID: decoded.imageId, placementID: decoded.placementId)
                        if placeholderRefs.last != ref {
                            placeholderRefs.append(ref)
                        }
                        prevPlaceholder = decoded
                        prevAttribute = cell.attribute
                    } else {
                        prevPlaceholder = nil
                        prevAttribute = nil
                    }
                } else if prevPlaceholder != nil {
                    prevPlaceholder = nil
                    prevAttribute = nil
                }

                let payloadCode = cell.payload.code
                if payloadCode != 0, scratch.resolvePayload(code: payloadCode, cell: cell) != nil {
                    linkCells &+= 1
                }
            }
        }
        graphemeCount = complexCells
        hyperlinkCount = linkCells
        self.init(
            sourceID: line?.cacheIdentity ?? 0,
            identity: line?.contentGeneration ?? 0,
            logicalLineID: line?.logicalLineID ?? 0,
            logicalCellOffset: line?.logicalCellOffset ?? 0,
            cells: cells,
            isWrapped: line?.isWrapped ?? false,
            semanticMark: line?.semanticMarkers?.last.map { TerminalSemanticMark($0.kind) },
            renderMode: line?.renderMode ?? .single,
            kittyPlaceholderRefs: placeholderRefs
        )
    }
}

extension TerminalRenderFrame {
    mutating func materializePendingLines(using scratch: FrameCopyScratch) {
        guard !scratch.pendingLines.isEmpty else { return }
        for pending in scratch.pendingLines {
            var graphemes = pending.graphemeCount > 0
                ? Dictionary<Int, String>(minimumCapacity: pending.graphemeCount)
                : [:]
            var hyperlinks = pending.hyperlinkCount > 0
                ? Dictionary<Int, String>(minimumCapacity: pending.hyperlinkCount)
                : [:]
            var lastComplexCode: Int32 = 0
            var lastComplexText = ""
            var lastPayloadCode: UInt16 = 0
            var lastPayloadText: String?

            lines[pending.offset].cells.withUnsafeBufferPointer { buffer in
                for index in 0..<buffer.count {
                    let cell = buffer[index]
                    if pending.graphemeCount > 0 {
                        let code = cell.code
                        if code >= CharData.maxRune {
                            if code == lastComplexCode {
                                graphemes[index] = lastComplexText
                            } else if let resolved = scratch.graphemes[code] {
                                lastComplexCode = code
                                lastComplexText = resolved.text
                                graphemes[index] = resolved.text
                            }
                        }
                    }
                    if pending.hyperlinkCount > 0 {
                        let payloadCode = cell.payload.code
                        if payloadCode != 0 {
                            if payloadCode == lastPayloadCode {
                                if let text = lastPayloadText { hyperlinks[index] = text }
                            } else if let cached = scratch.payloads[payloadCode] {
                                lastPayloadCode = payloadCode
                                lastPayloadText = cached
                                if let text = cached { hyperlinks[index] = text }
                            }
                        }
                    }
                }
            }
            lines[pending.offset].graphemes = graphemes
            lines[pending.offset].hyperlinks = hyperlinks
        }
    }
}
