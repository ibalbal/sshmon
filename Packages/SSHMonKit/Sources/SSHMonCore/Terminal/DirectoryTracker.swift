// Sources: TerminalDirectoryTracker and SSHTerminalSession+TitleAndDirectory (macOS).
import Foundation

public struct DirectoryTracker: TerminalSessionPlugin {
    public var stateKey: WritableKeyPath<TerminalSessionState, String?> { \.workingDirectory }
    public var screenProbeInterval: Duration? { .milliseconds(250) }

    private var directory: String?
    private var gate = TerminalProbeGate()
    private var awaitingPrompt = true
    // As in the App, SFTP must verify a cd argument before using it. A failed cd
    // or a relative path must never replace a reported working directory.
    private(set) var unverifiedCDTarget: String?

    public init() {}

    mutating func restore(directory: String?) {
        self.directory = directory
        self.unverifiedCDTarget = nil
        self.awaitingPrompt = (directory == nil)
    }

    public mutating func handle(
        _ signal: TerminalSignal, screen: any TerminalScreenReader, now: ContinuousClock.Instant
    ) -> String?? {
        gate.observe(signal)
        let path: String
        switch signal {
        case .link(.shellReplaced), .link(.attached(resumed: false)):
            directory = nil
            unverifiedCDTarget = nil
            awaitingPrompt = true
            return .some(nil)
        case .link(.ended), .link(.daemonRestarting), .link(.reconnecting):
            awaitingPrompt = false
            unverifiedCDTarget = nil
            return nil
        case .workingDirectory(let url):
            path = Self.parseOSC7Path(url.absoluteString)
        case .title(let raw):
            guard !screen.isAlternateScreen,
                  let value = TitleResolver.parseTitle(raw, screen: screen)?.directory else { return nil }
            path = value
        case .userInput(.enter):
            guard gate.canRead, !screen.isAlternateScreen, !screen.hasKittyKeyboardFlags else { return nil }
            unverifiedCDTarget = Self.extractCDTarget(fromEchoedRow: TitleResolver.submittedRow(screen, interactive: false))
            awaitingPrompt = true
            return nil
        case .semanticMark(.commandFinished(let status)):
            if let status, status != 0 { unverifiedCDTarget = nil }
            awaitingPrompt = true
            return nil
        case .semanticMark(.promptStart), .alternateScreen(false):
            awaitingPrompt = true
            return nil
        case .outputBatch(let count) where count > 0 && directory == nil:
            awaitingPrompt = true
            return nil
        case .probeTick:
            guard awaitingPrompt, gate.canRead, !screen.isAlternateScreen, !screen.hasKittyKeyboardFlags,
                  !screen.isCursorHidden, !screen.isMouseModeActive,
                  Self.looksLikeIdlePromptBeforeCursor(in: screen),
                  let value = Self.extractDirectoryFromPromptPrefix(screen.cursorPrefix) else { return nil }
            path = value
        default:
            return nil
        }

        let cleaned = String(SSHOutputSanitizer.clean(path).unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0)
        }).trimmingCharacters(in: .whitespacesAndNewlines)
        let next = cleaned.isEmpty ? nil : String(cleaned.prefix(4_096))
        awaitingPrompt = false
        unverifiedCDTarget = nil
        guard next != directory else { return nil }
        directory = next
        return .some(next)
    }

    static func parseOSC7Path(_ rawDirectory: String) -> String {
        if let url = URL(string: rawDirectory), url.scheme?.lowercased() == "file" {
            return url.path
        }
        return rawDirectory
    }

    /// TerminalDirectoryTracker.buildInitialDirectoryCommand with SSHShellView's
    /// path quoting. Only the explicit home prefix is expanded by the shell.
    static func buildInitialDirectoryCommand(_ directory: String) -> String? {
        let path = String(directory.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty, path != "~", path != "~/" else { return nil }
        if path.hasPrefix("~/") {
            return "cd -- \"$HOME\"/" + TerminalSnippet.shellSingleQuote(String(path.dropFirst(2)))
        }
        return "cd -- " + TerminalSnippet.shellSingleQuote(path)
    }

    static func extractDirectoryFromPromptPrefix(_ rawPrefix: String) -> String? {
        let text = SSHOutputSanitizer.clean(rawPrefix).trimmingCharacters(in: .whitespacesAndNewlines)
        // PowerShell, CMD, [user@host ~/dir]$ and user@host:~/dir %.
        let path: Substring
        if let match = text.wholeMatch(of: #/(?:PS\s+)?([A-Za-z]:[\\/][^\r\n>]*?)>/#) {
            path = match.1
        } else if let match = text.wholeMatch(of: #/\[[^\]@]+@[^\]:\s]+\s+([~/][^\]]*)\][$#%]/#) {
            path = match.1
        } else if let match = text.wholeMatch(of: #/[^@\s]+@[^:\s]+(?::|\s+)([~/][^$#%❯➜>]*?)\s*[$#%❯➜>]/#) {
            path = match.1
        } else {
            return nil
        }
        return path.trimmingCharacters(in: .whitespaces)
    }

    static func looksLikeIdlePromptBeforeCursor(in screen: any TerminalScreenReader) -> Bool {
        let lines = screen.visibleLines
        guard lines.indices.contains(screen.cursorRow),
              let last = screen.cursorPrefix.trimmingCharacters(in: .whitespacesAndNewlines).last,
              "$#%❯➜>λ›".contains(last) else { return false }
        return lines.dropFirst(screen.cursorRow + 1).allSatisfy {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    static func looksLikeShellPromptReturnBeforeCursor(in screen: any TerminalScreenReader) -> Bool {
        let prefix = screen.cursorPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = prefix.last else { return false }
        if last == "$" || last == "%" { return true }
        if last == "#" && !prefix.hasSuffix("=#") && !prefix.hasSuffix("-#") { return true }
        if extractDirectoryFromPromptPrefix(prefix) != nil { return true }

        // A bare AI composer glyph framed by box rules is not a shell prompt.
        guard "❯➜λ".contains(last) else { return false }
        let box = CharacterSet(charactersIn: "│┃▏╭╮╰╯─━").union(.whitespaces)
        if !prefix.dropLast().trimmingCharacters(in: box).isEmpty { return true }
        let lines = screen.visibleLines
        guard screen.cursorRow > 0, lines.indices.contains(screen.cursorRow) else { return false }
        let above = lines[screen.cursorRow - 1].trimmingCharacters(in: .whitespacesAndNewlines)
        return !above.trimmingCharacters(in: box).isEmpty && !TitleResolver.looksLikeTUIStatusOrChrome(above)
            && ["~", "/", "@", "git:"].contains(where: above.contains)
    }

    static func extractCDTarget(fromEchoedRow rawRow: String) -> String? {
        guard let commandLine = TitleResolver.extractCommandAfterPrompt(fromEchoedRow: rawRow) else { return nil }
        let segments = commandLine
            .replacingOccurrences(of: "&&", with: "\n")
            .replacingOccurrences(of: ";", with: "\n")
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        var lastTarget: String?
        for segment in segments {
            guard segment == "cd" || segment.hasPrefix("cd ") || segment.hasPrefix("cd\t") else { continue }
            let rest = String(segment.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            if rest.isEmpty {
                lastTarget = "~"
                continue
            }
            let args = TitleResolver.parseShellWords(rest)
            var idx = 0
            while idx < args.count {
                let tok = args[idx]
                if tok == "--" { idx += 1; break }
                if tok == "-P" || tok == "-L" || tok == "-e" || tok == "-@" {
                    idx += 1
                    continue
                }
                break
            }
            guard idx < args.count else {
                lastTarget = "~"
                continue
            }
            var target = args[idx]
            if target == "$HOME" || target == "${HOME}" {
                target = "~"
            } else if target.hasPrefix("$HOME/") {
                target = "~/" + target.dropFirst(6)
            } else if target.hasPrefix("${HOME}/") {
                target = "~/" + target.dropFirst(8)
            }
            if target.contains("$") || target.contains("`") {
                continue
            }
            lastTarget = target
        }
        return lastTarget
    }
}
