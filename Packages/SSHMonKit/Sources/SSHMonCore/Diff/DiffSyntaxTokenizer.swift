import Foundation

/// Semantic token classification emitted by `DiffSyntaxTokenizer`.
public enum DiffTokenKind: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case plain
    case keyword
    case type
    case string
    case comment
    case number
    case attribute
    case punctuation
    case property
}

/// Non-overlapping token span expressed in UTF-16 code unit offsets within a single line.
public struct DiffTokenSpan: Codable, Equatable, Hashable, Sendable {
    public let kind: DiffTokenKind
    public let utf16Location: Int
    public let utf16Length: Int

    public var utf16Range: Range<Int> {
        utf16Location..<(utf16Location + utf16Length)
    }

    public init(kind: DiffTokenKind, utf16Location: Int, utf16Length: Int) {
        self.kind = kind
        self.utf16Location = utf16Location
        self.utf16Length = utf16Length
    }

    public func stringRange(in line: String) -> Range<String.Index>? {
        let view = line.utf16
        guard utf16Location >= 0, utf16Length >= 0,
              utf16Location <= view.count, utf16Length <= view.count - utf16Location else {
            return nil
        }
        let start = view.index(view.startIndex, offsetBy: utf16Location)
        let end = view.index(start, offsetBy: utf16Length)
        return start..<end
    }
}

/// Zero-dependency, single-pass `Sendable` syntax tokenizer for diff lines.
/// Lines exceeding `maxLineLength` (2048 UTF-16 code units) immediately fall back
/// to a single `.plain` span to prevent pathological layout or CPU spikes.
public enum DiffSyntaxTokenizer {
    public static let maxLineLength = 2048

    public static func tokenize(_ line: String, language: DiffLanguage) -> [DiffTokenSpan] {
        let totalUTF16 = line.utf16.count
        guard totalUTF16 > 0 else { return [] }
        guard language != .plain, totalUTF16 <= maxLineLength else {
            return [DiffTokenSpan(kind: .plain, utf16Location: 0, utf16Length: totalUTF16)]
        }
        let units = Array(line.utf16)
        switch language {
        case .markdown:
            return tokenizeMarkdown(units)
        case .json:
            return tokenizeJSON(units)
        case .yaml:
            return tokenizeYAML(units)
        default:
            return tokenizeCode(units, language: language)
        }
    }

    private static func tokenizeCode(_ u: [UInt16], language: DiffLanguage) -> [DiffTokenSpan] {
        let profile = DiffSyntaxLanguageProfile.forLanguage(language)
        var spans: [DiffTokenSpan] = []
        spans.reserveCapacity(16)
        var i = 0
        let n = u.count

        while i < n {
            let c = u[i]
            if isWhitespace(c) { let e = consumeHunkSpan(u, from: i); append(&spans, .plain, i, e - i); i = e; continue }
            if profile.slashComments && c == 0x2F && i + 1 < n {
                if u[i + 1] == 0x2F { append(&spans, .comment, i, n - i); break }
                if u[i + 1] == 0x2A {
                    let s = i; i += 2
                    while i + 1 < n && !(u[i] == 0x2A && u[i + 1] == 0x2F) { i += 1 }
                    i = (i + 1 < n) ? i + 2 : n; append(&spans, .comment, s, i - s); continue
                }
            }
            if profile.hashComments && c == 0x23 { append(&spans, .comment, i, n - i); break }
            if (language == .c || language == .cpp) && c == 0x23 {
                let s = i; i += 1; while i < n && isIdentCont(u[i]) { i += 1 }
                append(&spans, .attribute, s, i - s); continue
            }
            if language == .rust && c == 0x23 && i + 1 < n && (u[i + 1] == 0x5B || (u[i + 1] == 0x21 && i + 2 < n && u[i + 2] == 0x5B)) {
                let s = i; while i < n && u[i] != 0x5D { i += 1 }; if i < n { i += 1 }
                append(&spans, .attribute, s, i - s); continue
            }
            if profile.atAttributes && c == 0x40 && i + 1 < n && isIdentStart(u[i + 1]) {
                let s = i; i += 2; while i < n && isIdentCont(u[i]) { i += 1 }
                append(&spans, .attribute, s, i - s); continue
            }
            if c == 0x22 || (c == 0x27 && profile.singleQuoteStrings) || (c == 0x60 && profile.backtickStrings) {
                let s = i; i = scanString(u, from: i, quote: c, allowEscapes: c != 0x60 || language != .go)
                append(&spans, .string, s, i - s); continue
            }
            if language == .shell && c == 0x24 {
                let s = i; i += 1
                if i < n && u[i] == 0x7B { while i < n && u[i] != 0x7D { i += 1 }; if i < n { i += 1 } }
                else { while i < n && isIdentCont(u[i]) { i += 1 } }
                append(&spans, .property, s, i - s); continue
            }
            if isDigit(c) { let s = i; i = scanNumber(u, from: i); append(&spans, .number, s, i - s); continue }
            if isIdentStart(c) {
                let s = i; i += 1; while i < n && isIdentCont(u[i]) { i += 1 }
                let word = String(decoding: u[s..<i], as: UTF16.self)
                let kind: DiffTokenKind = profile.keywords.contains(word) ? .keyword
                    : (profile.types.contains(word) || (profile.pascalCaseTypes && isPascalCase(word))) ? .type
                    : (s > 0 && u[s - 1] == 0x2E) ? .property : .plain
                append(&spans, kind, s, i - s); continue
            }
            append(&spans, isPunctuation(c) ? .punctuation : .plain, i, 1); i += 1
        }
        return spans
    }

    private static func tokenizeJSON(_ u: [UInt16]) -> [DiffTokenSpan] {
        var spans: [DiffTokenSpan] = []
        var i = 0; let n = u.count
        while i < n {
            let c = u[i]
            if isWhitespace(c) {
                let s = i; while i < n && isWhitespace(u[i]) { i += 1 }
                append(&spans, .plain, s, i - s)
            } else if c == 0x2F && i + 1 < n && u[i + 1] == 0x2F {
                append(&spans, .comment, i, n - i); break
            } else if c == 0x22 {
                let s = i; i = scanString(u, from: i, quote: 0x22, allowEscapes: true)
                var look = i; while look < n && isWhitespace(u[look]) { look += 1 }
                let kind: DiffTokenKind = (look < n && u[look] == 0x3A) ? .property : .string
                append(&spans, kind, s, i - s)
            } else if isDigit(c) || (c == 0x2D && i + 1 < n && isDigit(u[i + 1])) {
                let s = i; if c == 0x2D { i += 1 }; i = scanNumber(u, from: i)
                append(&spans, .number, s, i - s)
            } else if isIdentStart(c) {
                let s = i; while i < n && isIdentCont(u[i]) { i += 1 }
                let word = String(decoding: u[s..<i], as: UTF16.self)
                let kind: DiffTokenKind = (word == "true" || word == "false" || word == "null") ? .keyword : .plain
                append(&spans, kind, s, i - s)
            } else if isPunctuation(c) {
                append(&spans, .punctuation, i, 1); i += 1
            } else {
                append(&spans, .plain, i, 1); i += 1
            }
        }
        return spans
    }

    private static func tokenizeYAML(_ u: [UInt16]) -> [DiffTokenSpan] {
        var spans: [DiffTokenSpan] = []
        var i = 0; let n = u.count
        while i < n && isWhitespace(u[i]) { i += 1 }
        if i > 0 { append(&spans, .plain, 0, i) }
        if i < n && u[i] == 0x23 {
            append(&spans, .comment, i, n - i); return spans
        }
        if i < n && u[i] == 0x2D && (i + 1 == n || u[i + 1] == 0x20) {
            append(&spans, .punctuation, i, 1); i += 1
            let ws = i; while i < n && isWhitespace(u[i]) { i += 1 }
            if i > ws { append(&spans, .plain, ws, i - ws) }
        }
        // Scan optional `key:` prefix.
        let keyStart = i
        var colonPos: Int?
        var k = keyStart
        while k < n {
            let c = u[k]
            if c == 0x22 || c == 0x27 || c == 0x23 { break }
            if c == 0x3A && (k + 1 == n || u[k + 1] == 0x20 || u[k + 1] == 0x09) {
                colonPos = k; break
            }
            k += 1
        }
        if let colonPos, colonPos > keyStart {
            append(&spans, .property, keyStart, colonPos - keyStart)
            append(&spans, .punctuation, colonPos, 1)
            i = colonPos + 1
        }
        while i < n {
            let c = u[i]
            if isWhitespace(c) {
                let s = i; while i < n && isWhitespace(u[i]) { i += 1 }
                append(&spans, .plain, s, i - s)
            } else if c == 0x23 && (i == 0 || isWhitespace(u[i - 1])) {
                append(&spans, .comment, i, n - i); break
            } else if c == 0x22 || c == 0x27 {
                let s = i; i = scanString(u, from: i, quote: c, allowEscapes: c == 0x22)
                append(&spans, .string, s, i - s)
            } else if isDigit(c) || (c == 0x2D && i + 1 < n && isDigit(u[i + 1])) {
                let s = i; if c == 0x2D { i += 1 }; i = scanNumber(u, from: i)
                append(&spans, .number, s, i - s)
            } else if isIdentStart(c) {
                let s = i; while i < n && isIdentCont(u[i]) { i += 1 }
                let word = String(decoding: u[s..<i], as: UTF16.self).lowercased()
                let isBool = word == "true" || word == "false" || word == "null" || word == "yes" || word == "no"
                append(&spans, isBool ? .keyword : .plain, s, i - s)
            } else if isPunctuation(c) {
                append(&spans, .punctuation, i, 1); i += 1
            } else {
                append(&spans, .plain, i, 1); i += 1
            }
        }
        return spans
    }

    private static func tokenizeMarkdown(_ u: [UInt16]) -> [DiffTokenSpan] {
        let n = u.count
        var lead = 0; while lead < n && isWhitespace(u[lead]) { lead += 1 }
        if lead < n && u[lead] == 0x23 {
            return [DiffTokenSpan(kind: .keyword, utf16Location: 0, utf16Length: n)]
        }
        if lead + 2 < n && u[lead] == 0x60 && u[lead + 1] == 0x60 && u[lead + 2] == 0x60 {
            return [DiffTokenSpan(kind: .comment, utf16Location: 0, utf16Length: n)]
        }
        var spans: [DiffTokenSpan] = []
        var i = 0
        var nextCloseBracket: Int?
        var noMoreCloseBrackets = false
        while i < n {
            if u[i] == 0x60 {
                let s = i; i += 1
                while i < n && u[i] != 0x60 { i += 1 }
                if i < n { i += 1 }
                append(&spans, .string, s, i - s)
            } else if u[i] == 0x2A && i + 1 < n && u[i + 1] == 0x2A {
                let s = i; i += 2
                while i + 1 < n && !(u[i] == 0x2A && u[i + 1] == 0x2A) { i += 1 }
                i = (i + 1 < n) ? i + 2 : n
                append(&spans, .type, s, i - s)
            } else if u[i] == 0x5B && !noMoreCloseBrackets {
                let closeIdx: Int?
                if let cached = nextCloseBracket, cached > i {
                    closeIdx = cached
                } else {
                    var scan = i + 1
                    while scan < n && u[scan] != 0x5D { scan += 1 }
                    if scan < n {
                        nextCloseBracket = scan
                        closeIdx = scan
                    } else {
                        noMoreCloseBrackets = true
                        nextCloseBracket = nil
                        closeIdx = nil
                    }
                }
                if let closeIdx, closeIdx + 1 < n && u[closeIdx + 1] == 0x28 {
                    var end = closeIdx + 2
                    while end < n && u[end] != 0x29 { end += 1 }
                    if end < n { end += 1 }
                    append(&spans, .attribute, i, end - i)
                    i = end
                } else {
                    append(&spans, .plain, i, 1); i += 1
                }
            } else {
                append(&spans, .plain, i, 1); i += 1
            }
        }
        return spans
    }

    private static func consumeHunkSpan(
        _ u: [UInt16],
        from start: Int
    ) -> Int {
        var i = start; while i < u.count && isWhitespace(u[i]) { i += 1 }; return i
    }

    private static func scanString(_ u: [UInt16], from start: Int, quote: UInt16, allowEscapes: Bool) -> Int {
        var i = start + 1
        let n = u.count
        while i < n {
            if allowEscapes && u[i] == 0x5C { i = min(n, i + 2); continue }
            if u[i] == quote { return i + 1 }
            i += 1
        }
        return n
    }

    private static func scanNumber(_ u: [UInt16], from start: Int) -> Int {
        var i = start; let n = u.count
        if i + 1 < n && u[i] == 0x30 && (u[i + 1] == 0x78 || u[i + 1] == 0x58 || u[i + 1] == 0x62 || u[i + 1] == 0x6F) {
            i += 2
            while i < n && (isHexDigit(u[i]) || u[i] == 0x5F) { i += 1 }
            return i
        }
        while i < n && (isDigit(u[i]) || u[i] == 0x5F) { i += 1 }
        if i + 1 < n && u[i] == 0x2E && isDigit(u[i + 1]) {
            i += 1
            while i < n && (isDigit(u[i]) || u[i] == 0x5F) { i += 1 }
        }
        return i
    }

    private static func append(_ spans: inout [DiffTokenSpan], _ kind: DiffTokenKind, _ loc: Int, _ len: Int) {
        guard len > 0 else { return }
        if let last = spans.last, last.kind == kind && last.utf16Location + last.utf16Length == loc {
            spans[spans.count - 1] = DiffTokenSpan(kind: kind, utf16Location: last.utf16Location, utf16Length: last.utf16Length + len)
        } else {
            spans.append(DiffTokenSpan(kind: kind, utf16Location: loc, utf16Length: len))
        }
    }

    private static func isWhitespace(_ c: UInt16) -> Bool { c == 0x20 || c == 0x09 }
    private static func isDigit(_ c: UInt16) -> Bool { c >= 0x30 && c <= 0x39 }
    private static func isHexDigit(_ c: UInt16) -> Bool { isDigit(c) || (c >= 0x41 && c <= 0x46) || (c >= 0x61 && c <= 0x66) }
    private static func isIdentStart(_ c: UInt16) -> Bool { (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x5F }
    private static func isIdentCont(_ c: UInt16) -> Bool { isIdentStart(c) || isDigit(c) }
    private static func isPascalCase(_ w: String) -> Bool {
        guard let f = w.unicodeScalars.first, (0x41...0x5A).contains(f.value), w.count > 1 else { return false }
        return w.unicodeScalars.contains { (0x61...0x7A).contains($0.value) }
    }
    private static func isPunctuation(_ c: UInt16) -> Bool {
        switch c {
        case 0x21, 0x25, 0x26, 0x28...0x2F, 0x3A...0x3F, 0x5B, 0x5D, 0x5E, 0x7B...0x7E: return true
        default: return false
        }
    }
}
