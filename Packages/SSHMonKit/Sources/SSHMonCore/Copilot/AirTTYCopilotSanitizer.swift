import Foundation

/// ANSI escape stripping, secret redaction, password-mode guard, and fallback shell prompt edit-line parser.
/// Ensures runtime `<|airtty:v1|>` packets and ephemeral trajectories never expose credentials.
public enum AirTTYCopilotSanitizer {
    public static let redactedPlaceholder = "[REDACTED]"

    private static let ansiOSCRegex = try! NSRegularExpression(pattern: #"\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)"#)
    private static let ansiCSIRegex = try! NSRegularExpression(pattern: #"\x1b\[[0-?]*[ -/]*[@-~]"#)
    private static let ansiOtherRegex = try! NSRegularExpression(pattern: #"\x1b[@-Z\\-_]"#)
    private static let controlCharsRegex = try! NSRegularExpression(pattern: #"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]"#)

    private static let privateKeyBlockRegex = try! NSRegularExpression(
        pattern: #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----"#
    )
    private static let urlCredentialRegex = try! NSRegularExpression(
        pattern: #"(https?|postgres|postgresql|mysql|redis|mongodb|amqp|amqps|ssh|sftp)://([^:/@\s]+):([^@\s]+)@"#,
        options: [.caseInsensitive]
    )
    private static let secretKeyValueRegex = try! NSRegularExpression(
        pattern: #"((?:--)?[A-Za-z0-9_.-]*(?:password|passwd|pwd|secret|token|api[_-]?key|access[_-]?key|private[_-]?key|client[_-]?secret|auth[_-]?token|authorization|credentials?|session[_-]?key)[A-Za-z0-9_.-]*)(\s*[:=]\s*)(?:Bearer\s+)?(?:'[^']*'|\"[^\"]*\"|[^\s,;|&]+)"#,
        options: [.caseInsensitive]
    )
    private static let secretFlagSpaceArgRegex = try! NSRegularExpression(
        pattern: #"(--(?:password|passwd|token|secret|api-key|apikey|access-key|private-key|client-secret|auth-token))(\s+)(?:'[^']*'|\"[^\"]*\"|[^\s,;|&]+)"#,
        options: [.caseInsensitive]
    )
    private static let cliCompactCredentialRegex = try! NSRegularExpression(
        pattern: #"(\b(?:mysql|mariadb|mysqldump)\b[^\n]*?\s-p)([^\s;|&]+)|(\bredis-cli\b[^\n]*?\s-a\s+)(?:'[^']*'|\"[^\"]*\"|[^\s;|&]+)|(\bcurl\b[^\n]*?\s(?:-u|--user)\s*)(?:'[^']*'|\"[^\"]*\"|[^\s;|&]+)"#
    )
    private static let knownTokenRegexes: [NSRegularExpression] = [
        try! NSRegularExpression(pattern: #"\b(?:sk|pk|rk)-(?:proj-|live-|test-|ant-[A-Za-z0-9-]+-)?[A-Za-z0-9_-]{16,}\b"#),
        try! NSRegularExpression(pattern: #"\b(?:sk|pk|rk)_(?:live_|test_)?[A-Za-z0-9_-]{16,}\b"#),
        try! NSRegularExpression(pattern: #"\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{16,}\b"#),
        try! NSRegularExpression(pattern: #"\bgithub_pat_[A-Za-z0-9_]{20,}\b"#),
        try! NSRegularExpression(pattern: #"\bAIza[0-9A-Za-z_-]{20,}\b"#),
        try! NSRegularExpression(pattern: #"\b(?:AKIA|ASIA)[0-9A-Z]{16}\b"#),
        try! NSRegularExpression(pattern: #"\bxox[baprs]-[A-Za-z0-9-]{16,}\b"#),
        try! NSRegularExpression(pattern: #"\bglpat-[A-Za-z0-9_-]{16,}\b"#),
        try! NSRegularExpression(pattern: #"\b(?:npm|hf)_[A-Za-z0-9]{20,}\b"#),
        try! NSRegularExpression(pattern: #"\b(?:eyJ[A-Za-z0-9_-]{10,}\.){2}[A-Za-z0-9_-]{10,}\b"#),
        try! NSRegularExpression(pattern: #"\bbearer\s+[A-Za-z0-9._\-]{16,}"#, options: [.caseInsensitive]),
    ]
    private static let passwordPromptRegex = try! NSRegularExpression(
        pattern: #"(?:\[sudo\]\s*password|password(?:\s+for\s+[^\s:]+)?\s*:|enter\s+passphrase|passphrase\s+for\s+key|verification\s+code\s*:|one-time\s+password|enter\s+pin\s*:|\botp\s*:)"#,
        options: [.caseInsensitive]
    )
    private static let shellPromptMarkerRegex = try! NSRegularExpression(
        pattern: #"(?:^|\s)(?:[%$#❯➜›λ])\s"#
    )

    public static func stripANSI(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        var work = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        work = replaceAll(ansiOSCRegex, in: work, withTemplate: "")
        work = replaceAll(ansiCSIRegex, in: work, withTemplate: "")
        work = replaceAll(ansiOtherRegex, in: work, withTemplate: "")
        work = replaceAll(controlCharsRegex, in: work, withTemplate: "")
        return work
    }

    public static func redactSecrets(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        var work = replaceAll(privateKeyBlockRegex, in: text, withTemplate: redactedPlaceholder)
        work = replaceAll(urlCredentialRegex, in: work, withTemplate: "$1://$2:\(redactedPlaceholder)@")
        work = replaceAll(secretKeyValueRegex, in: work, withTemplate: "$1$2\(redactedPlaceholder)")
        work = replaceAll(secretFlagSpaceArgRegex, in: work, withTemplate: "$1$2\(redactedPlaceholder)")
        work = replaceAll(cliCompactCredentialRegex, in: work, withTemplate: "$1$3$4\(redactedPlaceholder)")
        for rx in knownTokenRegexes {
            work = replaceAll(rx, in: work, withTemplate: redactedPlaceholder)
        }
        return work
    }

    public static func sanitizeText(_ text: String) -> String {
        redactSecrets(stripANSI(text))
    }

    public static func sanitizeLines(_ text: String, maxLines: Int = 6, maxChars: Int = 160) -> [String] {
        guard maxLines > 0, maxChars > 0 else { return [] }
        let cleaned = sanitizeText(text)
        let nonEmpty = cleaned
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                var s = String(line)
                while let last = s.last, last == " " || last == "\t" { s.removeLast() }
                return s
            }
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let tail = nonEmpty.suffix(maxLines)
        return tail.map { $0.count <= maxChars ? $0 : String($0.prefix(maxChars)) }
    }

    public static func isPasswordOrSecretPrompt(
        visibleLines: [String],
        cursorPrefix: String,
        cursorRow: Int? = nil
    ) -> Bool {
        if matchesPasswordPrompt(cursorPrefix) { return true }
        let currentLine: String = {
            if let row = cursorRow, visibleLines.indices.contains(row) { return visibleLines[row] }
            return cursorPrefix
        }()
        if matchesPasswordPrompt(currentLine) { return true }
        let probeCurrent = cursorPrefix.isEmpty ? currentLine : cursorPrefix
        if !probeCurrent.trimmingCharacters(in: .whitespaces).isEmpty {
            let nsRange = NSRange(probeCurrent.startIndex..<probeCurrent.endIndex, in: probeCurrent)
            if shellPromptMarkerRegex.firstMatch(in: probeCurrent, range: nsRange) != nil { return false }
            return false
        }
        let upperBound = cursorRow.map { min(visibleLines.count, $0 + 1) } ?? visibleLines.count
        if let prevNonEmpty = visibleLines.prefix(max(0, upperBound))
            .last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
            return matchesPasswordPrompt(prevNonEmpty)
        }
        return false
    }

    private static func matchesPasswordPrompt(_ line: String) -> Bool {
        guard !line.isEmpty else { return false }
        let range = NSRange(line.startIndex..<line.endIndex, in: line)
        return passwordPromptRegex.firstMatch(in: line, range: range) != nil
    }

    /// Fallback non-OSC-133 prompt edit-line parser for inline completion & non-executing insertion.
    /// Picks the **leftmost** prompt delimiter (`user@host:~$ touch marker; echo % ` -> cuts after `"$ "`,
    /// never after `" % "` inside the user's command!). Note: `isProvenEmptyShellPrompt` requires true
    /// OSC 133 `commandStartCol`/`commandRowRange` and NEVER trusts this heuristic for Auto-Enter.
    public static func parsePromptEditLine(
        rawCursorPrefix: String,
        rawCursorSuffix: String = "",
        hasRunningCommand: Bool = false,
        isPasswordPrompt: Bool = false,
        isAlternateScreen: Bool = false
    ) -> (recognizedPrompt: Bool, inputBeforeCursor: String, fullInput: String) {
        guard !isPasswordPrompt, !isAlternateScreen, !hasRunningCommand, !rawCursorPrefix.isEmpty else {
            return (false, "", "")
        }
        if isPasswordOrSecretPrompt(visibleLines: [], cursorPrefix: rawCursorPrefix) {
            return (false, "", "")
        }
        let promptMarkers = [" % ", " $ ", " # ", "❯ ", "➜ ", "› ", "λ ", "% ", "$ ", "# "]
        var earliestPromptStart: String.Index?
        var earliestCutEnd: String.Index?
        for marker in promptMarkers {
            if let range = rawCursorPrefix.range(of: marker) {
                let delimiterPos = marker.hasPrefix(" ") ? rawCursorPrefix.index(after: range.lowerBound) : range.lowerBound
                if let currentDelimiter = earliestPromptStart {
                    if delimiterPos < currentDelimiter
                        || (delimiterPos == currentDelimiter && range.upperBound > (earliestCutEnd ?? range.upperBound)) {
                        earliestPromptStart = delimiterPos
                        earliestCutEnd = range.upperBound
                    }
                } else {
                    earliestPromptStart = delimiterPos
                    earliestCutEnd = range.upperBound
                }
            }
        }
        if let cut = earliestCutEnd {
            let before = String(rawCursorPrefix[cut...])
            return (true, before, before + rawCursorSuffix)
        }
        let trimmed = rawCursorPrefix.trimmingCharacters(in: .whitespaces)
        if ["%", "$", "#", "❯", "➜", "›", "λ"].contains(where: { trimmed.hasSuffix($0) }) {
            return (true, "", rawCursorSuffix)
        }
        return (false, "", "")
    }

    public static func extractPromptCommandInput(from rawCursorPrefix: String) -> String {
        parsePromptEditLine(rawCursorPrefix: rawCursorPrefix).inputBeforeCursor
    }

    private static func replaceAll(_ regex: NSRegularExpression, in text: String, withTemplate template: String) -> String {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }
}
