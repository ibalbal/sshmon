import Foundation

/// Pure client-side defense-in-depth sanitizer for structured transcript display text.
/// Strips terminal escapes and control/bidi scalars *before* redacting credentials (preventing
/// scalar-smuggling bypasses), uses strictly bounded linear-time scanning (`<= 64 KiB` input cap),
/// and clamps UTF-8 output on Unicode scalar boundaries (`<= 4096` bytes by default).
public enum StructuredTranscriptSanitizer {
    public static let maxUTF8Bytes = 4_096
    public static let maxScanInputBytes = 64 * 1_024
    public static let redactedPlaceholder = "[REDACTED]"

    private static let ansiOSC = try? NSRegularExpression(
        pattern: #"\x1b\][^\x07\x1b]{0,4096}(?:\x07|\x1b\\)"#
    )
    private static let ansiCSI = try? NSRegularExpression(
        pattern: #"\x1b\[[0-9;?]{0,64}[ -/]{0,16}[@-~]"#
    )
    private static let urlCreds = try? NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9+.-])([a-z][a-z0-9+.-]{0,31}://)([^\s/@]+)@"#,
        options: [.caseInsensitive]
    )
    private static let bearerAuth = try? NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9])(bearer|basic)[ \t]+[A-Za-z0-9._~+/=-]{4,}"#,
        options: [.caseInsensitive]
    )
    private static let jwtToken = try? NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9_-])eyJ[A-Za-z0-9_-]{6,}\.[A-Za-z0-9_-]{6,}\.[A-Za-z0-9_-]{6,}(?![A-Za-z0-9_-])"#
    )
    private static let keyPrefix = try? NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9_-])(?:sk-(?:proj-|live-|test-|ant-)?[A-Za-z0-9_-]{10,}|(?:pk|rk)_(?:live|test)_[A-Za-z0-9_-]{10,}|gh[pousr]_[A-Za-z0-9]{12,}|github_pat_[A-Za-z0-9_]{16,}|glpat-[A-Za-z0-9_-]{12,}|xox[baprs]-[A-Za-z0-9-]{10,}|AKIA[0-9A-Z]{16}|AIza[0-9A-Za-z_-]{20,})(?![A-Za-z0-9_-])"#
    )
    private static let kvSecret = try? NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9_-])((?:[A-Za-z0-9_-]{0,64}[_-])?(?:password|passwd|pwd|secret[_-]?access[_-]?key|secret|token|api[_-]?key|access[_-]?key|access[_-]?token|refresh[_-]?token|client[_-]?secret|private[_-]?key|auth[_-]?token|session[_-]?key|signing[_-]?key|signing[_-]?secret))([ \t]*[:=][ \t]*)("[^"\r\n]*"|'[^'\r\n]*'|[^\s;,&|)]+)"#,
        options: [.caseInsensitive]
    )

    /// Inspects raw Unicode scalars *before* stripping to detect disallowed control or bidi scalars.
    public static func containsForbiddenControlScalars(_ raw: String, allowNewlines: Bool = false) -> Bool {
        raw.unicodeScalars.contains { isForbiddenControlScalar($0, allowNewlines: allowNewlines) }
    }

    /// Strips ANSI escapes and disallowed control/bidi scalars, redacts token & PEM patterns
    /// in bounded linear time, and clamps UTF-8 output to `min(maxBytes, maxUTF8Bytes)`.
    public static func sanitize(
        _ raw: String,
        preserveNewlines: Bool = false,
        maxBytes: Int = maxUTF8Bytes
    ) -> String {
        guard maxBytes > 0, !raw.isEmpty else { return "" }
        let bounded = clampUTF8(raw, maxBytes: maxScanInputBytes)
        let noANSI = stripANSI(bounded)
        // Strip control & bidi scalars first while temporarily preserving '\n' so both
        // scalar-smuggled secrets and multi-line truncated PEM bodies are caught accurately.
        let cleanedMultiline = stripControlScalars(noANSI, preserveNewlines: true)
        let pemScrubbed = redactPEMPrivateKeys(cleanedMultiline)
        let layoutNormalized = preserveNewlines
            ? pemScrubbed
            : pemScrubbed.replacingOccurrences(of: "\n", with: " ")
        let redacted = redactNonPEMTokens(layoutNormalized)
        return clampUTF8(redacted, maxBytes: min(maxBytes, maxUTF8Bytes))
    }

    /// Clamps `raw` so its UTF-8 encoding is at most `maxBytes` bytes without splitting a Unicode scalar.
    public static func clampUTF8(_ raw: String, maxBytes: Int = maxUTF8Bytes) -> String {
        guard maxBytes > 0 else { return "" }
        if raw.utf8.count <= maxBytes { return raw }
        var out = String.UnicodeScalarView()
        out.reserveCapacity(min(raw.unicodeScalars.count, maxBytes))
        var byteCount = 0
        for scalar in raw.unicodeScalars {
            let scalarBytes = scalar.utf8.count
            if byteCount + scalarBytes > maxBytes { break }
            out.append(scalar)
            byteCount += scalarBytes
        }
        return String(out)
    }

    /// Defense-in-depth credential and bearer-token redactor bounded to `maxScanInputBytes`.
    public static func redactTokens(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        let bounded = clampUTF8(raw, maxBytes: maxScanInputBytes)
        return redactNonPEMTokens(redactPEMPrivateKeys(bounded))
    }

    private static func redactNonPEMTokens(_ raw: String) -> String {
        var s = raw
        s = replace(urlCreds, in: s, template: "$1\(redactedPlaceholder)@")
        s = replace(bearerAuth, in: s, template: "$1 \(redactedPlaceholder)")
        s = replace(jwtToken, in: s, template: redactedPlaceholder)
        s = replace(keyPrefix, in: s, template: redactedPlaceholder)
        s = replace(kvSecret, in: s, template: "$1$2\(redactedPlaceholder)")
        return s
    }

    /// Single-pass O(N) PEM private key block redactor. Caches forward `BEGIN`/`END` searches so
    /// repeated `-----BEGIN PRIVATE KEY-----` headers without `END` never cause quadratic rescans,
    /// and scrubs following base64/metadata body lines when a PEM block is truncated without `END`.
    private static func redactPEMPrivateKeys(_ raw: String) -> String {
        let beginToken = "-----BEGIN "
        let endToken = "-----END "
        guard raw.contains(beginToken) else { return raw }

        var out = ""
        out.reserveCapacity(raw.count)
        var cursor = raw.startIndex
        var cachedNextEnd: Range<String.Index>?
        var endSearchCursor = raw.startIndex
        var noMoreEnds = false

        while cursor < raw.endIndex {
            guard let beginRange = raw.range(of: beginToken, options: .literal, range: cursor..<raw.endIndex) else {
                out.append(contentsOf: raw[cursor...])
                break
            }
            out.append(contentsOf: raw[cursor..<beginRange.lowerBound])

            guard let headerEnd = matchPrivateKeyMarkerEnd(in: raw, from: beginRange.upperBound) else {
                out.append(contentsOf: raw[beginRange])
                cursor = beginRange.upperBound
                continue
            }

            out.append(redactedPlaceholder)
            let nextBegin = raw.range(of: beginToken, options: .literal, range: headerEnd..<raw.endIndex)

            if !noMoreEnds && (cachedNextEnd == nil || cachedNextEnd!.lowerBound < headerEnd) {
                cachedNextEnd = nil
                var scanPos = max(endSearchCursor, headerEnd)
                while scanPos < raw.endIndex {
                    guard let candidate = raw.range(of: endToken, options: .literal, range: scanPos..<raw.endIndex) else {
                        endSearchCursor = raw.endIndex
                        noMoreEnds = true
                        break
                    }
                    if let endMarkerEnd = matchPrivateKeyMarkerEnd(in: raw, from: candidate.upperBound) {
                        cachedNextEnd = candidate.lowerBound..<endMarkerEnd
                        endSearchCursor = endMarkerEnd
                        break
                    }
                    scanPos = candidate.upperBound
                    endSearchCursor = scanPos
                }
            }

            if let endRange = cachedNextEnd,
               endRange.lowerBound >= headerEnd,
               nextBegin == nil || endRange.lowerBound < nextBegin!.lowerBound {
                cursor = endRange.upperBound
                continue
            }

            // Truncated PEM header (no matching END before next BEGIN or EOF):
            // consume inline non-whitespace attached to header plus following base64/metadata lines.
            let stopLimit = nextBegin?.lowerBound ?? raw.endIndex
            cursor = consumeTruncatedPEMBody(in: raw, from: headerEnd, limit: stopLimit)
        }
        return out
    }

    private static let privateKeySuffixUTF8 = Array("PRIVATE KEY-----".utf8)
    private static let maxPEMLabelBytes = 64

    /// Strictly O(1) bounded matcher inspecting at most `maxPEMLabelBytes` (64) label UTF-8 bytes
    /// plus the 16-byte `"PRIVATE KEY-----"` suffix, never scanning to EOF on newline-free input.
    private static func matchPrivateKeyMarkerEnd(
        in text: String,
        from labelStart: String.Index
    ) -> String.Index? {
        let utf8 = text.utf8
        let suffix = privateKeySuffixUTF8
        var pos = labelStart
        var labelBytes = 0
        while pos < utf8.endIndex && labelBytes <= maxPEMLabelBytes {
            let byte = utf8[pos]
            if byte == 0x50, utf8[pos...].starts(with: suffix) { // 'P'
                return utf8.index(pos, offsetBy: suffix.count)
            }
            guard labelBytes < maxPEMLabelBytes else { return nil }
            let valid = (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x30 && byte <= 0x39) || byte == 0x20
            if !valid { return nil }
            pos = utf8.index(after: pos)
            labelBytes += 1
        }
        return nil
    }

    private static func consumeTruncatedPEMBody(
        in text: String,
        from headerEnd: String.Index,
        limit: String.Index
    ) -> String.Index {
        var pos = headerEnd
        // Consume immediately attached non-whitespace on the header line (e.g. "KEY-----MIIE...").
        while pos < limit {
            let ch = text[pos]
            if ch == " " || ch == "\t" || ch == "\n" || ch == "\r" { break }
            pos = text.index(after: pos)
        }
        var probe = pos
        while probe < limit && (text[probe] == " " || text[probe] == "\t") {
            probe = text.index(after: probe)
        }
        guard probe < limit && text[probe] == "\n" else {
            return pos
        }
        var lineStart = text.index(after: probe)
        var consumedBodyLine = false
        var sawMetadataHeader = false
        while lineStart < limit {
            let lineEnd = text.utf8[lineStart..<limit].firstIndex(of: 0x0A) ?? limit
            let trimmed = text[lineStart..<lineEnd].trimmingCharacters(in: CharacterSet(charactersIn: " \t\r"))
            if trimmed.isEmpty {
                if sawMetadataHeader && !consumedBodyLine {
                    pos = lineEnd
                    lineStart = lineEnd < limit ? text.index(after: lineEnd) : limit
                    continue
                }
                break
            }
            if trimmed.hasPrefix("Proc-Type:") || trimmed.hasPrefix("DEK-Info:") {
                sawMetadataHeader = true
                pos = lineEnd
                lineStart = lineEnd < limit ? text.index(after: lineEnd) : limit
                continue
            }
            if isPEMBase64Line(trimmed, afterBodyLine: consumedBodyLine) {
                consumedBodyLine = true
                pos = lineEnd
                lineStart = lineEnd < limit ? text.index(after: lineEnd) : limit
                continue
            }
            break
        }
        return pos
    }

    private static func isPEMBase64Line(_ trimmed: String, afterBodyLine: Bool) -> Bool {
        let count = trimmed.utf8.count
        guard count >= 4, count <= 128 else { return false }
        var hasUpper = false
        var hasLower = false
        var hasDigit = false
        var hasBase64Symbol = false
        for b in trimmed.utf8 {
            if b >= 0x41 && b <= 0x5A { hasUpper = true }
            else if b >= 0x61 && b <= 0x7A { hasLower = true }
            else if b >= 0x30 && b <= 0x39 { hasDigit = true }
            else if b == 0x2B || b == 0x2F || b == 0x3D { hasBase64Symbol = true }
            else { return false }
        }
        if hasBase64Symbol || count >= 16 { return true }
        let classes = (hasUpper ? 1 : 0) + (hasLower ? 1 : 0) + (hasDigit ? 1 : 0)
        return afterBodyLine && classes >= 2
    }

    private static func stripANSI(_ raw: String) -> String {
        replace(ansiCSI, in: replace(ansiOSC, in: raw, template: ""), template: "")
    }

    private static func stripControlScalars(_ raw: String, preserveNewlines: Bool) -> String {
        var out = String.UnicodeScalarView()
        out.reserveCapacity(raw.unicodeScalars.count)
        var previousWasCR = false
        for scalar in raw.unicodeScalars {
            let v = scalar.value
            if v == 0x0D {
                out.append(preserveNewlines ? "\n" : " ")
                previousWasCR = true
                continue
            }
            if v == 0x0A {
                if previousWasCR {
                    previousWasCR = false
                    continue
                }
                out.append(preserveNewlines ? "\n" : " ")
                continue
            }
            previousWasCR = false
            if v == 0x09 {
                out.append(" ")
                continue
            }
            if v == 0x2028 || v == 0x2029 {
                if preserveNewlines { out.append("\n") }
                continue
            }
            if isForbiddenControlScalar(scalar, allowNewlines: preserveNewlines) {
                continue
            }
            out.append(scalar)
        }
        return String(out)
    }

    private static func isForbiddenControlScalar(_ scalar: Unicode.Scalar, allowNewlines: Bool) -> Bool {
        let v = scalar.value
        if v == 0x0A && allowNewlines { return false }
        if v < 0x20 || v == 0x7F { return true }
        if (0x80...0x9F).contains(v) { return true }
        if v == 0x2028 || v == 0x2029 { return true }
        if (0x202A...0x202E).contains(v) || (0x2066...0x2069).contains(v) { return true }
        return false
    }

    private static func replace(
        _ regex: NSRegularExpression?,
        in text: String,
        template: String
    ) -> String {
        guard let regex else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }
}
