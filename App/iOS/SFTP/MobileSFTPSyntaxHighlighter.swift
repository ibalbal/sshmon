import Foundation
import SwiftUI

/// Lightweight zero-dependency `AttributedString` syntax highlighter for iOS SFTP inline preview.
/// Single-pass linear character scanners enforce a strict `2048`-char per-line guard.
public enum MobileSFTPSyntaxHighlighter {
    public static let maxPreviewBytes: Int = 256 * 1024
    public static let maxHighlightedLineLength: Int = 2048
    public static let maxHighlightedLines: Int = 4000
    public static let maxJSONPrettyDepth: Int = 64
    public static let maxJSONPrettyOutputBytes: Int = maxPreviewBytes * 4

    public enum Language: String, Sendable, Equatable, CaseIterable {
        case json, markdown, swift, go, javascript, typescript, python, rust, shell, yaml, log, plainText

        public var badgeTitle: String {
            switch self {
            case .json: return "JSON"
            case .markdown: return "Markdown"
            case .swift: return "Swift"
            case .go: return "Go"
            case .javascript: return "JS"
            case .typescript: return "TS"
            case .python: return "Python"
            case .rust: return "Rust"
            case .shell: return "Shell"
            case .yaml: return "YAML"
            case .log: return "Log"
            case .plainText: return "Text"
            }
        }

        var supportsHashComments: Bool { self == .python || self == .shell || self == .yaml }
        var supportsSlashComments: Bool {
            self == .swift || self == .go || self == .javascript || self == .typescript || self == .rust
        }
        var supportsBacktickStrings: Bool {
            self == .go || self == .javascript || self == .typescript || self == .shell
        }
    }

    public enum DecodedPreview: Sendable, Equatable {
        case binary(byteCount: Int, totalBytes: UInt64?)
        case text(content: String, isTruncated: Bool, byteCount: Int, totalBytes: UInt64?)
    }

    public struct HighlightedDocument: Sendable {
        public let rawLines: [String]
        public let lines: [AttributedString]
        public let skippedLongLineCount: Int
    }

    struct Palette: Sendable {
        let plain, keyword, string, key, number, literal, comment: Color
        let type, attribute, heading, codeSpan, codeBg, link: Color
        let error, warn, info, matchBg: Color

        static func resolve(isDark: Bool) -> Palette {
            if isDark {
                return Palette(
                    plain: Color(red: 0.90, green: 0.93, blue: 0.96),
                    keyword: Color(red: 0.99, green: 0.49, blue: 0.67),
                    string: Color(red: 0.45, green: 0.87, blue: 0.60),
                    key: Color(red: 0.46, green: 0.77, blue: 0.99),
                    number: Color(red: 0.98, green: 0.76, blue: 0.36),
                    literal: Color(red: 0.77, green: 0.60, blue: 0.99),
                    comment: Color(red: 0.52, green: 0.57, blue: 0.64),
                    type: Color(red: 0.39, green: 0.86, blue: 0.87),
                    attribute: Color(red: 0.98, green: 0.64, blue: 0.42),
                    heading: Color(red: 0.46, green: 0.77, blue: 0.99),
                    codeSpan: Color(red: 0.98, green: 0.78, blue: 0.45),
                    codeBg: Color.white.opacity(0.08),
                    link: Color(red: 0.39, green: 0.86, blue: 0.87),
                    error: Color(red: 0.99, green: 0.45, blue: 0.45),
                    warn: Color(red: 0.98, green: 0.73, blue: 0.25),
                    info: Color(red: 0.38, green: 0.78, blue: 0.98),
                    matchBg: Color(red: 0.96, green: 0.68, blue: 0.12).opacity(0.35)
                )
            }
            return Palette(
                plain: Color(red: 0.10, green: 0.13, blue: 0.18),
                keyword: Color(red: 0.68, green: 0.11, blue: 0.42),
                string: Color(red: 0.08, green: 0.47, blue: 0.22),
                key: Color(red: 0.07, green: 0.35, blue: 0.72),
                number: Color(red: 0.68, green: 0.36, blue: 0.00),
                literal: Color(red: 0.44, green: 0.18, blue: 0.72),
                comment: Color(red: 0.41, green: 0.46, blue: 0.53),
                type: Color(red: 0.02, green: 0.44, blue: 0.53),
                attribute: Color(red: 0.68, green: 0.29, blue: 0.06),
                heading: Color(red: 0.07, green: 0.35, blue: 0.72),
                codeSpan: Color(red: 0.58, green: 0.28, blue: 0.04),
                codeBg: Color.black.opacity(0.06),
                link: Color(red: 0.02, green: 0.44, blue: 0.53),
                error: Color(red: 0.78, green: 0.14, blue: 0.14),
                warn: Color(red: 0.64, green: 0.36, blue: 0.00),
                info: Color(red: 0.02, green: 0.42, blue: 0.64),
                matchBg: Color(red: 0.96, green: 0.72, blue: 0.12).opacity(0.38)
            )
        }
    }

    public static func highlight(
        _ text: String,
        language: Language,
        isDark: Bool = true
    ) -> HighlightedDocument {
        let rawLines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let palette = Palette.resolve(isDark: isDark)
        var inCodeFence = false
        var skippedLong = 0
        var rendered: [AttributedString] = []
        rendered.reserveCapacity(rawLines.count)

        for (index, line) in rawLines.enumerated() {
            if line.count > maxHighlightedLineLength {
                skippedLong += 1
                rendered.append(plainLine(line, color: palette.plain))
            } else if index >= maxHighlightedLines {
                rendered.append(plainLine(line, color: palette.plain))
            } else {
                rendered.append(highlightLine(line, language: language, inCodeFence: &inCodeFence, palette: palette))
            }
        }
        return HighlightedDocument(rawLines: rawLines, lines: rendered, skippedLongLineCount: skippedLong)
    }

    public static func applySearchHighlight(
        to base: AttributedString,
        rawLine: String,
        query: String,
        isDark: Bool
    ) -> AttributedString {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, rawLine.count <= maxHighlightedLineLength else { return base }
        let bg = Palette.resolve(isDark: isDark).matchBg
        var result = base
        var cursor = rawLine.startIndex
        var count = 0
        while cursor < rawLine.endIndex,
              count < 24,
              let found = rawLine.range(of: trimmed, options: .caseInsensitive, range: cursor..<rawLine.endIndex) {
            if let attrRange = Range<AttributedString.Index>(found, in: result) {
                result[attrRange].backgroundColor = bg
            }
            cursor = found.upperBound
            count += 1
        }
        return result
    }

    static func plainLine(_ text: String, color: Color) -> AttributedString {
        var out = AttributedString(text)
        out.foregroundColor = color
        return out
    }

    static func append(
        _ chunk: Substring,
        to out: inout AttributedString,
        color: Color,
        bold: Bool = false,
        background: Color? = nil
    ) {
        guard !chunk.isEmpty else { return }
        var seg = AttributedString(chunk)
        seg.foregroundColor = color
        if bold { seg.inlinePresentationIntent = .stronglyEmphasized }
        if let background { seg.backgroundColor = background }
        out.append(seg)
    }

    private static func highlightLine(
        _ line: String,
        language: Language,
        inCodeFence: inout Bool,
        palette: Palette
    ) -> AttributedString {
        switch language {
        case .json: return highlightJSON(line, palette: palette)
        case .markdown: return highlightMarkdown(line, inCodeFence: &inCodeFence, palette: palette)
        case .yaml: return highlightYAML(line, palette: palette)
        case .log: return highlightLog(line, palette: palette)
        case .plainText: return plainLine(line, color: palette.plain)
        case .swift, .go, .javascript, .typescript, .python, .rust, .shell:
            return highlightCode(line, language: language, palette: palette)
        }
    }

    private static func highlightJSON(_ line: String, palette: Palette) -> AttributedString {
        var out = AttributedString()
        var idx = line.startIndex
        var plainStart = idx
        func flushPlain(upTo end: String.Index) {
            if plainStart < end {
                append(line[plainStart..<end], to: &out, color: palette.plain)
            }
        }
        while idx < line.endIndex {
            let ch = line[idx]
            if ch == "\"" {
                flushPlain(upTo: idx)
                let end = scanQuoted(in: line, from: idx, quote: "\"")
                var probe = end
                while probe < line.endIndex && (line[probe] == " " || line[probe] == "\t") {
                    probe = line.index(after: probe)
                }
                let isKey = probe < line.endIndex && line[probe] == ":"
                append(line[idx..<end], to: &out, color: isKey ? palette.key : palette.string)
                idx = end
                plainStart = end
            } else if ch == "-" || (ch.isASCII && ch.isNumber) {
                let end = scanNumber(in: line, from: idx)
                let isNumeric = end > line.index(after: idx) || ch.isNumber
                if isNumeric {
                    flushPlain(upTo: idx)
                    append(line[idx..<end], to: &out, color: palette.number)
                    plainStart = end
                }
                idx = end
            } else if ch.isASCII && ch.isLetter {
                let end = scanIdentifier(in: line, from: idx)
                let word = line[idx..<end]
                if word == "true" || word == "false" || word == "null" {
                    flushPlain(upTo: idx)
                    append(word, to: &out, color: palette.literal)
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

    private static func highlightMarkdown(
        _ line: String,
        inCodeFence: inout Bool,
        palette: Palette
    ) -> AttributedString {
        let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
        if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
            inCodeFence.toggle()
            var out = AttributedString()
            append(line[...], to: &out, color: palette.comment, bold: true, background: palette.codeBg)
            return out
        }
        if inCodeFence {
            var out = AttributedString()
            append(line[...], to: &out, color: palette.codeSpan, background: palette.codeBg)
            return out
        }
        if trimmed.first == "#" {
            let hashes = trimmed.prefix(while: { $0 == "#" })
            let rest = trimmed.dropFirst(hashes.count)
            if (1...6).contains(hashes.count) && (rest.isEmpty || rest.first == " ") {
                var out = AttributedString()
                append(line[...], to: &out, color: palette.heading, bold: true)
                return out
            }
        }
        if trimmed.hasPrefix(">") { return plainLine(line, color: palette.comment) }
        return highlightMarkdownInline(line, palette: palette)
    }
}
