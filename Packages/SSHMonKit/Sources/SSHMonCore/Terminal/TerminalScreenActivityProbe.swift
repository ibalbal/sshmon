import Foundation

/// High-level activity cue observed directly on the live terminal viewport (Tier-3 heuristic probe).
public enum TerminalScreenActivitySignal: Equatable, Sendable {
    case none
    /// Active AI CLI execution/thinking/tool-running status line (e.g. `esc to interrupt`, live spinner).
    case aiBusy
    /// Interactive confirmation/permission/approval widget waiting for explicit user choice.
    case aiWaitingApproval
    /// Idle AI CLI composer/input prompt with no active busy or approval cues.
    case aiIdlePrompt
    /// Returned to an ordinary shell prompt (`user@host:~/dir$ `) with TUI modes off.
    case shellPromptReturn
}

/// Canonical Agent CLI identity recognized by the Tier-3 screen probe (aligned with locked 5-CLI set).
public enum TerminalDetectedAgent: String, Codable, Equatable, Hashable, CaseIterable, Sendable {
    case claude
    case codex
    case gemini
    case agy
    case opencode
    case other
}

/// Settled semantic viewport activity state shared by iOS and lightweight Tier-3 observers.
/// Note: contains only reachable states (dead `.runningCommand` branch removed).
public enum TerminalViewportActivityState: Equatable, Sendable {
    case idle
    case aiWorking(summary: String)
    case aiWaitingApproval(summary: String)

    public var isAIActive: Bool {
        switch self {
        case .aiWorking, .aiWaitingApproval: return true
        case .idle: return false
        }
    }

    public var isWaitingApproval: Bool {
        if case .aiWaitingApproval = self { return true }
        return false
    }

    public var shortBadgeText: String? {
        switch self {
        case .idle: return nil
        case .aiWorking(let summary): return summary.isEmpty ? "AI 思考中" : summary
        case .aiWaitingApproval: return "AI 待确认"
        }
    }
}

/// Pure, testable snapshot of the live bottom viewport region used by `TerminalScreenActivityProbe`.
public struct TerminalScreenSnapshot: Equatable, Sendable {
    public let bottomLines: [String]
    public let cursorLineIndex: Int?
    public let cursorColumn: Int
    public let isCursorHidden: Bool
    public let isAlternateScreen: Bool
    public let hasKittyKeyboardFlags: Bool
    public let isMouseModeActive: Bool
    public let looksLikeIdleShellPromptAtCursor: Bool
    public let looksLikeShellPromptReturnAtCursor: Bool
    public let isSynchronizedOutputActive: Bool

    public init(
        bottomLines: [String],
        cursorLineIndex: Int? = nil,
        cursorColumn: Int = 0,
        isCursorHidden: Bool = false,
        isAlternateScreen: Bool = false,
        hasKittyKeyboardFlags: Bool = false,
        isMouseModeActive: Bool = false,
        looksLikeIdleShellPromptAtCursor: Bool = false,
        looksLikeShellPromptReturnAtCursor: Bool = false,
        isSynchronizedOutputActive: Bool = false
    ) {
        self.bottomLines = bottomLines
        self.cursorLineIndex = cursorLineIndex
        self.cursorColumn = cursorColumn
        self.isCursorHidden = isCursorHidden
        self.isAlternateScreen = isAlternateScreen
        self.hasKittyKeyboardFlags = hasKittyKeyboardFlags
        self.isMouseModeActive = isMouseModeActive
        self.looksLikeIdleShellPromptAtCursor = looksLikeIdleShellPromptAtCursor
        self.looksLikeShellPromptReturnAtCursor = looksLikeShellPromptReturnAtCursor
        self.isSynchronizedOutputActive = isSynchronizedOutputActive
    }
}

/// Combined Tier-3 viewport probe result including signal, user-facing state, detected CLI, and localhost port.
public struct TerminalViewportAnalysis: Equatable, Sendable {
    public let signal: TerminalScreenActivitySignal
    public let activity: TerminalViewportActivityState
    public let detectedAgent: TerminalDetectedAgent?
    public let detectedLocalhostPort: Int?

    public init(
        signal: TerminalScreenActivitySignal,
        activity: TerminalViewportActivityState,
        detectedAgent: TerminalDetectedAgent? = nil,
        detectedLocalhostPort: Int? = nil
    ) {
        self.signal = signal
        self.activity = activity
        self.detectedAgent = detectedAgent
        self.detectedLocalhostPort = detectedLocalhostPort
    }
}

/// Cross-platform Tier-3 heuristic classifier for Agent CLIs
/// (`claude`, `codex`, `gemini`, `agy`, `opencode`, and `aider`) plus localhost dev-server port extraction.
public enum TerminalScreenActivityProbe {
    public static let maxInspectedNonEmptyRows = 12
    public static let defaultViewportTailRows = 14

    static let boxAndSpaceChars = CharacterSet(
        charactersIn: "│┃┆┇┊┋╎╏║▏▕╭╮╰╯┌┐└┘├┤┬┴┼─━═╌╍┄┅┈┉"
    ).union(.whitespacesAndNewlines)
    static let boxRuleChars = CharacterSet(
        charactersIn: "─━═╌╍┄┅┈┉╭╮╰╯┌┐└┘├┤┬┴┼│┃┆┇┊┋╎╏║▏▕ "
    )
    static let chromeBoxChars = CharacterSet(
        charactersIn: "│┃┆┇┊┋╎╏║▏▕╭╮╰╯┌┐└┘├┤┬┴┼─━═╌╍┄┅┈┉▀▄█░▒▓"
    ).union(.whitespacesAndNewlines)
    static let promptGlyphs: Set<Character> = ["❯", "›", "➜", ">", "λ"]
    static let selectionGlyphs: Set<Character> = ["❯", "›", "●", "▸", "▶", "•", ">", "*", "-"]

    struct ComposerRegion {
        let promptIndex: Int
        let topBorderIndex: Int
        let hasAIChrome: Bool
    }

    /// Returns `true` when raw terminal text contains a DEC 2026 begin-sync marker (`ESC[?2026h`)
    /// without a subsequent end-sync marker (`ESC[?2026l`).
    public static func containsUnclosedSynchronizedOutput(_ text: String) -> Bool {
        guard let lastBegin = text.range(of: "\u{001B}[?2026h", options: .backwards) else {
            return false
        }
        guard let lastEnd = text.range(of: "\u{001B}[?2026l", options: .backwards) else {
            return true
        }
        return lastBegin.lowerBound > lastEnd.lowerBound
    }

    /// Classifies a live snapshot, returning `nil` if DEC 2026 synchronized output is in flight.
    public static func classifyIfStable(_ snapshot: TerminalScreenSnapshot) -> TerminalScreenActivitySignal? {
        guard !snapshot.isSynchronizedOutputActive else { return nil }
        return classify(snapshot)
    }

    /// Pure classifier operating solely on a `TerminalScreenSnapshot`.
    /// Returns `.none` during DEC 2026 synchronized output (`isSynchronizedOutputActive == true`).
    public static func classify(_ snapshot: TerminalScreenSnapshot) -> TerminalScreenActivitySignal {
        guard !snapshot.isSynchronizedOutputActive else { return .none }
        return classifyDetailed(snapshot).signal
    }

    /// Produces a full viewport analysis (signal, display activity state, detected CLI, localhost port),
    /// returning `nil` while DEC 2026 synchronized output is active.
    public static func analyze(_ snapshot: TerminalScreenSnapshot) -> TerminalViewportAnalysis? {
        guard !snapshot.isSynchronizedOutputActive else { return nil }
        let port = detectRecentLocalhostPort(in: snapshot.bottomLines)
        let agent = detectAgent(in: snapshot.bottomLines)
        let detail = classifyDetailed(snapshot)
        let activity: TerminalViewportActivityState
        switch detail.signal {
        case .aiWaitingApproval:
            activity = .aiWaitingApproval(summary: detail.summary ?? "AI 工具执行待拍板")
        case .aiBusy:
            activity = .aiWorking(summary: detail.summary ?? "AI 执行中")
        case .none, .aiIdlePrompt, .shellPromptReturn:
            activity = .idle
        }
        return TerminalViewportAnalysis(
            signal: detail.signal,
            activity: activity,
            detectedAgent: agent,
            detectedLocalhostPort: port
        )
    }

    /// Analyzes raw viewport text (bottom `maxRows` non-empty lines).
    /// Returns `nil` when `isSynchronizedOutputActive` is true or `text` holds an unclosed DEC 2026 frame.
    public static func analyzeViewport(
        text: String,
        isSynchronizedOutputActive: Bool = false,
        isAlternateScreen: Bool = false,
        hasKittyKeyboardFlags: Bool = false,
        isCursorHidden: Bool = false,
        isMouseModeActive: Bool = false,
        maxRows: Int = defaultViewportTailRows
    ) -> TerminalViewportAnalysis? {
        guard !isSynchronizedOutputActive, !containsUnclosedSynchronizedOutput(text) else {
            return nil
        }
        let cleaned = SSHOutputSanitizer.clean(text)
        let nonEmpty = cleaned
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let tail = Array(nonEmpty.suffix(max(1, maxRows)))

        let tuiModesOff = !isAlternateScreen && !hasKittyKeyboardFlags && !isCursorHidden && !isMouseModeActive
        let lastIsShellReturn = tuiModesOff && (tail.last.map(isShellPromptReturnLine) ?? false)
        let snapshot = TerminalScreenSnapshot(
            bottomLines: tail,
            cursorLineIndex: tail.isEmpty ? nil : tail.count - 1,
            cursorColumn: tail.last?.count ?? 0,
            isCursorHidden: isCursorHidden,
            isAlternateScreen: isAlternateScreen,
            hasKittyKeyboardFlags: hasKittyKeyboardFlags,
            isMouseModeActive: isMouseModeActive,
            looksLikeIdleShellPromptAtCursor: lastIsShellReturn,
            looksLikeShellPromptReturnAtCursor: lastIsShellReturn,
            isSynchronizedOutputActive: false
        )
        return analyze(snapshot)
    }

    private static func classifyDetailed(
        _ snapshot: TerminalScreenSnapshot
    ) -> (signal: TerminalScreenActivitySignal, summary: String?) {
        let lines = snapshot.bottomLines
        guard !lines.isEmpty else { return (.none, nil) }

        let composer = findBottomComposerRegion(in: lines, snapshot: snapshot)

        // Live status/spinner window: directly above the composer (if present) or bottom-most 8 rows.
        let busyStartIndex = composer.map { max(0, $0.topBorderIndex - 3) } ?? max(0, lines.count - 8)
        let busySlice = Array(lines[busyStartIndex...])

        // 1. Unmistakable live interrupt hints (`esc to interrupt`, `ctrl+c to interrupt`, etc.) always win.
        if busySlice.contains(where: isExplicitInterruptBusyLine) {
            return (.aiBusy, "AI 执行中")
        }

        // 2. Explicit confirmation / permission widgets (checked before `esc to cancel` busy fallback
        //    so `Press enter to confirm or esc to cancel` / `Do you want to proceed?` resolves immediately).
        if composer == nil || composer?.hasAIChrome == false {
            let approvalStart = max(0, lines.count - 10)
            if let summary = detectApprovalSummary(in: Array(lines[approvalStart...])) {
                return (.aiWaitingApproval, summary)
            }
        }

        // 3. Active spinner glyphs, elapsed-timer working rows, live tool execution (`⎿ Running…`),
        //    or cancel-with-timer status lines (`(esc to cancel, 8s)`).
        for (offset, line) in busySlice.enumerated() {
            let distanceFromBottom = (lines.count - 1) - (busyStartIndex + offset)
            if let summary = activeSpinnerOrStatusSummary(line, distanceFromBottom: distanceFromBottom) {
                return (.aiBusy, summary)
            }
        }

        // 4. Clean return to a normal shell prompt (TUI modes off).
        if !snapshot.isAlternateScreen,
           !snapshot.hasKittyKeyboardFlags,
           !snapshot.isCursorHidden,
           !snapshot.isMouseModeActive,
           snapshot.looksLikeIdleShellPromptAtCursor,
           snapshot.looksLikeShellPromptReturnAtCursor {
            return (.shellPromptReturn, nil)
        }

        // 5. Confirmed idle AI CLI composer prompt.
        //    Inside alternate screen, require explicit AI chrome so vim/htop/less never misclassify.
        if let composer, !snapshot.isAlternateScreen || composer.hasAIChrome {
            return (.aiIdlePrompt, nil)
        }

        return (.none, nil)
    }
}
