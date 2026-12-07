import Foundation
import SwiftUI

// MARK: - Linear Single-Pass Line Scanners & Cached Language Keyword Tables

extension MobileSFTPSyntaxHighlighter {
    /// Strictly `O(N)` Markdown inline scanner coalescing contiguous plain characters
    /// and caching failed forward searches / next `]` index so pathological lines never go quadratic.
    static func highlightMarkdownInline(_ line: String, palette: Palette) -> AttributedString {
        var out = AttributedString()
        var idx = line.startIndex
        var plainStart = idx
        var noMoreBacktick = false
        var noMoreBold = false
        var noMoreBracket = false
        var noMoreParen = false
        var cachedCloseBracket: String.Index?

        func flushPlain(upTo end: String.Index) {
            if plainStart < end { append(line[plainStart..<end], to: &out, color: palette.plain) }
        }

        while idx < line.endIndex {
            let ch = line[idx]
            if ch == "`", !noMoreBacktick {
                let after = line.index(after: idx)
                if let close = line[after...].firstIndex(of: "`") {
                    flushPlain(upTo: idx)
                    let end = line.index(after: close)
                    append(line[idx..<end], to: &out, color: palette.codeSpan, background: palette.codeBg)
                    idx = end; plainStart = end
                    continue
                }
                noMoreBacktick = true
            } else if ch == "*", !noMoreBold, line[idx...].hasPrefix("**") {
                let after = line.index(idx, offsetBy: 2)
                if let close = line[after...].range(of: "**") {
                    flushPlain(upTo: idx)
                    append(line[idx..<close.upperBound], to: &out, color: palette.plain, bold: true)
                    idx = close.upperBound; plainStart = close.upperBound
                    continue
                }
                noMoreBold = true
            } else if ch == "[", !noMoreBracket, !noMoreParen {
                let after = line.index(after: idx)
                let closeBracket: String.Index?
                if let cached = cachedCloseBracket, cached >= after {
                    closeBracket = cached
                } else {
                    closeBracket = line[after...].firstIndex(of: "]")
                    cachedCloseBracket = closeBracket
                    if closeBracket == nil { noMoreBracket = true }
                }
                if let closeBracket {
                    let afterBracket = line.index(after: closeBracket)
                    if afterBracket < line.endIndex, line[afterBracket] == "(" {
                        let afterParen = line.index(after: afterBracket)
                        if let closeParen = line[afterParen...].firstIndex(of: ")") {
                            flushPlain(upTo: idx)
                            let end = line.index(after: closeParen)
                            append(line[idx...closeBracket], to: &out, color: palette.link, bold: true)
                            append(line[afterBracket..<end], to: &out, color: palette.comment)
                            idx = end; plainStart = end
                            continue
                        }
                        noMoreParen = true
                    }
                }
            }
            idx = line.index(after: idx)
        }
        flushPlain(upTo: line.endIndex)
        return out
    }

    static func highlightYAML(_ line: String, palette: Palette) -> AttributedString {
        let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
        if trimmed.hasPrefix("#") { return plainLine(line, color: palette.comment) }
        if let colon = line.firstIndex(of: ":") {
            let next = line.index(after: colon)
            let isMapping = next == line.endIndex || line[next] == " " || line[next] == "\t"
            if isMapping && !line[..<colon].contains("\"") && !line[..<colon].contains("'") {
                var out = AttributedString()
                append(line[..<colon], to: &out, color: palette.key)
                append(line[colon..<next], to: &out, color: palette.plain)
                if next < line.endIndex {
                    out.append(highlightCode(String(line[next...]), language: .yaml, palette: palette))
                }
                return out
            }
        }
        return highlightCode(line, language: .yaml, palette: palette)
    }

    static func highlightLog(_ line: String, palette: Palette) -> AttributedString {
        let upper = line.uppercased()
        if upper.contains("ERROR") || upper.contains("FATAL") || upper.contains("PANIC") {
            return plainLine(line, color: palette.error)
        }
        if upper.contains("WARN") { return plainLine(line, color: palette.warn) }
        if upper.contains("INFO") { return plainLine(line, color: palette.info) }
        if upper.contains("DEBUG") || upper.contains("TRACE") { return plainLine(line, color: palette.comment) }
        return plainLine(line, color: palette.plain)
    }

    static func highlightCode(_ line: String, language: Language, palette: Palette) -> AttributedString {
        let keywords = keywordSet(for: language)
        var out = AttributedString()
        var idx = line.startIndex
        var plainStart = idx
        func flushPlain(upTo end: String.Index) {
            if plainStart < end { append(line[plainStart..<end], to: &out, color: palette.plain) }
        }
        while idx < line.endIndex {
            let ch = line[idx]
            if language.supportsSlashComments && ch == "/" && line[idx...].hasPrefix("//") {
                flushPlain(upTo: idx)
                append(line[idx...], to: &out, color: palette.comment)
                plainStart = line.endIndex
                break
            }
            if language.supportsHashComments && ch == "#" {
                flushPlain(upTo: idx)
                append(line[idx...], to: &out, color: palette.comment)
                plainStart = line.endIndex
                break
            }
            if ch == "\"" || ch == "'" || (ch == "`" && language.supportsBacktickStrings) {
                flushPlain(upTo: idx)
                let end = scanQuoted(in: line, from: idx, quote: ch)
                append(line[idx..<end], to: &out, color: palette.string)
                idx = end; plainStart = end
            } else if ch == "@" && (language == .swift || language == .python || language == .typescript) {
                flushPlain(upTo: idx)
                let next = line.index(after: idx)
                let end = next < line.endIndex ? scanIdentifier(in: line, from: next) : next
                append(line[idx..<end], to: &out, color: palette.attribute)
                idx = end; plainStart = end
            } else if ch.isASCII && ch.isNumber {
                flushPlain(upTo: idx)
                let end = scanNumber(in: line, from: idx)
                append(line[idx..<end], to: &out, color: palette.number)
                idx = end; plainStart = end
            } else if ch == "_" || (ch.isASCII && ch.isLetter) {
                let end = scanIdentifier(in: line, from: idx)
                let word = String(line[idx..<end])
                if keywords.contains(word) {
                    flushPlain(upTo: idx)
                    append(line[idx..<end], to: &out, color: palette.keyword, bold: true)
                    plainStart = end
                } else if literals.contains(word) {
                    flushPlain(upTo: idx)
                    append(line[idx..<end], to: &out, color: palette.literal)
                    plainStart = end
                } else if let first = word.first, first.isUppercase, word.count > 1,
                          language == .swift || language == .go || language == .typescript || language == .rust {
                    flushPlain(upTo: idx)
                    append(line[idx..<end], to: &out, color: palette.type)
                    plainStart = end
                }
                idx = end
            } else {
                idx = line.index(after: idx)
            }
        }
        flushPlain(upTo: line.endIndex)
        return out
    }

    static func scanQuoted(in line: String, from start: String.Index, quote: Character) -> String.Index {
        var idx = line.index(after: start)
        var escaped = false
        while idx < line.endIndex {
            let ch = line[idx]
            idx = line.index(after: idx)
            if escaped { escaped = false }
            else if ch == "\\" && quote != "`" { escaped = true }
            else if ch == quote { break }
        }
        return idx
    }

    static func scanNumber(in line: String, from start: String.Index) -> String.Index {
        var idx = line.index(after: start)
        while idx < line.endIndex {
            let ch = line[idx]
            if ch.isASCII && (ch.isHexDigit || ch == "." || ch == "_" || ch == "x" || ch == "X" || ch == "e" || ch == "E") {
                idx = line.index(after: idx)
            } else { break }
        }
        return idx
    }

    static func scanIdentifier(in line: String, from start: String.Index) -> String.Index {
        var idx = start
        while idx < line.endIndex {
            let ch = line[idx]
            if ch == "_" || (ch.isASCII && (ch.isLetter || ch.isNumber)) {
                idx = line.index(after: idx)
            } else { break }
        }
        return idx
    }

    private static let literals: Set<String> = [
        "true", "false", "nil", "null", "None", "True", "False", "undefined", "yes", "no",
    ]
    private static let swiftKeywords: Set<String> = [
        "import", "struct", "class", "enum", "actor", "protocol", "extension", "func", "let", "var",
        "if", "else", "guard", "switch", "case", "default", "for", "while", "return", "throw", "throws",
        "try", "catch", "async", "await", "public", "private", "internal", "fileprivate", "static",
        "final", "defer", "in", "where", "init", "some", "any", "nonisolated", "self", "Self",
    ]
    private static let goKeywords: Set<String> = [
        "package", "import", "func", "type", "struct", "interface", "map", "chan", "var", "const",
        "if", "else", "switch", "case", "default", "for", "range", "return", "go", "defer", "select",
        "break", "continue", "fallthrough", "error", "string", "int", "bool", "byte",
    ]
    private static let jsKeywords: Set<String> = [
        "import", "export", "from", "default", "function", "const", "let", "var", "class", "interface",
        "type", "enum", "extends", "implements", "if", "else", "switch", "case", "for", "while", "of",
        "in", "return", "throw", "try", "catch", "finally", "async", "await", "new", "typeof", "readonly",
    ]
    private static let pythonKeywords: Set<String> = [
        "import", "from", "as", "def", "class", "if", "elif", "else", "for", "while", "in", "not",
        "and", "or", "return", "yield", "raise", "try", "except", "finally", "with", "async", "await",
        "pass", "break", "continue", "lambda", "self",
    ]
    private static let rustKeywords: Set<String> = [
        "use", "mod", "pub", "fn", "struct", "enum", "trait", "impl", "let", "mut", "const", "static",
        "if", "else", "match", "for", "while", "loop", "in", "return", "async", "await", "move",
        "where", "type", "unsafe", "ref", "self", "Self",
    ]
    private static let shellKeywords: Set<String> = [
        "if", "then", "else", "elif", "fi", "for", "while", "do", "done", "case", "esac", "in",
        "function", "local", "export", "return", "exit", "set", "unset", "readonly", "echo", "cd",
    ]

    private static func keywordSet(for language: Language) -> Set<String> {
        switch language {
        case .swift: return swiftKeywords
        case .go: return goKeywords
        case .javascript, .typescript: return jsKeywords
        case .python: return pythonKeywords
        case .rust: return rustKeywords
        case .shell: return shellKeywords
        case .yaml, .json, .markdown, .log, .plainText: return []
        }
    }
}
