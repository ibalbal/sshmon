// Sources: TerminalTitleResolver(+Conversation), SSHTerminalSession+TitleAndDirectory,
// SSHTerminalSession+OutputAndActivity, SSHShellView+ResponderActions (macOS).
import Foundation

public struct TitleResolver: TerminalSessionPlugin {
    public var stateKey: WritableKeyPath<TerminalSessionState, String> { \.title }
    public var screenProbeInterval: Duration? { .milliseconds(250) }

    private var title = ""
    private var directory: String?
    private var interactive = false
    private var explicitTopic = false
    private var lastSubmission: ContinuousClock.Instant?
    private var gate = TerminalProbeGate()
    private var hasAIHint = false

    public init() {}

    mutating func restore(title: String, directory: String?) {
        self.title = title
        self.directory = directory
    }

    public mutating func handle(
        _ signal: TerminalSignal, screen: any TerminalScreenReader, now: ContinuousClock.Instant
    ) -> String? {
        gate.observe(signal)
        let previous = title
        switch signal {
        case .title(let raw):
            guard let parsed = Self.parseTitle(raw, screen: screen) else { return nil }
            if let path = parsed.directory, !screen.isAlternateScreen {
                directory = path
                if parsed.command == nil { checkShellReturn(screen, now: now) }
            } else if parsed.command == nil, parsed.directory == nil,
                      !screen.isAlternateScreen, !screen.hasKittyKeyboardFlags {
                resetTitle()
            }
            if let command = parsed.command { applyTitle(command) }
        case .workingDirectory(let url):
            directory = DirectoryTracker.parseOSC7Path(url.absoluteString)
            if !screen.isAlternateScreen {
                if interactive { checkShellReturn(screen, now: now) } else { resetTitle() }
            }
        case .userInput(.enter):
            guard gate.canRead, interactive || !screen.isAlternateScreen else { return nil }
            let row = Self.submittedRow(screen, interactive: interactive)
            if interactive {
                lastSubmission = now
                let parsed = Self.extractInteractiveCLIPromptTopic(fromEchoedRow: row)
                if parsed.isSessionReset {
                    explicitTopic = false
                    title = ""
                } else if !explicitTopic, let topic = parsed.topic,
                          title.isEmpty || Self.isGenericInteractiveCLITitle(title)
                            || (title.count <= 4 && topic.count > title.count) {
                    title = topic
                }
            } else if let summary = Self.extractCommandSummary(fromEchoedRow: row) {
                title = summary
                lastSubmission = now
                let command = Self.extractCommandAfterPrompt(fromEchoedRow: row) ?? summary
                interactive = Self.isInteractiveCLICommand(command)
            } else if !screen.isAlternateScreen {
                resetTitle()
            }
        case .probeTick where gate.canRead:
            guard !screen.isAlternateScreen else { return nil }
            if screen.hasKittyKeyboardFlags {
                interactive = true
            } else {
                let frame = ActivityDetector.snapshot(screen)
                switch TerminalScreenActivityProbe.classify(frame) {
                case .shellPromptReturn:
                    // A confirmed shell prompt wins immediately. Only OSC can be a preexec echo.
                    resetTitle()
                case .aiBusy, .aiIdlePrompt, .aiWaitingApproval:
                    hasAIHint = true
                    interactive = true
                case .none:
                    if !interactive && frame.looksLikeIdleShellPromptAtCursor { resetTitle() }
                }
            }
        case .alternateScreen(false):
            resetTitle()
            interactive = screen.hasKittyKeyboardFlags
        case .userInput(.interrupt):
            if !screen.isAlternateScreen && !interactive { resetTitle() }
        case .semanticMark(.promptStart), .semanticMark(.commandStart), .semanticMark(.commandFinished):
            guard !screen.isAlternateScreen else { return nil }
            resetTitle()
        case .link(.shellReplaced), .link(.attached(resumed: false)):
            directory = nil
            resetTitle()
            return ""
        default:
            return nil
        }
        return previous == title ? nil : title
    }

    private mutating func checkShellReturn(_ screen: any TerminalScreenReader, now: ContinuousClock.Instant) {
        if let lastSubmission, now - lastSubmission < .milliseconds(450) { return }
        guard !screen.hasKittyKeyboardFlags else { return }
        if interactive {
            guard !screen.isCursorHidden, !screen.isMouseModeActive, gate.canRead else { return }
            if hasAIHint && !(DirectoryTracker.looksLikeIdlePromptBeforeCursor(in: screen)
                && DirectoryTracker.looksLikeShellPromptReturnBeforeCursor(in: screen)) { return }
        }
        resetTitle()
    }

    private mutating func resetTitle() {
        title = ""
        interactive = false
        explicitTopic = false
        lastSubmission = nil
        hasAIHint = false
    }

    private mutating func applyTitle(_ raw: String) {
        let stripped = Self.stripLeadingCLISpinnerPrefix(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stripped.isEmpty, !Self.isRuntimeOrVersionNoise(stripped) else { return }
        if let directory, directory != "~", directory != "/",
           (directory as NSString).lastPathComponent.lowercased() == stripped.lowercased() { return }
        if Self.classifyAIOSCTitle(raw) != .none { hasAIHint = true }
        if interactive || Self.isKnownAICLITitle(raw) || Self.isInteractiveCLICommand(stripped) {
            interactive = true
            if Self.isGenericInteractiveCLITitle(stripped) {
                guard !explicitTopic, title.isEmpty || Self.isGenericInteractiveCLITitle(title) else { return }
            } else {
                explicitTopic = true
            }
        }
        title = String(stripped.prefix(Self.maxActiveCommandLength))
    }

    /// Ignore a prefix without a body and blank titles during TUI input.
    /// A pair of nils is a shell reset, subject to alternate-screen and Kitty mode.
    static func parseTitle(_ raw: String, screen: any TerminalScreenReader) -> (directory: String?, command: String?)? {
        let cleaned = cleanLabel(SSHOutputSanitizer.clean(raw)).trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty {
            return screen.isCursorHidden || screen.isMouseModeActive ? nil : (nil, nil)
        }
        let body = stripUserAtHostPrefix(cleaned)
        guard !body.isEmpty else { return nil }
        if idleShellNames.contains(body.lowercased()) { return (nil, nil) }
        let windowsPath = body.range(of: #"^[A-Za-z]:[\\/]"#, options: .regularExpression) != nil
        if classifyAIOSCTitle(body) == .none, body.hasPrefix("~") || body.hasPrefix("/") || windowsPath {
            if let (path, command) = splitCompositePathAndCommand(body), !command.isEmpty {
                let isPath = ["~", "/", "..", "…"].contains(where: command.hasPrefix)
                return (path, isPath || idleShellNames.contains(command.lowercased()) ? nil : command)
            }
            if !body.contains(" -") { return (body, nil) }
        }
        return (nil, body)
    }

    static func submittedRow(_ screen: any TerminalScreenReader, interactive: Bool) -> String {
        if interactive {
            let lines = screen.promptLines
            let trim = CharacterSet(charactersIn: "│┃▏╭╮╰╯─━═╌╍┄┅┈┉").union(.whitespacesAndNewlines)
            let glyphs: Set<Character> = ["❯", "›", "➜", ">", "λ"]
            if let last = lines.lastIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
                for row in stride(from: last, through: max(0, last - 16), by: -1) {
                    var text = lines[row].trimmingCharacters(in: trim)
                    guard let first = text.first, glyphs.contains(first), !looksLikeTUIStatusOrChrome(text) else { continue }
                    for next in lines[(row + 1)...].prefix(2) {
                        let part = next.trimmingCharacters(in: trim)
                        guard let first = part.first, !glyphs.contains(first), !looksLikeTUIStatusOrChrome(part) else { break }
                        text += " " + part
                    }
                    return text
                }
            }
            return ""
        }
        // Enter submits the entire edited row, including characters after the cursor.
        let lines = screen.visibleLines
        guard lines.indices.contains(screen.cursorRow) else { return "" }
        let row = lines[screen.cursorRow]
        if let gap = row.range(of: "    ") { return String(row[..<gap.lowerBound]) }
        return row
    }
}
