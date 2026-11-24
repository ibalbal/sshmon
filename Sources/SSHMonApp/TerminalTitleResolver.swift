import Foundation
import SSHMonCore

/// Resolves OSC 0/1/2 window/icon titles, AI CLI spinner/idle glyphs, submitted command summaries, and tab display labels.
enum TerminalTitleResolver {
    static let maxActiveCommandLength = 42

    static let idleShellNames: Set<String> = [
        "bash", "-bash", "zsh", "-zsh", "sh", "-sh", "fish", "-fish", "login"
    ]

    static func stripUserAtHostPrefix(_ raw: String) -> String {
        var body = raw
        if let range = body.range(of: #"^[^@\s]+@[^:\s]+[:\s]+"#, options: .regularExpression) {
            body = String(body[range.upperBound...]).trimmingCharacters(in: .whitespaces)
        }
        return body
    }

    static func splitCompositePathAndCommand(_ body: String) -> (pathPart: String, cmdPart: String)? {
        for sep in [" — ", " - ", ": "] {
            if let sepRange = body.range(of: sep) {
                let candidatePath = String(body[..<sepRange.lowerBound]).trimmingCharacters(in: .whitespaces)
                let candidateCmd = String(body[sepRange.upperBound...]).trimmingCharacters(in: .whitespaces)
                if !candidatePath.isEmpty && !candidatePath.contains(" -") {
                    return (candidatePath, candidateCmd)
                }
            }
        }
        return nil
    }

    static func classifyAIOSCTitle(_ rawBody: String) -> SSHTerminalSession.OSCTitleActivityHint {
        let trimmed = rawBody.drop(while: \.isWhitespace)
        guard let firstScalar = trimmed.unicodeScalars.first else { return .none }
        let v = firstScalar.value
        // Leading Idle / Waiting AI Glyph (`✳` Claude Code idle, `✱`, `◇` Gemini Ready, `✋` Gemini Action Required)
        if v == 0x2733 || v == 0x2731 || v == 0x25C7 || v == 0x270B {
            return .idle
        }
        // Leading Busy AI Glyph (`◐`..`◕`, `◴`..`◷`, Braille `U+2800...U+28FF`, `✦`, `✧`, `✶`, `✻`, `✽`, `✢`, `⏳`, `⌛`, `🔄`, `⏲`)
        if (0x25D0...0x25D5).contains(v)
            || (0x25F4...0x25F7).contains(v)
            || (0x2800...0x28FF).contains(v)
            || v == 0x2726 || v == 0x2727 || v == 0x2736 || v == 0x273B || v == 0x273D || v == 0x2722
            || v == 0x23F3 || v == 0x231B || v == 0x1F504 || v == 0x23F2 {
            return .busy
        }
        if rawBody.contains(" - Ready") || rawBody.contains("Action Required") {
            return .idle
        }
        let lowerBody = rawBody.lowercased()
        if lowerBody.contains("working...") || lowerBody.contains("working…") {
            return .busy
        }
        return .none
    }

    static func stripLeadingCLISpinnerPrefix(_ raw: String) -> String {
        let scalarPrefixes: Set<UInt32> = [
            0x2733, 0x2731, 0x25C7, 0x270B, // ✳, ✱, ◇, ✋
            0x2726, 0x2727, 0x2736, 0x273B, 0x273D, 0x2722, // ✦, ✧, ✶, ✻, ✽, ✢
            0x23F3, 0x231B, 0x1F504, 0x23F2, // ⏳, ⌛, 🔄, ⏲
            0x23F5, 0x23F8, // ⏵, ⏸
            0x00B7, 0x2022, 0xFE0E, 0xFE0F // ·, •, VS15, VS16
        ]
        var sub = Substring(raw).drop(while: { ch in
            if ch.isWhitespace { return true }
            return ch.unicodeScalars.allSatisfy { scalar in
                let v = scalar.value
                return scalarPrefixes.contains(v)
                    || (0x25D0...0x25D5).contains(v)
                    || (0x25F4...0x25F7).contains(v)
                    || (0x2800...0x28FF).contains(v)
            }
        })
        if sub.hasPrefix("- ") || sub.hasPrefix("— ") || sub.hasPrefix("| ") {
            sub = sub.dropFirst(2).drop(while: \.isWhitespace)
        }
        // OpenCode emits `OC | <session title>`
        let lowered = sub.lowercased()
        if lowered.hasPrefix("oc | ") {
            sub = sub.dropFirst(5).drop(while: \.isWhitespace)
        } else if lowered.hasPrefix("oc |") {
            sub = sub.dropFirst(4).drop(while: \.isWhitespace)
        }
        return String(sub)
    }

    /// Detects runtime/version noise titles emitted by CLI launchers or shells (e.g. Claude Code
    /// native binary semver `2.1.76`, bare `node`/`bun`/`tmux`, or `zsh (sshmon)`).
    static func isRuntimeOrVersionNoise(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let lower = trimmed.lowercased()
        let runtimeNoise: Set<String> = [
            "node", "bun", "deno", "npm", "npx", "pnpm", "pnpx", "yarn", "uv", "uvx", "tsx",
            "python", "python3", "tmux", "screen", "ssh"
        ]
        if runtimeNoise.contains(lower) {
            return true
        }
        // Bare semver like `2.1.76` or `v2.1.76-beta.1` (Claude Code process.title / tmux window title)
        if lower.range(of: #"^v?\d+\.\d+(?:\.\d+)*(?:[-+][a-z0-9._-]+)?$"#, options: .regularExpression) != nil {
            return true
        }
        // Shell with directory suffix like `zsh (sshmon)` or `bash - ~/repo`
        for shell in idleShellNames {
            if lower.hasPrefix("\(shell) (") || lower.hasPrefix("\(shell) - ") || lower.hasPrefix("\(shell) — ") {
                return true
            }
        }
        return false
    }

    static func isKnownAICLITitle(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if classifyAIOSCTitle(trimmed) != .none {
            return true
        }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("oc |") || lower.hasPrefix("opencode")
            || lower.hasPrefix("claude") || lower.hasPrefix("codex")
            || lower.hasPrefix("gemini") || lower.hasPrefix("aider")
            || lower.hasPrefix("qwen code") || lower.hasPrefix("cursor-agent") {
            return true
        }
        return isInteractiveCLICommand(trimmed)
    }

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

    static func extractCommandAfterPrompt(fromEchoedRow rawRow: String) -> String? {
        let sanitized = cleanLabel(SSHOutputSanitizer.clean(rawRow))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sanitized.isEmpty else { return nil }

        let lower = sanitized.lowercased()
        let sensitivePromptMarkers = [
            "password", "passphrase", "verification code", "one-time", "otp",
            "secret", "pin:", "密码", "口令", "验证码"
        ]
        if sensitivePromptMarkers.contains(where: { lower.contains($0) }) {
            return nil
        }

        let glyphDelimiters = ["❯", "➜", "λ", "›"]
        if let lastGlyphRange = glyphDelimiters.compactMap({ sanitized.range(of: $0, options: .backwards) }).max(by: { $0.lowerBound < $1.lowerBound }) {
            let candidate = String(sanitized[lastGlyphRange.upperBound...]).trimmingCharacters(in: .whitespaces)
            return candidate.isEmpty ? nil : candidate
        }
        if let promptMatch = sanitized.range(of: #"^[^\n]*?[\$#%>]\s+"#, options: .regularExpression) {
            let candidate = String(sanitized[promptMatch.upperBound...]).trimmingCharacters(in: .whitespaces)
            return candidate.isEmpty ? nil : candidate
        }
        return nil
    }

    static func extractCommandSummary(fromEchoedRow rawRow: String) -> String? {
        let sanitized = cleanLabel(SSHOutputSanitizer.clean(rawRow))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sanitized.isEmpty else { return nil }

        let lower = sanitized.lowercased()
        let sensitivePromptMarkers = [
            "password", "passphrase", "verification code", "one-time", "otp",
            "secret", "pin:", "密码", "口令", "验证码"
        ]
        if sensitivePromptMarkers.contains(where: { lower.contains($0) }) {
            return nil
        }

        var candidate = sanitized
        let glyphDelimiters = ["❯", "➜", "λ", "›"]
        if let lastGlyphRange = glyphDelimiters.compactMap({ candidate.range(of: $0, options: .backwards) }).max(by: { $0.lowerBound < $1.lowerBound }) {
            candidate = String(candidate[lastGlyphRange.upperBound...]).trimmingCharacters(in: .whitespaces)
        } else {
            if let promptMatch = candidate.range(of: #"^[^\n]*?[\$#%>]\s+"#, options: .regularExpression) {
                candidate = String(candidate[promptMatch.upperBound...]).trimmingCharacters(in: .whitespaces)
            } else if candidate.hasSuffix("$") || candidate.hasSuffix("#") || candidate.hasSuffix("%") || candidate.hasSuffix(">") {
                return nil
            }
        }

        guard !candidate.isEmpty else { return nil }
        let tokens = candidate.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let first = tokens.first else { return nil }
        let executable = (first as NSString).lastPathComponent.lowercased()
        let instantBuiltins: Set<String> = ["cd", "pwd", "clear", "cls", "reset", "exit", "logout", "true", "false"]
        if instantBuiltins.contains(executable) {
            return nil
        }

        let normalizedTokens = tokens.prefix(4).map { token -> String in
            if token.hasPrefix("/") && token.count > 16 {
                return (token as NSString).lastPathComponent
            }
            return token
        }
        let summary = normalizedTokens.joined(separator: " ")
        return String(summary.prefix(maxActiveCommandLength))
    }

    static func parseShellWords(_ input: String) -> [String] {
        var words: [String] = []
        var current = ""
        var inSingle = false
        var inDouble = false
        var escaped = false
        for ch in input {
            if escaped {
                current.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" && !inSingle {
                escaped = true
                continue
            }
            if ch == "'" && !inDouble {
                inSingle.toggle()
                continue
            }
            if ch == "\"" && !inSingle {
                inDouble.toggle()
                continue
            }
            if ch.isWhitespace && !inSingle && !inDouble {
                if !current.isEmpty {
                    words.append(current)
                    current = ""
                }
                continue
            }
            current.append(ch)
        }
        if !current.isEmpty {
            words.append(current)
        }
        return words
    }

    static func tabActivitySubtitle(
        status: SSHTerminalSession.Status,
        hasStarted: Bool,
        activityState: SSHTerminalSession.TabActivityState,
        activeCommand: String,
        compactDirectoryLabel: String
    ) -> String {
        switch status {
        case .idle:
            return "尚未连接"
        case .connecting:
            return "正在连接…"
        case .failed:
            return "连接失败"
        case .ended:
            return hasStarted ? "连接已中断" : "会话已结束"
        case .preview:
            switch activityState {
            case .interactiveTUI:
                return activeCommand.isEmpty ? "全屏交互" : activeCommand
            case .interactiveIdle:
                return activeCommand.isEmpty ? "等待输入" : "\(activeCommand) · 待输入"
            case .runningCommand:
                return activeCommand.isEmpty ? "正在输出…" : activeCommand
            default:
                return compactDirectoryLabel.isEmpty ? "终端预览" : "\(compactDirectoryLabel) · 预览"
            }
        case .connected:
            switch activityState {
            case .interactiveTUI:
                return activeCommand.isEmpty ? "全屏交互" : activeCommand
            case .interactiveIdle:
                return activeCommand.isEmpty ? "等待输入" : "\(activeCommand) · 待输入"
            case .runningCommand:
                return activeCommand.isEmpty ? "正在输出…" : activeCommand
            default:
                return compactDirectoryLabel.isEmpty ? "空闲待命" : "\(compactDirectoryLabel) · 空闲"
            }
        }
    }

    static func tabDisplayLabel(
        status: SSHTerminalSession.Status,
        hasStarted: Bool,
        instanceNumber: Int,
        tabServerTitle: String,
        activeCommand: String,
        foregroundMode: SSHTerminalSession.ForegroundContextMode,
        inAlternateScreen: Bool,
        isConfirmedInteractiveCLI: Bool,
        compactDirectoryLabel: String,
        ordinal: Int,
        sameServerCount: Int,
        isWorkspaceServer: Bool,
        hasMultipleServersInBar: Bool
    ) -> (badge: String?, primary: String, serverPrefix: String?, isMonospaced: Bool) {
        let isSameServer = isWorkspaceServer || !hasMultipleServersInBar
        let serverPrefix: String? = {
            guard !isSameServer else { return nil }
            return tabServerTitle.isEmpty ? nil : String(tabServerTitle.prefix(10))
        }()
        let badge: String? = sameServerCount > 1
            ? "#\(instanceNumber > 1 ? instanceNumber : max(1, ordinal))"
            : nil

        switch status {
        case .connecting:
            return (badge, "正在连接…", serverPrefix, false)
        case .failed:
            return (badge, "连接失败", serverPrefix, false)
        case .ended:
            return (badge, hasStarted ? "已断开" : "已结束", serverPrefix, false)
        case .idle, .preview, .connected:
            if !activeCommand.isEmpty {
                let isInteractiveTitleContext = (foregroundMode == .interactiveCLI || isConfirmedInteractiveCLI)
                if isInteractiveTitleContext && !isGenericInteractiveCLITitle(activeCommand) {
                    return (badge, activeCommand, serverPrefix, false)
                }
                let isNaturalLanguageInteractiveTitle = isInteractiveTitleContext
                    && (activeCommand.contains(" ") || activeCommand.unicodeScalars.contains { $0.value > 0x7F })
                return (badge, activeCommand, serverPrefix, !isNaturalLanguageInteractiveTitle)
            }
            let dir = compactDirectoryLabel
            if status == .connected || status == .preview {
                if inAlternateScreen || foregroundMode == .alternateScreen {
                    let lastComp = (dir as NSString).lastPathComponent
                    let tuiLabel = (dir.isEmpty || dir == "~" || lastComp.isEmpty) ? "全屏交互" : "交互 · \(lastComp)"
                    return (badge, tuiLabel, serverPrefix, false)
                }
                if isConfirmedInteractiveCLI {
                    let lastComp = (dir as NSString).lastPathComponent
                    let aiLabel = (dir.isEmpty || dir == "~" || lastComp.isEmpty) ? "AI 终端" : "AI · \(lastComp)"
                    return (badge, aiLabel, serverPrefix, false)
                }
            }
            if !dir.isEmpty && dir != "~" {
                return (badge, dir, serverPrefix, false)
            }
            if status == .connected || status == .preview {
                if dir == "~" {
                    let homeLabel = (sameServerCount > 1 || serverPrefix != nil) ? "~" : "终端 · ~"
                    return (badge, homeLabel, serverPrefix, false)
                }
                return (badge, "终端", serverPrefix, false)
            }
            return (badge, "终端", serverPrefix, false)
        }
    }
}
