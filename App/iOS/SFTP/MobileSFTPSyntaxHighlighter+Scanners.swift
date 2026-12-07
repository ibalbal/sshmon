import Foundation
import SwiftUI

// MARK: - Linear Single-Pass Line Scanners & Language Keyword Tables

extension MobileSFTPSyntaxHighlighter {
    static func highlightMarkdownInline(_ line: String, palette: Palette) -> AttributedString {
        var out = AttributedString()
        var idx = line.startIndex
        while idx < line.endIndex {
            let ch = line[idx]
            if ch == "`",
               let close = line[line.index(after: idx)...].firstIndex(of: "`") {
                let end = line.index(after: close)
                append(line[idx..<end], to: &out, color: palette.codeSpan, background: palette.codeBg)
                idx = end
                continue
            }
            if ch == "*", line[idx...].hasPrefix("**"),
               let close = line[line.index(idx, offsetBy: 2)...].range(of: "**") {
                append(line[idx..<close.upperBound], to: &out, color: palette.plain, bold: true)
                idx = close.upperBound
                continue
            }
            if ch == "[",
               let closeBracket = line[line.index(after: idx)...].firstIndex(of: "]"),
               line.index(after: closeBracket) < line.endIndex,
               line[line.index(after: closeBracket)] == "(",
               let closeParen = line[line.index(closeBracket, offsetBy: 2)...].firstIndex(of: ")") {
                let end = line.index(after: closeParen)
                append(line[idx...closeBracket], to: &out, color: palette.link, bold: true)
                append(line[line.index(after: closeBracket)..<end], to: &out, color: palette.comment)
                idx = end
                continue
            }
            let next = line.index(after: idx)
            append(line[idx..<next], to: &out, color: palette.plain)
            idx = next
        }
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
        while idx < line.endIndex {
            let ch = line[idx]
            if language.supportsSlashComments && ch == "/" && line[idx...].hasPrefix("//") {
                append(line[idx...], to: &out, color: palette.comment)
                break
            }
            if language.supportsHashComments && ch == "#" {
                append(line[idx...], to: &out, color: palette.comment)
                break
            }
            if ch == "\"" || ch == "'" || (ch == "`" && language.supportsBacktickStrings) {
                let end = scanQuoted(in: line, from: idx, quote: ch)
                append(line[idx..<end], to: &out, color: palette.string)
                idx = end
            } else if ch == "@" && (language == .swift || language == .python || language == .typescript) {
                let next = line.index(after: idx)
                let end = next < line.endIndex ? scanIdentifier(in: line, from: next) : next
                append(line[idx..<end], to: &out, color: palette.attribute)
                idx = end
            } else if ch.isASCII && ch.isNumber {
                let end = scanNumber(in: line, from: idx)
                append(line[idx..<end], to: &out, color: palette.number)
                idx = end
            } else if ch == "_" || (ch.isASCII && ch.isLetter) {
                let end = scanIdentifier(in: line, from: idx)
                let word = String(line[idx..<end])
                if keywords.contains(word) {
                    append(line[idx..<end], to: &out, color: palette.keyword, bold: true)
                } else if literals.contains(word) {
                    append(line[idx..<end], to: &out, color: palette.literal)
                } else if let first = word.first, first.isUppercase, word.count > 1,
                          language == .swift || language == .go || language == .typescript || language == .rust {
                    append(line[idx..<end], to: &out, color: palette.type)
                } else {
                    append(line[idx..<end], to: &out, color: palette.plain)
                }
                idx = end
            } else {
                let next = line.index(after: idx)
                append(line[idx..<next], to: &out, color: palette.plain)
                idx = next
            }
        }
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

    private static func keywordSet(for language: Language) -> Set<String> {
        switch language {
        case .swift:
            return ["import", "struct", "class", "enum", "actor", "protocol", "extension", "func", "let", "var",
                    "if", "else", "guard", "switch", "case", "default", "for", "while", "return", "throw", "throws",
                    "try", "catch", "async", "await", "public", "private", "internal", "fileprivate", "static",
                    "final", "defer", "in", "where", "init", "some", "any", "nonisolated", "self", "Self"]
        case .go:
            return ["package", "import", "func", "type", "struct", "interface", "map", "chan", "var", "const",
                    "if", "else", "switch", "case", "default", "for", "range", "return", "go", "defer", "select",
                    "break", "continue", "fallthrough", "error", "string", "int", "bool", "byte"]
        case .javascript, .typescript:
            return ["import", "export", "from", "default", "function", "const", "let", "var", "class", "interface",
                    "type", "enum", "extends", "implements", "if", "else", "switch", "case", "for", "while", "of",
                    "in", "return", "throw", "try", "catch", "finally", "async", "await", "new", "typeof", "readonly"]
        case .python:
            return ["import", "from", "as", "def", "class", "if", "elif", "else", "for", "while", "in", "not",
                    "and", "or", "return", "yield", "raise", "try", "except", "finally", "with", "async", "await",
                    "pass", "break", "continue", "lambda", "self"]
        case .rust:
            return ["use", "mod", "pub", "fn", "struct", "enum", "trait", "impl", "let", "mut", "const", "static",
                    "if", "else", "match", "for", "while", "loop", "in", "return", "async", "await", "move",
                    "where", "type", "unsafe", "ref", "self", "Self"]
        case .shell:
            return ["if", "then", "else", "elif", "fi", "for", "while", "do", "done", "case", "esac", "in",
                    "function", "local", "export", "return", "exit", "set", "unset", "readonly", "echo", "cd"]
        case .yaml, .json, .markdown, .log, .plainText:
            return []
        }
    }
}
