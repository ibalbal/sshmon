import Foundation

extension TerminalScreenActivityProbe {
    // MARK: - Pre-Compiled Static Regular Expressions (Zero Per-Call Allocation)

    static let completedSummaryRegex = try? NSRegularExpression(
        pattern: #"\bfor\s+\d+(?:h\s*\d+m|m\s*\d+s|m|s|ms)\b"#,
        options: [.caseInsensitive]
    )
    static let activeTimerRegex = try? NSRegularExpression(
        pattern: #"(?:\(\s*\d+(?:m\s*\d+s|s)\b|[·•,]\s*\d+(?:m\s*\d+s|s)\b|\b\d+(?:m\s*\d+s|s)\s*[·•)])"#,
        options: [.caseInsensitive]
    )
    static let aiderPromptRegex = try? NSRegularExpression(
        pattern: #"^(?:[a-z0-9._/-]+\s+)?(?:ask|code|architect|help)?>\s*$"#,
        options: [.caseInsensitive]
    )
    static let aiderWaitingRegex = try? NSRegularExpression(
        pattern: #"^waiting\s+for\s+[a-z0-9._:/-]+"#,
        options: [.caseInsensitive]
    )
    static let localhostPortRegex = try? NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9._-])(?:https?://)?(?:localhost|127\.0\.0\.1|0\.0\.0\.0|\[::1\]):(\d+)\b"#,
        options: [.caseInsensitive]
    )
    static let shellPromptReturnRegex = try? NSRegularExpression(
        pattern: #"^(?:\([^)]+\)\s*)?(?:[a-zA-Z0-9._-]+@[a-zA-Z0-9._-]+[:\s][^\n]*|[~/][^\s]*)\s*[$#%]\s*$"#
    )
    static let agyTokenRegex = try? NSRegularExpression(
        pattern: #"(?:^|[\s·•|(/])agy(?:$|[\s·•|)/:])"#,
        options: [.caseInsensitive]
    )

    // MARK: - Localhost Dev-Server Port Detection

    /// Extracts all valid loopback ports (`1...65535`) in document order (top-to-bottom, left-to-right).
    static func detectLocalhostPortMatches(in lines: [String]) -> [Int] {
        guard let regex = localhostPortRegex else { return [] }
        var ports: [Int] = []
        for line in lines {
            let ns = line as NSString
            for match in regex.matches(in: line, range: NSRange(location: 0, length: ns.length)) where match.numberOfRanges >= 2 {
                let portRange = match.range(at: 1)
                guard portRange.location != NSNotFound else { continue }
                let token = ns.substring(with: portRange)
                if token.first != "0", let port = Int(token), (1...65535).contains(port) { ports.append(port) }
            }
        }
        return ports
    }

    /// Scans lines bottom-up for the most recently announced loopback port (`1...65535`).
    public static func detectRecentLocalhostPort(in lines: [String]) -> Int? {
        detectLocalhostPortMatches(in: lines).last
    }

    // MARK: - 5-CLI Agent Identity Detection

    /// Best-effort detection of which Agent CLI owns the visible viewport chrome.
    /// Checks `agy` before `gemini` because Antigravity CLI footers can also display Gemini model names.
    public static func detectAgent(in lines: [String]) -> TerminalDetectedAgent? {
        var secondaryMatch: TerminalDetectedAgent?

        for raw in lines.reversed() {
            let stripped = raw.trimmingCharacters(in: boxAndSpaceChars)
            guard !stripped.isEmpty else { continue }
            let lower = stripped.lowercased()

            if lower.contains("antigravity") || lower.contains("ask antigravity")
                || (matchesRegex(agyTokenRegex, in: lower) && looksLikeTUIStatusOrChrome(stripped)) {
                return .agy
            }
            if lower.contains("claude code") || lower.contains("anthropic claude")
                || lower.contains("claude opus") || lower.contains("claude sonnet")
                || lower.contains("claude haiku") || lower.contains("bypass permissions on")
                || lower.contains("clauding") {
                return .claude
            }
            if lower.contains("openai codex") || lower.contains("codex cli")
                || lower.contains("tell codex") || lower.hasPrefix("codex (") {
                return .codex
            }
            if lower.contains("opencode") || lower.contains("ctrl+p commands")
                || lower.contains("oc | ") {
                return .opencode
            }
            if lower.contains("gemini cli") || lower.contains("google gemini")
                || lower.contains("gemini-2") || lower.contains("gemini-3")
                || lower.contains("type your message or @path") {
                return .gemini
            }
            if secondaryMatch == nil {
                if lower.contains("gpt-5") || lower.contains("gpt-4")
                    || lower.contains("o3-") || lower.contains("o4-mini") {
                    secondaryMatch = .codex
                } else if lower.contains("aider") || matchesRegex(aiderPromptRegex, in: stripped) {
                    secondaryMatch = .other
                }
            }
        }
        return secondaryMatch
    }

    // MARK: - Busy Line Classification

    static func isExplicitInterruptBusyLine(_ raw: String) -> Bool {
        let stripped = raw.trimmingCharacters(in: boxAndSpaceChars)
        guard !stripped.isEmpty else { return false }
        let lower = stripped.lowercased()

        let delimitedMarkers = [
            "(esc to interrupt", "· esc to interrupt", "• esc to interrupt", "| esc to interrupt",
            "esc to interrupt)", "esc to interrupt ·", "esc to interrupt •",
            "(ctrl+c to interrupt", "ctrl+c to interrupt)", "· ctrl+c to interrupt", "• ctrl+c to interrupt",
            "(ctrl-c to interrupt", "ctrl-c to interrupt)",
            "(esc interrupt", "· esc interrupt", "• esc interrupt", "  esc interrupt",
            "(esc to stop", "· esc to stop", "• esc to stop",
            "(ctrl+c to cancel", "· ctrl+c to cancel", "• ctrl+c to cancel"
        ]
        if delimitedMarkers.contains(where: { lower.contains($0) }) {
            return true
        }
        return lower == "esc to interrupt"
            || lower == "ctrl+c to interrupt"
            || lower == "ctrl-c to interrupt"
            || lower == "esc interrupt"
            || lower.hasPrefix("esc to interrupt ")
            || lower.hasPrefix("ctrl+c to interrupt ")
    }

    static func isActiveSpinnerOrStatusLine(_ raw: String, distanceFromBottom: Int) -> Bool {
        activeSpinnerOrStatusSummary(raw, distanceFromBottom: distanceFromBottom) != nil
    }

    static func activeSpinnerOrStatusSummary(_ raw: String, distanceFromBottom: Int) -> String? {
        let stripped = raw.trimmingCharacters(in: boxAndSpaceChars)
        guard !stripped.isEmpty else { return nil }
        let lower = stripped.lowercased()

        // Exclude past-tense turn summaries (`✻ Brewed for 1m 23s`, `✶ Baked for 42s`).
        let hasEllipsis = stripped.contains("…") || stripped.contains("...")
        if !hasEllipsis && matchesRegex(completedSummaryRegex, in: lower) {
            return nil
        }

        // Gemini / Antigravity style `(esc to cancel, 8s)` / `esc to cancel · 4s` (excluding confirm footers).
        let isConfirmFooter = lower.contains("confirm") || lower.contains("proceed") || lower.contains("allow")
        if !isConfirmFooter,
           (lower.contains("(esc to cancel,")
            || lower.contains("(esc to cancel ·")
            || lower.contains("(esc to cancel •")
            || (lower.contains("esc to cancel") && matchesRegex(activeTimerRegex, in: lower))) {
            return "AI 执行中"
        }

        guard let firstScalar = stripped.unicodeScalars.first else { return nil }
        let v = firstScalar.value

        // Animated spinner glyphs: Braille dots (`U+2801...U+28FF`), quarter-circle/square, hourglass/cycle.
        let isAnimatedSpinnerGlyph = (0x2801...0x28FF).contains(v)
            || (0x25D0...0x25D5).contains(v)
            || (0x25F0...0x25F7).contains(v)
            || v == 0x23F3 || v == 0x231B || v == 0x1F504 || v == 0x23F2
        if isAnimatedSpinnerGlyph {
            return "AI 思考中"
        }

        // Claude Code live tool execution row (`⎿  Running…`, `⎿ Running 2 commands…`).
        if v == 0x23BF {
            let body = stripped.dropFirst().trimmingCharacters(in: .whitespaces).lowercased()
            if body.hasPrefix("running…") || body.hasPrefix("running...") || body.hasPrefix("running ") {
                return "AI 运行工具"
            }
        }

        // Star/sparkle status glyphs (`·`, `∗`, `✳`, `✶`, `✻`, `✽`, `✢`, `✦`, `✧`) used by Claude, Gemini & agy.
        let isStarStatusGlyph = v == 0x00B7 || v == 0x2217 || v == 0x2733
            || v == 0x2736 || v == 0x273B || v == 0x273D || v == 0x2722
            || v == 0x2726 || v == 0x2727
        if isStarStatusGlyph && stripped.count <= 96 {
            if hasEllipsis || matchesRegex(activeTimerRegex, in: lower) || hasActiveVerb(lower) {
                return "AI 推理中"
            }
        }

        // Bullet status glyphs (`•`, `◦`, `⏺`) used by Codex, Claude & agy — require explicit active verb
        // so completed bulleted prose (`• Fixed 3 tests`) never triggers a false busy state.
        if (v == 0x2022 || v == 0x25E6 || v == 0x23FA) && stripped.count <= 96 {
            let body = stripped.dropFirst().trimmingCharacters(in: .whitespaces).lowercased()
            if startsWithActiveStatusVerb(body)
                && (hasEllipsis || matchesRegex(activeTimerRegex, in: lower) || body.contains("(")) {
                return "AI 执行中"
            }
        }

        // Aider / minimal CLI dedicated wait lines near the bottom.
        if distanceFromBottom <= 3 && stripped.count <= 84 {
            if matchesRegex(aiderWaitingRegex, in: lower) {
                return "AI 思考中"
            }
            let standaloneBusy: Set<String> = [
                "thinking…", "thinking...", "working…", "working...",
                "generating…", "generating...", "running…", "running...",
                "reasoning…", "reasoning...", "compacting…", "compacting...",
                "planning…", "planning...", "verifying…", "verifying...",
                "executing…", "executing..."
            ]
            if standaloneBusy.contains(lower) {
                return "AI 思考中"
            }
        }

        return nil
    }

    private static func hasActiveVerb(_ lower: String) -> Bool {
        let verbs = [
            "working", "thinking", "reasoning", "generating", "running",
            "searching", "reading", "editing", "executing", "compacting",
            "analyzing", "planning", "waiting", "explaining", "tinkering",
            "pondering", "brewing", "clauding", "streaming", "verifying",
            "synthesizing", "calling tool"
        ]
        return verbs.contains(where: { lower.contains($0) })
    }

    private static func startsWithActiveStatusVerb(_ lowerBody: String) -> Bool {
        let verbs = [
            "working", "thinking", "reasoning", "generating", "running",
            "searching", "reading", "editing", "executing", "compacting",
            "analyzing", "planning", "waiting", "explaining", "building",
            "testing", "verifying", "streaming", "calling"
        ]
        return verbs.contains(where: { lowerBody.hasPrefix($0) })
    }

    // MARK: - Approval / Permission Prompt Classification

    struct ApprovalCueMatch: Sendable, Equatable {
        let text: String
        let summary: String
    }

    static func detectApprovalPrompt(in lines: [String]) -> Bool {
        detectApprovalSummary(in: lines) != nil
    }

    static func detectApprovalSummary(in lines: [String]) -> String? {
        detectApprovalMatches(in: lines).first?.summary
    }

    static func detectApprovalMatches(in lines: [String]) -> [ApprovalCueMatch] {
        guard !lines.isEmpty else { return [] }

        let explicitHeaders = [
            "do you want to proceed", "do you want to make this edit", "do you want to run",
            "do you want to create", "do you want to overwrite", "do you want to execute",
            "do you want to allow",
            "would you like to run", "would you like to proceed",
            "allow execution of", "allow this tool",
            "permission required", "permission requested",
            "approve this action", "approve command", "approve tool", "review and approve",
            "waiting for approval", "waiting for confirmation", "action required",
            "press enter to confirm", "confirm or esc to cancel", "esc to reject", "esc to deny"
        ]

        var matches: [ApprovalCueMatch] = []
        var choicesByColumn: [Int: [String]] = [:]
        func appendPrompt(_ stripped: String, nearBottom: Bool) {
            let lower = stripped.lowercased()

            if explicitHeaders.contains(where: { lower.contains($0) }) {
                matches.append(ApprovalCueMatch(text: stripped, summary: String(stripped.prefix(48))))
            } else if lower.contains("enter to confirm") && lower.contains("esc to cancel") {
                matches.append(ApprovalCueMatch(text: stripped, summary: "等待回车确认执行"))
            } else if (lower.contains("allow once") && (lower.contains("reject") || lower.contains("deny")))
                || ((lower.contains("approve / deny") || lower.contains("approve/deny")
                     || lower.contains("approve | deny") || lower.contains("[approve]"))
                    && lower.contains("deny")) {
                matches.append(ApprovalCueMatch(text: stripped, summary: String(stripped.prefix(48))))
            } else if nearBottom && stripped.count <= 120,
                      lower.contains("(y/n)") || lower.contains("[y/n]")
                      || lower.contains("(y)es/(n)o") || lower.contains("[yes/no]") {
                matches.append(ApprovalCueMatch(text: stripped, summary: String(stripped.prefix(48))))
            }
        }

        for (index, raw) in lines.enumerated() {
            let fields = hintFields(raw)
            let before = matches.count
            let nearBottom = lines.count - index <= 3
            for (column, field) in fields.enumerated() where !field.isEmpty {
                appendPrompt(field, nearBottom: nearBottom)
                if isApprovalYesOption(field) {
                    choicesByColumn[column, default: []].append(stripLeadingSelectionGlyph(field))
                } else if isApprovalNoOption(field), var choices = choicesByColumn.removeValue(forKey: column) {
                    choices.append(stripLeadingSelectionGlyph(field))
                    matches.append(ApprovalCueMatch(text: choices.joined(separator: "\n"), summary: "AI 工具执行待拍板"))
                } else {
                    // The boundary choices identify the menu. Intermediate labels are free-form.
                    choicesByColumn[column]?.append(stripLeadingSelectionGlyph(field))
                }
            }
            // A compound confirmation can span padded fields (Enter ... Esc).
            if fields.count > 1, matches.count == before {
                appendPrompt(raw.trimmingCharacters(in: boxAndSpaceChars), nearBottom: nearBottom)
            }
        }
        return matches
    }

    private static func isApprovalYesOption(_ stripped: String) -> Bool {
        let cleaned = stripLeadingSelectionGlyph(stripped).lowercased()
        return cleaned.hasPrefix("1. yes")
            || cleaned.hasPrefix("yes, allow")
            || cleaned.hasPrefix("yes, proceed")
            || cleaned.hasPrefix("allow once")
            || cleaned.hasPrefix("allow always")
            || cleaned.hasPrefix("allow for session")
            || cleaned == "yes"
            || cleaned == "approve"
    }

    private static func isApprovalNoOption(_ stripped: String) -> Bool {
        let cleaned = stripLeadingSelectionGlyph(stripped).lowercased()
        return cleaned.hasPrefix("2. no")
            || cleaned.hasPrefix("3. no")
            || cleaned.hasPrefix("4. no")
            || cleaned.hasPrefix("no (esc)")
            || cleaned.hasPrefix("no, and tell")
            || cleaned.hasPrefix("deny (esc)")
            || cleaned.hasPrefix("reject (esc)")
            || cleaned == "no"
            || cleaned == "deny"
            || cleaned == "reject"
            || cleaned == "decline"
    }

    static func isApprovalMenuLine(_ stripped: String) -> Bool {
        isApprovalYesOption(stripped) || isApprovalNoOption(stripped)
    }

    private static func stripLeadingSelectionGlyph(_ stripped: String) -> String {
        var sub = Substring(stripped)
        while let first = sub.first, selectionGlyphs.contains(first) || first.isWhitespace {
            sub = sub.dropFirst()
        }
        return String(sub)
    }

    // MARK: - Shell Return & Idle AI Composer Region Detection

    public static func isShellPromptReturnLine(_ raw: String) -> Bool {
        guard !raw.contains("│"), !raw.contains("┃"), !raw.contains("║") else { return false }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 160 else { return false }
        if matchesRegex(shellPromptReturnRegex, in: trimmed) {
            return true
        }
        guard let last = trimmed.last, last == "$" || last == "#" || last == "%" else {
            return false
        }
        return !trimmed.contains("  ") && trimmed.count <= 48
    }

    static func findBottomComposerRegion(
        in lines: [String],
        snapshot: TerminalScreenSnapshot
    ) -> ComposerRegion? {
        let scanFloor = max(0, lines.count - 6)
        var sawFooterChromeBelow = false
        var sawLowerRuleBelow = false

        for idx in stride(from: lines.count - 1, through: scanFloor, by: -1) {
            let raw = lines[idx]
            if isBoxRuleLine(raw) {
                sawLowerRuleBelow = true
                continue
            }
            let stripped = raw.trimmingCharacters(in: boxAndSpaceChars)
            guard !stripped.isEmpty else { continue }

            if isApprovalMenuLine(stripped) { return nil }

            let isPromptGlyphRow: Bool = {
                guard let first = stripped.first, promptGlyphs.contains(first) else { return false }
                return first != ">" || stripped.count == 1 || stripped.dropFirst().first?.isWhitespace == true
            }()
            let isAiderPromptRow = (idx == lines.count - 1) && matchesRegex(aiderPromptRegex, in: stripped)
            if !isPromptGlyphRow && !isAiderPromptRow {
                if isAIFooterChromeLine(stripped) {
                    sawFooterChromeBelow = true
                }
                continue
            }

            var topBorderIndex = idx
            var sawUpperRule = false
            if idx > 0 && isBoxRuleLine(lines[idx - 1]) {
                topBorderIndex = idx - 1
                sawUpperRule = true
            } else if idx > 1 && isBoxRuleLine(lines[idx - 2]) && !isBoxRuleLine(lines[idx - 1]) {
                topBorderIndex = idx - 2
                sawUpperRule = true
            }

            let isBoxedRow = raw.contains("│") || raw.contains("┃") || raw.contains("▏") || raw.contains("║")
            let hasAIChrome = sawFooterChromeBelow
                || (sawUpperRule && sawLowerRuleBelow)
                || (isBoxedRow && (sawUpperRule || sawLowerRuleBelow))
            let hasStrongInteractiveCue = hasAIChrome
                || (sawUpperRule && (stripped.first == "❯" || stripped.first == "›"))
                || isAiderPromptRow
                || (idx == lines.count - 1
                    && (stripped == "❯" || stripped == "›")
                    && (snapshot.hasKittyKeyboardFlags || snapshot.isCursorHidden))

            return hasStrongInteractiveCue
                ? ComposerRegion(promptIndex: idx, topBorderIndex: topBorderIndex, hasAIChrome: hasAIChrome)
                : nil
        }
        return nil
    }

    /// Returns `true` when a line represents AI/TUI footer status or box chrome rather than user conversation text.
    public static func looksLikeTUIStatusOrChrome(_ raw: String) -> Bool {
        let cleaned = String(
            SSHOutputSanitizer.clean(raw)
                .unicodeScalars
                .filter { !CharacterSet.controlCharacters.contains($0) }
                .prefix(200)
        )
        let stripped = cleaned.trimmingCharacters(in: chromeBoxChars)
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
            "antigravity",
            "ask antigravity",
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

    private static func isBoxRuleLine(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count >= 6 && trimmed.unicodeScalars.allSatisfy { boxRuleChars.contains($0) }
    }

    private static func isAIFooterChromeLine(_ stripped: String) -> Bool {
        if looksLikeTUIStatusOrChrome(stripped) { return true }
        let lower = stripped.lowercased()
        let extraFooterMarkers = [
            "context left", "ctrl+p commands", "tab to switch",
            "gpt-5", "gpt-4", "o3-", "o4-mini", "gemini-2", "gemini-3",
            "opencode", "yolo mode", "sandbox", "no sandbox",
            "permissions on", "permissions off", "mode: "
        ]
        return extraFooterMarkers.contains(where: { lower.contains($0) })
    }

    private static func matchesRegex(_ regex: NSRegularExpression?, in text: String) -> Bool {
        guard let regex else { return false }
        let range = NSRange(text.startIndex..., in: text)
        return regex.firstMatch(in: text, options: [], range: range) != nil
    }
}
