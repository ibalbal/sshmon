import Foundation

// MARK: - Language Detection, Binary Guard, JSON Pretty-Print & Secret Redaction

extension MobileSFTPSyntaxHighlighter {
    private static let inlinePreviewNames: Set<String> = [
        "dockerfile", "makefile", "procfile", "gemfile", "podfile", "rakefile",
        "readme", "license", "changelog", "notice", "authors", "vagrantfile",
        ".env", ".gitignore", ".gitattributes", ".dockerignore", ".editorconfig",
        ".zshrc", ".bashrc", ".profile", ".vimrc", ".npmrc",
    ]

    private static let inlinePreviewExtensions: Set<String> = [
        "json", "jsonc", "geojson", "xcstrings", "md", "markdown", "mdx",
        "swift", "go", "js", "mjs", "cjs", "jsx", "ts", "mts", "cts", "tsx",
        "py", "pyi", "rs", "sh", "bash", "zsh", "fish",
        "yaml", "yml", "toml", "ini", "conf", "cfg", "properties", "env",
        "log", "txt", "csv", "tsv", "xml", "plist", "html", "htm", "css", "scss",
        "sql", "c", "h", "cpp", "hpp", "cc", "m", "mm", "java", "kt", "kts",
        "rb", "php", "lua", "zig", "tf", "hcl", "proto", "graphql", "diff", "patch",
        "xcconfig", "entitlements", "mod", "sum", "lock",
    ]

    private static let pemBeginRegex = try! NSRegularExpression(
        pattern: #"-----BEGIN (?:[A-Z0-9 ]{1,32} )?PRIVATE KEY-----"#
    )
    private static let pemEndRegex = try! NSRegularExpression(
        pattern: #"-----END (?:[A-Z0-9 ]{1,32} )?PRIVATE KEY-----"#
    )
    private static let redactionRules: [(NSRegularExpression, String)] = [
        (try! NSRegularExpression(
            pattern: #"\bBearer[ \t]+[A-Za-z0-9._\-+/=]{8,}"#,
            options: [.caseInsensitive]
        ), "Bearer [REDACTED]"),
        (try! NSRegularExpression(
            pattern: #"\b(?:sk-(?:proj-|live-|test-)?[A-Za-z0-9_\-]{12,}|gh[pousr]_[A-Za-z0-9]{16,}|github_pat_[A-Za-z0-9_]{20,}|glpat-[A-Za-z0-9_\-]{12,}|AKIA[0-9A-Z]{16}|xox[baprs]-[A-Za-z0-9\-]{10,})\b"#
        ), "[REDACTED_TOKEN]"),
        (try! NSRegularExpression(
            pattern: #"(["']?(?:password|passwd|secret|api[_-]?key|access[_-]?token|refresh[_-]?token|private[_-]?key|client[_-]?secret)["']?[ \t]*[:=][ \t]*)"[^"\r\n]{6,}""#,
            options: [.caseInsensitive]
        ), "$1\"[REDACTED]\""),
        (try! NSRegularExpression(
            pattern: #"(["']?(?:password|passwd|secret|api[_-]?key|access[_-]?token|refresh[_-]?token|private[_-]?key|client[_-]?secret)["']?[ \t]*[:=][ \t]*)'[^'\r\n]{6,}'"#,
            options: [.caseInsensitive]
        ), "$1'[REDACTED]'"),
        (try! NSRegularExpression(
            pattern: #"(["']?(?:password|passwd|secret|api[_-]?key|access[_-]?token|refresh[_-]?token|private[_-]?key|client[_-]?secret)["']?[ \t]*[:=][ \t]*)([^\s"',;}{&#)\]]{6,})"#,
            options: [.caseInsensitive]
        ), "$1[REDACTED]"),
    ]

    public static func detect(fileName: String) -> Language {
        let lowerName = (fileName as NSString).lastPathComponent.lowercased()
        switch (lowerName as NSString).pathExtension {
        case "json", "jsonc", "geojson", "xcstrings": return .json
        case "md", "markdown", "mdx": return .markdown
        case "swift": return .swift
        case "go": return .go
        case "js", "mjs", "cjs", "jsx": return .javascript
        case "ts", "mts", "cts", "tsx": return .typescript
        case "py", "pyi": return .python
        case "rs": return .rust
        case "sh", "bash", "zsh", "fish": return .shell
        case "yaml", "yml": return .yaml
        case "log": return .log
        default:
            return [".zshrc", ".bashrc", ".profile", "dockerfile", "makefile"].contains(lowerName) ? .shell : .plainText
        }
    }

    public static func supportsInlinePreview(fileName: String) -> Bool {
        let lower = (fileName as NSString).lastPathComponent.lowercased()
        if inlinePreviewNames.contains(lower) || lower.hasPrefix(".env.") { return true }
        let ext = (lower as NSString).pathExtension
        return !ext.isEmpty && inlinePreviewExtensions.contains(ext)
    }

    /// Detects binary payloads (magic headers, NUL bytes, excessive control chars, invalid UTF-8)
    /// while trimming an incomplete trailing UTF-8 scalar caused by bounded chunk truncation.
    public static func isLikelyBinary(_ data: Data) -> Bool {
        if data.isEmpty { return false }
        let sample = data.prefix(min(data.count, 8192))
        let bytes = Array(sample)
        if hasBinaryMagicHeader(bytes) { return true }
        var suspicious = 0
        for byte in bytes {
            if byte == 0x00 { return true }
            if byte == 0x7F || (byte < 0x20 && byte != 0x09 && byte != 0x0A && byte != 0x0D && byte != 0x0C && byte != 0x1B) {
                suspicious += 1
            }
        }
        if suspicious * 10 > bytes.count { return true }
        return String(data: trimIncompleteTrailingUTF8(sample), encoding: .utf8) == nil
    }

    public static func decodePreview(_ data: Data, totalSize: UInt64?, truncated: Bool) -> DecodedPreview {
        let capped = data.count > maxPreviewBytes ? data.prefix(maxPreviewBytes) : data[...]
        let effectiveTruncated = truncated || data.count > maxPreviewBytes
            || (totalSize.map { $0 > UInt64(capped.count) } ?? false)
        let rawSlice = Data(capped)
        if isLikelyBinary(rawSlice) { return .binary(byteCount: rawSlice.count, totalBytes: totalSize) }
        let safeUTF8 = effectiveTruncated ? trimIncompleteTrailingUTF8(rawSlice) : rawSlice
        guard let decoded = String(data: safeUTF8, encoding: .utf8) else {
            return .binary(byteCount: rawSlice.count, totalBytes: totalSize)
        }
        let normalized = decoded.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        return .text(content: normalized, isTruncated: effectiveTruncated, byteCount: rawSlice.count, totalBytes: totalSize)
    }

    /// Fast linear `O(N)` pre-check guarding nesting depth (`<= 64`) and estimated formatted output (`<= 1 MiB`)
    /// so deeply nested compact JSON cannot cause transient memory amplification in `JSONSerialization`.
    public static func isWithinJSONPrettyPrintBudget(_ data: Data) -> Bool {
        guard !data.isEmpty, data.count <= maxPreviewBytes else { return false }
        var firstByte: UInt8?
        var depth = 0
        var inString = false
        var escaped = false
        var estimatedBytes = data.count
        for byte in data {
            if firstByte == nil {
                if byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D { continue }
                guard byte == 0x7B || byte == 0x5B else { return false } // `{` or `[`
                firstByte = byte
            }
            if inString {
                if escaped { escaped = false }
                else if byte == 0x5C { escaped = true }
                else if byte == 0x22 { inString = false }
                continue
            }
            switch byte {
            case 0x22: inString = true
            case 0x7B, 0x5B: // `{`, `[`
                depth += 1
                if depth > maxJSONPrettyDepth { return false }
                estimatedBytes += depth * 2 + 2
                if estimatedBytes > maxJSONPrettyOutputBytes { return false }
            case 0x7D, 0x5D: // `}`, `]`
                depth = max(0, depth - 1)
                estimatedBytes += depth * 2 + 2
                if estimatedBytes > maxJSONPrettyOutputBytes { return false }
            case 0x2C: // `,`
                estimatedBytes += depth * 2 + 2
                if estimatedBytes > maxJSONPrettyOutputBytes { return false }
            default: break
            }
        }
        return firstByte != nil && !inString && depth == 0
    }

    /// Pretty-prints valid JSON objects or arrays within depth/size budgets. Safe to run off `@MainActor`.
    public static func prettyPrintJSON(_ text: String) -> String? {
        guard text.utf8.count <= maxPreviewBytes,
              let data = text.data(using: .utf8),
              isWithinJSONPrettyPrintBudget(data),
              let object = try? JSONSerialization.jsonObject(with: data, options: []),
              JSONSerialization.isValidJSONObject(object),
              let formatted = try? JSONSerialization.data(
                  withJSONObject: object,
                  options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
              ),
              formatted.count <= maxJSONPrettyOutputBytes else {
            return nil
        }
        return String(data: formatted, encoding: .utf8)
    }

    /// Linear-time secret redaction covering closed & truncated PEM private keys (incl. PKCS#8),
    /// Bearer tokens (same-line only), API tokens, and single/double-quoted or unquoted key assignments.
    public static func redactSecrets(in text: String) -> String {
        var result = scrubPEMPrivateKeys(in: text)
        for (regex, template) in redactionRules {
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = regex.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: template)
        }
        return result
    }

    private static func scrubPEMPrivateKeys(in text: String) -> String {
        let ns = text as NSString
        let totalLen = ns.length
        guard totalLen > 0 else { return text }
        var output = ""
        var cursor = 0
        var mutated = false
        while cursor < totalLen {
            let searchRange = NSRange(location: cursor, length: totalLen - cursor)
            guard let beginMatch = pemBeginRegex.firstMatch(in: text, options: [], range: searchRange) else {
                if mutated { output += ns.substring(with: searchRange) }
                break
            }
            mutated = true
            if beginMatch.range.location > cursor {
                output += ns.substring(with: NSRange(location: cursor, length: beginMatch.range.location - cursor))
            }
            output += "[REDACTED_PRIVATE_KEY]"
            let afterBegin = NSMaxRange(beginMatch.range)
            if afterBegin >= totalLen { break }
            let tailRange = NSRange(location: afterBegin, length: totalLen - afterBegin)
            if let endMatch = pemEndRegex.firstMatch(in: text, options: [], range: tailRange) {
                cursor = NSMaxRange(endMatch.range)
            } else {
                // Truncated/unterminated PEM block: redact through EOF in O(1) without quadratic rescan.
                break
            }
        }
        return mutated ? output : text
    }

    private static func hasBinaryMagicHeader(_ bytes: [UInt8]) -> Bool {
        let prefixes: [[UInt8]] = [
            [0x89, 0x50, 0x4E, 0x47], [0xFF, 0xD8, 0xFF], [0x47, 0x49, 0x46, 0x38],
            [0x25, 0x50, 0x44, 0x46], [0x50, 0x4B, 0x03, 0x04], [0x1F, 0x8B],
            [0x7F, 0x45, 0x4C, 0x46], [0xCF, 0xFA, 0xED, 0xFE], [0xFE, 0xED, 0xFA, 0xCF],
            [0xCA, 0xFE, 0xBA, 0xBE],
        ]
        return prefixes.contains { bytes.starts(with: $0) }
    }

    private static func trimIncompleteTrailingUTF8(_ data: Data) -> Data {
        guard !data.isEmpty else { return data }
        var contCount = 0
        var pos = data.count - 1
        while contCount < 3 && pos >= 0 {
            let b = data[data.index(data.startIndex, offsetBy: pos)]
            if (b & 0xC0) == 0x80 { contCount += 1; pos -= 1 } else { break }
        }
        guard pos >= 0 else { return data }
        let lead = data[data.index(data.startIndex, offsetBy: pos)]
        let expected: Int
        if lead < 0x80 { expected = 0 }
        else if (0xC2...0xDF).contains(lead) { expected = 1 }
        else if (0xE0...0xEF).contains(lead) { expected = 2 }
        else if (0xF0...0xF4).contains(lead) { expected = 3 }
        else { return data }
        return contCount < expected ? data.prefix(pos) : data
    }
}
