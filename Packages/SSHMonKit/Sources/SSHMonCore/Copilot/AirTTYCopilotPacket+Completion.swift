import Foundation

/// `<1ms` local candidate completion engine, UnicodeScalar-exact shell argument encoding, and POSIX tokenizer.
extension AirTTYCopilotPacket {
    public static func computeCompleteCandidates(
        host: AirTTYCopilotHostProfile,
        text: String,
        memory: [String] = [],
        recent: [AirTTYCopilotRecentBlock] = [],
        limit: Int = maxCandidates
    ) -> [String] {
        _ = memory
        _ = recent
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        if AirTTYCopilotGuards.clientShouldSkipComplete(text: text, host: host).skip { return [] }

        var cands: [String] = []
        var seen = Set<String>()
        let trimmedInput = text.trimmingCharacters(in: .whitespacesAndNewlines)

        /// Consumes ONLY pre-admitted lossless canonical commands from `host.history` (never mutates/strips dirty inputs or display blocks).
        func pushHistoryLine(_ value: String) {
            guard AirTTYCopilotGuards.canonicalSingleLineCommand(value) == value,
                  !value.contains(AirTTYCopilotSanitizer.redactedPlaceholder),
                  AirTTYCopilotSanitizer.redactSecrets(value) == value,
                  posixSplitTokens(value) != nil,
                  value != trimmedInput, value.unicodeScalars.starts(with: text.unicodeScalars),
                  value.unicodeScalars.count > text.unicodeScalars.count else {
                return
            }
            if seen.insert(value).inserted { cands.append(value) }
        }

        /// Appends an already shell-encoded token VERBATIM without trimming (preserving trailing `\ `, e.g. `"note\ "`).
        func pushSafeToken(_ rawToken: String, quoteContext: String) {
            guard let encoded = encodeShellCompletionToken(rawToken, quoteContext: quoteContext),
                  !encoded.isEmpty, encoded != trimmedInput,
                  seen.insert(encoded).inserted else {
                return
            }
            cands.append(encoded)
        }

        for hcmd in host.history { pushHistoryLine(hcmd) }

        let trailingSpace = hasUnescapedTrailingSpace(text)
        let stripped = String(text.drop(while: { $0 == " " || $0 == "\t" }))
        let activeSpan = extractActiveFragment(text: text, trailingSpace: trailingSpace)
        let lastFrag = activeSpan.logicalFragment
        let quoteCtx = activeSpan.quote
        let toks = posixSplitTokens(stripped)
            ?? stripped.replacingOccurrences(of: "\"", with: "").replacingOccurrences(of: "'", with: "").split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)

        var idx = 0
        while idx < toks.count && (["sudo", "time", "nohup", "env"].contains(toks[idx]) || toks[idx].contains("=")) {
            idx += 1
        }
        guard idx < toks.count else { return Array(cands.prefix(limit)) }
        let head = URL(fileURLWithPath: toks[idx]).lastPathComponent
        let argTokens = Array(toks[(idx + 1)...])

        if !lastFrag.isEmpty {
            if let slashIdx = lastFrag.lastIndex(of: "/") {
                let dirPart = String(lastFrag[..<slashIdx])
                let basePref = String(lastFrag[lastFrag.index(after: slashIdx)...])
                let lookupDir: String = if dirPart.isEmpty {
                    "/"
                } else if dirPart.hasPrefix("/") {
                    URL(fileURLWithPath: dirPart).standardized.path
                } else {
                    URL(fileURLWithPath: host.cwd).appendingPathComponent(dirPart).standardized.path
                }
                for fn in host.filesByDir[lookupDir] ?? [] where fn.hasPrefix(basePref) {
                    let cleanDir = dirPart.hasSuffix("/") ? String(dirPart.dropLast()) : dirPart
                    let full = dirPart.isEmpty ? "/\(fn)" : "\(cleanDir)/\(fn)"
                    pushSafeToken(full, quoteContext: quoteCtx)
                }
            } else if lastFrag.count >= 2, let cwdFiles = host.filesByDir[host.cwd] {
                for fn in cwdFiles where fn.hasPrefix(lastFrag) {
                    pushSafeToken(fn, quoteContext: quoteCtx)
                }
            }
        }

        let services = host.services.map { $0.hasSuffix(".service") ? String($0.dropLast(".service".count)) : $0 }
        if let subs = subcommands[head], argTokens.count == 1 && !trailingSpace {
            for sub in subs where sub.hasPrefix(lastFrag) { pushSafeToken(sub, quoteContext: quoteCtx) }
        }
        if ["systemctl", "rc-service", "service"].contains(head) {
            for svc in services {
                if !lastFrag.isEmpty && svc.hasPrefix(lastFrag) {
                    pushSafeToken(svc, quoteContext: quoteCtx)
                } else if trailingSpace && head == "systemctl" && argTokens.count == 1 && (subcommands["systemctl"]?.contains(argTokens[0]) == true) {
                    pushSafeToken(svc, quoteContext: quoteCtx)
                }
            }
            if ["rc-service", "service"].contains(head), argTokens.count == 2, !trailingSpace, let subs = subcommands[head] {
                for sub in subs where sub.hasPrefix(lastFrag) { pushSafeToken(sub, quoteContext: quoteCtx) }
            }
        }
        if head == "git", let sub = argTokens.first,
           ["switch", "checkout", "pull", "push", "merge", "rebase", "diff", "log"].contains(sub) {
            for br in host.gitBranches where !lastFrag.isEmpty && br.hasPrefix(lastFrag) { pushSafeToken(br, quoteContext: quoteCtx) }
        }
        if head == "docker" && !argTokens.isEmpty {
            for ctr in host.containers where !lastFrag.isEmpty && ctr.hasPrefix(lastFrag) { pushSafeToken(ctr, quoteContext: quoteCtx) }
        }
        if head == "kubectl" && !argTokens.isEmpty {
            for ns in host.k8sNamespaces where !lastFrag.isEmpty && ns.hasPrefix(lastFrag) { pushSafeToken(ns, quoteContext: quoteCtx) }
            for pod in host.k8sPods where !lastFrag.isEmpty && pod.hasPrefix(lastFrag) { pushSafeToken(pod, quoteContext: quoteCtx) }
        }
        return Array(cands.prefix(limit))
    }

    /// Synthesizes a full-line deterministic completion prediction in `<1ms` when local LLM inference
    /// is unavailable (e.g. App Store MAS sandbox or before local GGUF weights are configured).
    public static func deterministicBestCompletion(
        host: AirTTYCopilotHostProfile,
        text: String,
        memory: [String] = [],
        recent: [AirTTYCopilotRecentBlock] = []
    ) -> String? {
        let candidates = computeCompleteCandidates(host: host, text: text, memory: memory, recent: recent, limit: maxCandidates)
        guard let top = candidates.first else { return nil }
        if top.unicodeScalars.starts(with: text.unicodeScalars) && top.unicodeScalars.count > text.unicodeScalars.count {
            return top
        }
        let trailingSpace = hasUnescapedTrailingSpace(text)
        if trailingSpace {
            return text + top
        }
        let span = extractActiveFragment(text: text, trailingSpace: false)
        if !span.rawSpan.isEmpty,
           top.unicodeScalars.starts(with: span.rawSpan.unicodeScalars),
           top.unicodeScalars.count > span.rawSpan.unicodeScalars.count {
            var prefixView = String.UnicodeScalarView()
            prefixView.append(contentsOf: text.unicodeScalars.dropLast(span.rawSpan.unicodeScalars.count))
            return String(prefixView) + top
        }
        return nil
    }

    /// Scalar-level argument encoder: processes `Unicode.Scalar`s directly so `"` followed by combining
    /// marks (`"\u{0301}`) is ALWAYS escaped as `\"` + `\u{0301}`, and control scalars (`< 0x20` or `0x7F`) are rejected.
    public static func encodeShellCompletionToken(_ rawToken: String, quoteContext: String = "") -> String? {
        guard !rawToken.isEmpty else { return nil }
        for scalar in rawToken.unicodeScalars where !AirTTYCopilotGuards.isDeliverableInteractivePTYScalar(scalar) {
            return nil
        }
        if quoteContext == "'" {
            var view = String.UnicodeScalarView()
            view.append("'")
            for sc in rawToken.unicodeScalars {
                if sc == "'" {
                    view.append(contentsOf: "'\"'\"'".unicodeScalars)
                } else {
                    view.append(sc)
                }
            }
            view.append("'")
            return String(view)
        }
        if quoteContext == "\"" {
            var view = String.UnicodeScalarView()
            view.append("\"")
            for sc in rawToken.unicodeScalars {
                if sc == "!" { return nil }
                if sc == "\"" || sc == "\\" || sc == "$" || sc == "`" {
                    view.append("\\")
                }
                view.append(sc)
            }
            view.append("\"")
            return String(view)
        }
        return posixShellEscapeUnquoted(rawToken)
    }

    public static func posixShellEscapeUnquoted(_ value: String) -> String {
        guard !value.isEmpty else { return "''" }
        var view = String.UnicodeScalarView()
        for scalar in value.unicodeScalars {
            if safePosixArgScalars.contains(scalar) || (scalar.value >= 0x80 && !CharacterSet.whitespacesAndNewlines.contains(scalar)) {
                view.append(scalar)
            } else {
                view.append("\\")
                view.append(scalar)
            }
        }
        return String(view)
    }

    static func clipItems(_ items: [String], limit: Int = maxEnvItems) -> String {
        guard !items.isEmpty else { return "" }
        let more = items.count - limit
        let joined = items.prefix(limit).map { posixShellQuote($0) }.joined(separator: " ")
        return more > 0 ? "\(joined) …(+\(more))" : joined
    }

    public static func posixShellQuote(_ value: String) -> String {
        guard !value.isEmpty else { return "''" }
        let safe = value.unicodeScalars.allSatisfy { safePosixArgScalars.contains($0) }
        if safe { return value }
        var view = String.UnicodeScalarView()
        view.append("'")
        for sc in value.unicodeScalars {
            if sc == "'" { view.append(contentsOf: "'\"'\"'".unicodeScalars) } else { view.append(sc) }
        }
        view.append("'")
        return String(view)
    }

    /// Scalar-level POSIX word splitter: splits words ONLY on POSIX default `IFS` ASCII blanks
    /// (`0x20` space, `0x09` tab, `0x0A` newline) — NEVER on Unicode non-breaking space `\u{00A0}`!
    public static func posixSplitTokens(_ input: String) -> [String]? {
        let scalars = Array(input.unicodeScalars)
        var tokens: [String] = []
        var current = String.UnicodeScalarView()
        var hasToken = false
        var quote: Unicode.Scalar?
        var idx = 0

        while idx < scalars.count {
            let sc = scalars[idx]
            if let q = quote {
                if q == "'" {
                    if sc == "'" { quote = nil } else { current.append(sc) }
                } else if sc == "\\" {
                    guard idx + 1 < scalars.count else { return nil }
                    let next = scalars[idx + 1]
                    if next != "\"" && next != "\\" && next != "$" && next != "`" && next != "\n" {
                        current.append("\\")
                    }
                    current.append(next)
                    idx += 2; continue
                } else if sc == "\"" {
                    quote = nil
                } else {
                    current.append(sc)
                }
            } else if sc == "'" || sc == "\"" {
                quote = sc; hasToken = true
            } else if sc == "\\" {
                guard idx + 1 < scalars.count else { return nil }
                current.append(scalars[idx + 1]); hasToken = true
                idx += 2; continue
            } else if sc == " " || sc == "\t" || sc == "\n" || sc == "\r" {
                if hasToken {
                    tokens.append(String(current))
                    current.removeAll(keepingCapacity: true)
                    hasToken = false
                }
            } else {
                current.append(sc); hasToken = true
            }
            idx += 1
        }
        guard quote == nil else { return nil }
        if hasToken { tokens.append(String(current)) }
        return tokens
    }

    private static func hasUnescapedTrailingSpace(_ text: String) -> Bool {
        let scalars = Array(text.unicodeScalars)
        guard scalars.last == " " else { return false }
        var backslashes = 0
        var idx = scalars.count - 1
        while idx > 0 && scalars[idx - 1] == "\\" {
            backslashes += 1; idx -= 1
        }
        return backslashes % 2 == 0
    }

    static func extractActiveFragment(
        text: String,
        trailingSpace: Bool
    ) -> (quote: String, rawSpan: String, logicalFragment: String) {
        guard !trailingSpace else { return ("", "", "") }
        let scalars = Array(text.unicodeScalars)
        var quote: Unicode.Scalar?
        var quoteStart: Int?
        var tokenStart = 0
        var logical = String.UnicodeScalarView()
        var idx = 0

        while idx < scalars.count {
            let sc = scalars[idx]
            if let q = quote {
                if q == "'" {
                    if sc == "'" { quote = nil; quoteStart = nil } else { logical.append(sc) }
                } else if sc == "\\" {
                    if idx + 1 < scalars.count {
                        let next = scalars[idx + 1]
                        if next != "\"" && next != "\\" && next != "$" && next != "`" { logical.append("\\") }
                        logical.append(next); idx += 2; continue
                    }
                } else if sc == "\"" {
                    quote = nil; quoteStart = nil
                } else {
                    logical.append(sc)
                }
            } else if sc == "'" || sc == "\"" {
                if logical.isEmpty && tokenStart == idx { quoteStart = idx }
                quote = sc
            } else if sc == "\\" {
                if idx + 1 < scalars.count {
                    logical.append(scalars[idx + 1]); idx += 2; continue
                }
            } else if sc == " " || sc == "\t" || sc == "\n" || sc == "\r" {
                tokenStart = idx + 1
                logical.removeAll(keepingCapacity: true)
                quoteStart = nil
            } else {
                logical.append(sc)
            }
            idx += 1
        }
        if let q = quote, let qStart = quoteStart {
            var rawView = String.UnicodeScalarView()
            rawView.append(contentsOf: scalars[qStart...])
            return (String(q), String(rawView), String(logical))
        }
        var rawView = String.UnicodeScalarView()
        if tokenStart < scalars.count { rawView.append(contentsOf: scalars[tokenStart...]) }
        return ("", String(rawView), String(logical))
    }

    static func extractRelevantDirs(host: AirTTYCopilotHostProfile, text: String) -> [String] {
        var found: [String] = []
        var seen: Set<String> = [host.cwd]
        func add(_ rawDir: String) {
            let trimmed = rawDir.count > 1 && rawDir.hasSuffix("/") ? String(rawDir.dropLast()) : (rawDir.isEmpty ? "/" : rawDir)
            if !seen.contains(trimmed) && host.filesByDir[trimmed] != nil {
                seen.insert(trimmed); found.append(trimmed)
            }
        }
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        for match in quotedPathRegex.matches(in: text, range: nsRange) {
            if let r = Range(match.range(at: 1), in: text) {
                let p = String(text[r]); add(p); add((p as NSString).deletingLastPathComponent)
            }
        }
        for match in dirRefRegex.matches(in: text, range: nsRange) {
            if let r = Range(match.range(at: 1), in: text) {
                let p = String(text[r]); add(p); add((p as NSString).deletingLastPathComponent)
            }
        }
        for dir in host.filesByDir.keys where dir != host.cwd && text.contains(dir) { add(dir) }
        let low = text.lowercased()
        if low.contains("nginx") {
            for d in ["/etc/nginx/conf.d", "/etc/nginx/http.d", "/etc/nginx/sites-enabled", "/opt/homebrew/etc/nginx", "/var/log/nginx"] { add(d) }
        }
        if low.contains("httpd") || low.contains("apache") {
            for d in ["/etc/httpd/conf.d", "/var/log/httpd"] { add(d) }
        }
        if low.contains("log") || text.contains("日志") {
            for d in host.filesByDir.keys.sorted() where d.lowercased().contains("log") || d.contains("日志") { add(d) }
        }
        return Array(found.prefix(maxExtraDirs))
    }
}
