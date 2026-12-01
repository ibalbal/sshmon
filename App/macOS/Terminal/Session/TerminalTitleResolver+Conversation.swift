import Foundation
import SSHMonCore

extension TerminalTitleResolver {
    static func looksLikeTUIStatusOrChrome(_ raw: String) -> Bool {
        let boxChars = CharacterSet(charactersIn: "│┃▏╭╮╰╯─━═╌╍┄┅┈┉▀▄█░▒▓").union(.whitespacesAndNewlines)
        let stripped = cleanLabel(SSHOutputSanitizer.clean(raw)).trimmingCharacters(in: boxChars)
        guard !stripped.isEmpty else { return true }
        let lower = stripped.lowercased()
        if let first = stripped.unicodeScalars.first {
            let v = first.value
            // Playback/mode glyphs (`⏵`, `⏸`, `▶`, `▪`, `•`, `·`, `⠋`..`⣿`)
            if v == 0x23F5 || v == 0x23F8 || v == 0x25B6 || v == 0x25AA || v == 0x2022 || v == 0x00B7
                || (0x2800...0x28FF).contains(v) {
                return true
            }
        }
        let chromeMarkers = [
            "bypass permissions",
            "shift+tab",
            "for shortcuts",
            "esc to ",
            "ctrl+",
            "cmd+",
            "opt+",
            "context left",
            "auto-compact",
            "accept edits",
            "plan mode",
            "thinking off",
            "thinking on",
            "claude opus",
            "claude sonnet",
            "claude haiku",
            "type your message",
            "ask anything",
            "press enter to",
            "tab to cycle",
            "to toggle"
        ]
        if chromeMarkers.contains(where: { lower.contains($0) }) {
            return true
        }
        if lower.hasPrefix("try \"") || lower.hasPrefix("try '") || lower.hasPrefix("tip:") || lower.hasPrefix("? for ") {
            return true
        }
        return false
    }

    static func isGenericInteractiveCLITitle(_ raw: String) -> Bool {
        let normalized = stripLeadingCLISpinnerPrefix(raw)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return true }
        if isRuntimeOrVersionNoise(normalized) || looksLikeTUIStatusOrChrome(normalized) {
            return true
        }
        let lower = normalized.lowercased()
        let genericTitles: Set<String> = [
            "claude", "claude code", "anthropic claude",
            "codex", "openai codex", "codex cli",
            "gemini", "gemini cli", "google gemini",
            "aider", "opencode", "oc", "qwen", "qwen code",
            "cursor", "cursor-agent", "goose", "amp", "cline", "droid",
            "ai", "ai 终端", "ai 新会话",
            "new session", "untitled", "session",
            "ready", "thinking", "thinking...", "thinking…",
            "working", "working...", "working…",
            "busy", "busy...", "busy…",
            "action required"
        ]
        if genericTitles.contains(lower) {
            return true
        }
        let genericPrefixes = [
            "ready (", "thinking (", "working (", "working... (", "working… (", "busy (", "action required (",
            "claude (", "claude code (", "claude code - ", "claude code — ",
            "codex (", "codex - ", "codex — ",
            "gemini (", "gemini - ", "gemini — ", "gemini cli (",
            "opencode (", "opencode - ", "opencode — "
        ]
        if genericPrefixes.contains(where: { lower.hasPrefix($0) }) {
            return true
        }
        return isInteractiveCLICommand(normalized)
    }

    static func extractInteractiveCLIPromptTopic(
        fromEchoedRow rawRow: String,
        requirePromptMarker: Bool = false
    ) -> (topic: String?, isSessionReset: Bool) {
        let boxAndSpaceChars = CharacterSet(charactersIn: "│┃▏╭╮╰╯─━").union(.whitespacesAndNewlines)
        let boxStripped = cleanLabel(SSHOutputSanitizer.clean(rawRow))
            .trimmingCharacters(in: boxAndSpaceChars)
        guard !boxStripped.isEmpty else { return (nil, false) }
        if looksLikeTUIStatusOrChrome(boxStripped) {
            return (nil, false)
        }

        let lowerFull = boxStripped.lowercased()
        let sensitiveMarkers = [
            "password", "passphrase", "api key", "api_key", "apikey",
            "sk-", "token", "verification code", "one-time", "otp",
            "secret", "pin:", "密码", "口令", "验证码"
        ]
        if sensitiveMarkers.contains(where: { lowerFull.contains($0) }) {
            return (nil, false)
        }

        let unconditionalPromptGlyphs: Set<Character> = ["❯", "›", "➜", ">", "λ"]
        let spacePromptGlyphs: Set<Character> = ["?", "*"]
        var candidate: String
        if let first = boxStripped.first, unconditionalPromptGlyphs.contains(first) {
            candidate = String(boxStripped.drop(while: { unconditionalPromptGlyphs.contains($0) || $0.isWhitespace }))
        } else if let first = boxStripped.first, spacePromptGlyphs.contains(first),
                  boxStripped.count == 1 || boxStripped.dropFirst().first?.isWhitespace == true {
            candidate = String(boxStripped.dropFirst().drop(while: \.isWhitespace))
        } else if let afterPrompt = extractCommandAfterPrompt(fromEchoedRow: boxStripped) {
            candidate = afterPrompt
        } else if requirePromptMarker {
            return (nil, false)
        } else {
            candidate = boxStripped
        }
        candidate = candidate.trimmingCharacters(in: boxAndSpaceChars)
        guard !candidate.isEmpty else { return (nil, false) }
        if looksLikeTUIStatusOrChrome(candidate) {
            return (nil, false)
        }

        let trailingBarePromptDelimiters: Set<Character> = ["❯", "›", "➜", ">", "λ", "$", "#", "%"]
        if let last = candidate.last, trailingBarePromptDelimiters.contains(last), !candidate.contains(" ") {
            return (nil, false)
        }

        if candidate.hasPrefix("/") {
            let cmdWord = String(candidate.split(whereSeparator: \.isWhitespace).first ?? Substring(candidate)).lowercased()
            if cmdWord == "/clear" || cmdWord == "/new" || cmdWord == "/reset" {
                return (nil, true)
            }
            return (nil, false)
        }

        if candidate.hasPrefix("!") {
            return (nil, false)
        }

        let normalized = candidate.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !normalized.isEmpty else { return (nil, false) }

        let lower = normalized.lowercased()
        let rejectedWords: Set<String> = [
            "exit", "quit", ":q", ":qa", ":wq", "logout",
            "y", "yes", "n", "no"
        ]
        if rejectedWords.contains(lower) {
            return (nil, false)
        }
        if normalized.allSatisfy(\.isNumber) {
            return (nil, false)
        }
        if normalized.count == 1, normalized.unicodeScalars.allSatisfy({ $0.value < 0x80 }) {
            return (nil, false)
        }
        if isGenericInteractiveCLITitle(normalized) {
            return (nil, false)
        }

        return (String(normalized.prefix(maxActiveCommandLength)), false)
    }

    /// Returns `true` when an echoed prompt row submitted inside an interactive AI CLI represents
    /// a substantive user prompt (or shell-escape / explicit approval) expected to start an active turn.
    static func interactivePromptStartsTurn(
        fromEchoedRow rawRow: String,
        isWaitingApproval: Bool = false
    ) -> Bool {
        let boxAndSpaceChars = CharacterSet(charactersIn: "│┃▏╭╮╰╯─━").union(.whitespacesAndNewlines)
        let boxStripped = cleanLabel(SSHOutputSanitizer.clean(rawRow))
            .trimmingCharacters(in: boxAndSpaceChars)
        guard !boxStripped.isEmpty else { return false }
        if looksLikeTUIStatusOrChrome(boxStripped) { return false }

        let promptGlyphs: Set<Character> = ["❯", "›", "➜", ">", "λ"]
        var candidate = boxStripped
        if let first = candidate.first, promptGlyphs.contains(first) {
            candidate = String(candidate.drop(while: { promptGlyphs.contains($0) || $0.isWhitespace }))
        }
        candidate = candidate.trimmingCharacters(in: boxAndSpaceChars)
        guard !candidate.isEmpty else { return false }
        if candidate.hasPrefix("/") { return false }

        let lower = candidate.lowercased()
        let nonTurnWords: Set<String> = ["exit", "quit", ":q", ":qa", ":wq", "logout", "n", "no", "deny", "reject", "cancel"]
        if nonTurnWords.contains(lower) { return false }

        if isWaitingApproval {
            let approveWords: Set<String> = ["y", "yes", "allow", "approve", "ok"]
            if approveWords.contains(lower) { return true }
        }
        if lower == "y" || lower == "yes" { return false }
        return true
    }

    static func isInteractiveCLICommand(_ rawCommandLine: String) -> Bool {
        let segments = rawCommandLine
            .replacingOccurrences(of: "&&", with: "\n")
            .replacingOccurrences(of: ";", with: "\n")
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard let tailSegment = segments.last else { return false }
        let words = parseShellWords(tailSegment)
        guard !words.isEmpty else { return false }

        var idx = 0
        func isEnvAssignment(_ token: String) -> Bool {
            guard !token.hasPrefix("-"), let eq = token.firstIndex(of: "="), eq > token.startIndex else {
                return false
            }
            return token[..<eq].allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
        }

        while idx < words.count {
            let tok = words[idx]
            if isEnvAssignment(tok) {
                idx += 1
                continue
            }
            let base = (tok as NSString).lastPathComponent.lowercased()
            if base == "env" {
                idx += 1
                while idx < words.count {
                    let arg = words[idx]
                    if arg == "--" { idx += 1; break }
                    if arg == "-u" || arg == "-C" || arg == "-S" { idx += 2; continue }
                    if arg.hasPrefix("-") || isEnvAssignment(arg) { idx += 1; continue }
                    break
                }
                continue
            }
            if base == "sudo" {
                idx += 1
                let flagsTakingValue: Set<String> = ["-u", "-g", "-C", "-D", "-h", "-p", "-R", "-T", "-U"]
                while idx < words.count {
                    let arg = words[idx]
                    if arg == "--" { idx += 1; break }
                    if flagsTakingValue.contains(arg) { idx += 2; continue }
                    if arg.hasPrefix("-") { idx += 1; continue }
                    break
                }
                continue
            }
            if base == "command" || base == "exec" || base == "time" {
                idx += 1
                while idx < words.count && words[idx].hasPrefix("-") {
                    if words[idx] == "--" { idx += 1; break }
                    idx += 1
                }
                continue
            }
            if base == "npx" || base == "bunx" || base == "uvx" || base == "pnpx" {
                idx += 1
                while idx < words.count {
                    let arg = words[idx]
                    if arg == "--" { idx += 1; break }
                    if arg == "-p" || arg == "--package" || arg == "--from" { idx += 2; continue }
                    if arg.hasPrefix("-") { idx += 1; continue }
                    break
                }
                continue
            }
            break
        }

        guard idx < words.count else { return false }
        let rawExec = (words[idx] as NSString).lastPathComponent.lowercased()
        let execName = String(rawExec.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: true).first ?? Substring(rawExec))
        let args = Array(words[(idx + 1)...])
        let lowerArgs = args.map { $0.lowercased() }

        if lowerArgs.contains("-v") || lowerArgs.contains("--version") || lowerArgs.contains("-h") || lowerArgs.contains("--help") {
            return false
        }

        switch execName {
        case "claude", "claude-code":
            return !lowerArgs.contains("-p")
                && !lowerArgs.contains("--print")
                && !lowerArgs.contains(where: { $0.hasPrefix("--print=") })
        case "gemini", "gemini-cli":
            return !lowerArgs.contains("-p")
                && !lowerArgs.contains("--prompt")
                && !lowerArgs.contains(where: { $0.hasPrefix("--prompt=") })
        case "codex":
            return !lowerArgs.contains("exec")
                && !lowerArgs.contains("-q")
                && !lowerArgs.contains("--quiet")
        case "opencode", "opencode-ai":
            return lowerArgs.first != "run"
        case "aider", "aider-chat":
            return true
        case "python", "python3", "ipython":
            if lowerArgs.isEmpty { return true }
            if lowerArgs.contains("-i") { return true }
            return false
        case "node":
            if lowerArgs.isEmpty { return true }
            if lowerArgs.contains("-i") || lowerArgs.contains("--interactive") { return true }
            return false
        case "deno":
            return lowerArgs.isEmpty || lowerArgs.first == "repl"
        case "psql":
            return !lowerArgs.contains("-c")
                && !lowerArgs.contains("--command")
                && !lowerArgs.contains("-f")
                && !lowerArgs.contains("--file")
        case "mysql":
            return !lowerArgs.contains("-e") && !lowerArgs.contains("--execute")
        case "sqlite3":
            if lowerArgs.contains("-batch") || lowerArgs.contains("-cmd") { return false }
            let positional = args.filter { !$0.hasPrefix("-") }
            return positional.count <= 1
        case "redis-cli":
            let flagsWithVal: Set<String> = ["-h", "-p", "-n", "-a", "-u", "--user", "--pass", "-s"]
            var i = 0
            var positionalCount = 0
            while i < args.count {
                if flagsWithVal.contains(lowerArgs[i]) { i += 2; continue }
                if args[i].hasPrefix("-") { i += 1; continue }
                positionalCount += 1
                i += 1
            }
            return positionalCount == 0
        case "mongosh":
            return !lowerArgs.contains("--eval")
                && !lowerArgs.contains("--file")
                && !lowerArgs.contains(where: { $0.hasSuffix(".js") })
        case "lldb", "gdb":
            return !lowerArgs.contains("--batch") && !lowerArgs.contains("-batch")
        case "ssh", "mosh":
            let sshFlagsWithVal: Set<String> = [
                "-b", "-c", "-d", "-e", "-f", "-i", "-j", "-l", "-m", "-o", "-p", "-q", "-r", "-s", "-w"
            ]
            var i = 0
            var positionalCount = 0
            while i < args.count {
                if sshFlagsWithVal.contains(lowerArgs[i]) { i += 2; continue }
                if args[i].hasPrefix("-") { i += 1; continue }
                positionalCount += 1
                i += 1
            }
            return positionalCount <= 1
        default:
            return false
        }
    }
}
