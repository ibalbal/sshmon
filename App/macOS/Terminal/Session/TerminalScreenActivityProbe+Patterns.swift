import Foundation

extension TerminalScreenActivityProbe {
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
            "(esc interrupt", "· esc interrupt", "• esc interrupt", "  esc interrupt"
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
        let stripped = raw.trimmingCharacters(in: boxAndSpaceChars)
        guard !stripped.isEmpty else { return false }
        let lower = stripped.lowercased()

        // Exclude Claude Code's past-tense turn summary (`✻ Brewed for 1m 23s`, `✶ Baked for 42s`).
        let hasEllipsis = stripped.contains("…") || stripped.contains("...")
        if !hasEllipsis && matchesRegex(completedSummaryRegex, in: lower) {
            return false
        }

        // Gemini-style `(esc to cancel, 8s)` / `esc to cancel · 4s` (excluding approval confirmation lines).
        let isConfirmFooter = lower.contains("confirm") || lower.contains("proceed") || lower.contains("allow")
        if !isConfirmFooter,
           (lower.contains("(esc to cancel,")
            || lower.contains("(esc to cancel ·")
            || lower.contains("(esc to cancel •")
            || (lower.contains("esc to cancel") && matchesRegex(activeTimerRegex, in: lower))) {
            return true
        }

        guard let firstScalar = stripped.unicodeScalars.first else { return false }
        let v = firstScalar.value

        // Unmistakable animated spinner glyphs: Braille dots (`U+2801...U+28FF`), quarter-circle/square, hourglass/cycle.
        let isAnimatedSpinnerGlyph = (0x2801...0x28FF).contains(v)
            || (0x25D0...0x25D5).contains(v)
            || (0x25F0...0x25F7).contains(v)
            || v == 0x23F3 || v == 0x231B || v == 0x1F504 || v == 0x23F2
        if isAnimatedSpinnerGlyph {
            return true
        }

        // Claude Code live tool execution row (`⎿  Running…`, `⎿ Running 2 commands…`).
        if v == 0x23BF {
            let body = stripped.dropFirst().trimmingCharacters(in: .whitespaces).lowercased()
            if body.hasPrefix("running…") || body.hasPrefix("running...") || body.hasPrefix("running ") {
                return true
            }
        }

        // Star/sparkle status glyphs (`·`, `∗`, `✳`, `✶`, `✻`, `✽`, `✢`, `✦`, `✧`) used by Claude Code & Gemini CLI.
        let isStarStatusGlyph = v == 0x00B7 || v == 0x2217 || v == 0x2733
            || v == 0x2736 || v == 0x273B || v == 0x273D || v == 0x2722
            || v == 0x2726 || v == 0x2727
        if isStarStatusGlyph && stripped.count <= 96 {
            if hasEllipsis || matchesRegex(activeTimerRegex, in: lower) || hasActiveVerb(lower) {
                return true
            }
        }

        // Bullet status glyphs (`•`, `◦`, `⏺`) used by Codex CLI / Claude Code — require explicit active verb
        // so completed bulleted prose (`• Fixed 3 tests`) never triggers a false busy state.
        if (v == 0x2022 || v == 0x25E6 || v == 0x23FA) && stripped.count <= 96 {
            let body = stripped.dropFirst().trimmingCharacters(in: .whitespaces).lowercased()
            if startsWithActiveStatusVerb(body) && (hasEllipsis || matchesRegex(activeTimerRegex, in: lower) || body.contains("(")) {
                return true
            }
        }

        // Aider / minimal CLI dedicated wait lines near the bottom.
        if distanceFromBottom <= 3 && stripped.count <= 84 {
            if matchesRegex(aiderWaitingRegex, in: lower) {
                return true
            }
            let standaloneBusy: Set<String> = [
                "thinking…", "thinking...", "working…", "working...",
                "generating…", "generating...", "running…", "running...",
                "reasoning…", "reasoning...", "compacting…", "compacting..."
            ]
            if standaloneBusy.contains(lower) {
                return true
            }
        }

        return false
    }

    private static func hasActiveVerb(_ lower: String) -> Bool {
        let verbs = [
            "working", "thinking", "reasoning", "generating", "running",
            "searching", "reading", "editing", "executing", "compacting",
            "analyzing", "planning", "waiting", "explaining", "tinkering",
            "pondering", "brewing", "clauding"
        ]
        return verbs.contains(where: { lower.contains($0) })
    }

    private static func startsWithActiveStatusVerb(_ lowerBody: String) -> Bool {
        let verbs = [
            "working", "thinking", "reasoning", "generating", "running",
            "searching", "reading", "editing", "executing", "compacting",
            "analyzing", "planning", "waiting", "explaining", "building", "testing"
        ]
        return verbs.contains(where: { lowerBody.hasPrefix($0) })
    }

    // MARK: - Approval / Permission Prompt Classification

    static func detectApprovalPrompt(in lines: [String]) -> Bool {
        guard !lines.isEmpty else { return false }

        let explicitHeaders = [
            "do you want to proceed", "do you want to make this edit", "do you want to run",
            "do you want to create", "do you want to overwrite", "do you want to execute",
            "would you like to run", "would you like to proceed",
            "allow execution of", "allow this tool",
            "waiting for approval", "waiting for confirmation", "action required",
            "press enter to confirm", "confirm or esc to cancel", "esc to reject", "esc to deny"
        ]

        var hasChoiceYes = false
        var hasChoiceNo = false

        for (index, raw) in lines.enumerated() {
            let stripped = raw.trimmingCharacters(in: boxAndSpaceChars)
            guard !stripped.isEmpty else { continue }
            let lower = stripped.lowercased()

            if explicitHeaders.contains(where: { lower.contains($0) }) {
                return true
            }
            if lower.contains("enter to confirm") && lower.contains("esc to cancel") {
                return true
            }
            if lines.count - 1 - index <= 2 && stripped.count <= 120 {
                if lower.contains("(y/n)") || lower.contains("[y/n]")
                    || lower.contains("(y)es/(n)o") || lower.contains("[yes/no]") {
                    return true
                }
            }
            if isApprovalYesOption(stripped) { hasChoiceYes = true }
            if isApprovalNoOption(stripped) { hasChoiceNo = true }
        }

        return hasChoiceYes && hasChoiceNo
    }

    private static func isApprovalYesOption(_ stripped: String) -> Bool {
        let cleaned = stripLeadingSelectionGlyph(stripped).lowercased()
        return cleaned.hasPrefix("1. yes")
            || cleaned.hasPrefix("yes, allow")
            || cleaned.hasPrefix("yes, proceed")
            || cleaned.hasPrefix("allow once")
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
            || cleaned == "no"
            || cleaned == "deny"
            || cleaned == "reject"
    }

    static func isApprovalMenuLine(_ stripped: String) -> Bool {
        isApprovalYesOption(stripped) || isApprovalNoOption(stripped)
    }

    private static func stripLeadingSelectionGlyph(_ stripped: String) -> String {
        var sub = Substring(stripped)
        if let first = sub.first, selectionGlyphs.contains(first) {
            sub = sub.dropFirst().drop(while: \.isWhitespace)
        }
        return String(sub)
    }

    // MARK: - Idle AI Composer Region Detection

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

            let isBoxedRow = raw.contains("│") || raw.contains("┃") || raw.contains("▏")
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

    private static func isBoxRuleLine(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count >= 6 && trimmed.unicodeScalars.allSatisfy { boxRuleChars.contains($0) }
    }

    private static func isAIFooterChromeLine(_ stripped: String) -> Bool {
        if TerminalTitleResolver.looksLikeTUIStatusOrChrome(stripped) { return true }
        let lower = stripped.lowercased()
        let extraFooterMarkers = [
            "context left", "ctrl+p commands", "tab to switch",
            "gpt-5", "gpt-4", "o3-", "o4-mini", "gemini-2", "gemini-3",
            "yolo mode", "sandbox", "no sandbox",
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
