import Foundation
import SwiftTerm
import SSHMonCore
import SSHMonSSHMac

/// Tracks OSC 7 directory reports, `cd` command inference, prompt prefix paths, and live CWD probes for SFTP sync.
@MainActor
final class TerminalDirectoryTracker {
    var oscPromptDirectory = ""
    private(set) var directoryChangeSeq: UInt64 = 0
    private var directoryProbeTask: Task<Void, Never>?
    private var directoryProbeToken = UUID()

    func recordDirectorySequenceIncrement() {
        directoryChangeSeq &+= 1
    }

    func cancelProbe() {
        directoryProbeToken = UUID()
        directoryProbeTask?.cancel()
        directoryProbeTask = nil
    }

    func resetForStart(preserveInitialPromptDir: Bool) {
        if !preserveInitialPromptDir {
            oscPromptDirectory = ""
        }
        cancelProbe()
    }

    func resetForStop() {
        oscPromptDirectory = ""
        cancelProbe()
    }

    static func parseOSC7Path(_ rawDirectory: String) -> String {
        if let url = URL(string: rawDirectory), url.scheme?.lowercased() == "file" {
            return url.path
        }
        return rawDirectory
    }

    static func buildInitialDirectoryCommand(_ directory: String) -> String? {
        let cleaned = String(
            directory.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned != "~" else { return nil }
        if cleaned.hasPrefix("~/") {
            let sub = String(cleaned.dropFirst(2))
            guard !sub.isEmpty else { return nil }
            let escapedSub = sub.replacingOccurrences(of: "'", with: "'\\''")
            return "cd -- \"$HOME\"/'\(escapedSub)'"
        }
        return "cd -- \(SSHShellView.shellEscapePath(cleaned))"
    }

    static func shortenDirectory(_ raw: String, username: String = "") -> String {
        var path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return "" }
        if !username.isEmpty {
            for homePrefix in ["/home/\(username)", "/Users/\(username)"] {
                if path == homePrefix {
                    path = "~"
                    break
                } else if path.hasPrefix(homePrefix + "/") {
                    path = "~" + path.dropFirst(homePrefix.count)
                    break
                }
            }
        }
        if path == "/root" {
            path = "~"
        } else if path.hasPrefix("/root/") {
            path = "~/" + path.dropFirst(6)
        }
        if path.count <= 18 { return path }
        let isHome = path.hasPrefix("~/")
        let components = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        if components.count >= 2 {
            let tail = components.suffix(2).joined(separator: "/")
            let formatted = isHome ? "~/…/\(tail)" : "…/\(tail)"
            if formatted.count <= 22 { return formatted }
        }
        if let last = components.last {
            return String((isHome ? "~/…/\(last)" : "…/\(last)").prefix(22))
        }
        return String(path.prefix(18))
    }

    private static let powerShellPromptRegex = try? NSRegularExpression(
        pattern: #"^PS\s+([A-Za-z]:[\\/][^\r\n>]*?)>$"#
    )
    private static let cmdPromptRegex = try? NSRegularExpression(
        pattern: #"^([A-Za-z]:[\\/][^\r\n>]*?)>$"#
    )
    private static let bracketPromptRegex = try? NSRegularExpression(
        pattern: #"^\[[^\]@]+@[^\]:\s]+\s+([~/][^\]]*)\][\$#%]$"#
    )
    private static let posixPromptRegex = try? NSRegularExpression(
        pattern: #"^[^@\s]+@[^:\s]+(?::|\s+)([~/][^\$#%❯➜>]*?)\s*[\$#%❯➜>]$"#
    )
    private static let promptBoxChars = CharacterSet(charactersIn: "│┃▏╭╮╰╯─━").union(.whitespaces)

    static func extractDirectoryFromPromptPrefix(_ rawPrefix: String) -> String? {
        let trimmed = SSHOutputSanitizer.clean(rawPrefix).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let fullRange = NSRange(trimmed.startIndex..., in: trimmed)

        // Windows PowerShell: `PS C:\Users\Admin\Downloads>`
        if let psRegex = powerShellPromptRegex,
           let m = psRegex.firstMatch(in: trimmed, range: fullRange),
           let r = Range(m.range(at: 1), in: trimmed) {
            let inner = trimmed[r].trimmingCharacters(in: .whitespaces)
            return inner.isEmpty ? nil : inner
        }
        // Windows CMD: `C:\Users\Admin>`
        if let cmdRegex = cmdPromptRegex,
           let m = cmdRegex.firstMatch(in: trimmed, range: fullRange),
           let r = Range(m.range(at: 1), in: trimmed) {
            let inner = trimmed[r].trimmingCharacters(in: .whitespaces)
            return inner.isEmpty ? nil : inner
        }
        // Classic `[user@host /var/log]#` or `[root@db ~/app]$`
        if let bracketRegex = bracketPromptRegex,
           let m = bracketRegex.firstMatch(in: trimmed, range: fullRange),
           let r = Range(m.range(at: 1), in: trimmed) {
            return String(trimmed[r]).trimmingCharacters(in: .whitespaces)
        }
        // Standard `user@host:/var/log$` or `user@host:~/app %` or `user@host ~/Downloads %`
        if let posixRegex = posixPromptRegex,
           let m = posixRegex.firstMatch(in: trimmed, range: fullRange),
           let r = Range(m.range(at: 1), in: trimmed) {
            let path = String(trimmed[r]).trimmingCharacters(in: .whitespaces)
            return path.isEmpty ? nil : path
        }
        return nil
    }

    static func extractCDTarget(fromEchoedRow rawRow: String) -> String? {
        guard let commandLine = TerminalTitleResolver.extractCommandAfterPrompt(fromEchoedRow: rawRow) else { return nil }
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
            let args = TerminalTitleResolver.parseShellWords(rest)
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

    private static func activeScreenLine(_ term: Terminal, screenRow: Int) -> BufferLine? {
        term.getActiveLine(row: screenRow)
    }

    private static func promptPrefixBeforeCursor(in term: Terminal) -> String? {
        let col = max(0, term.buffer.x)
        guard col > 0, let line = activeScreenLine(term, screenRow: term.buffer.y) else { return nil }
        let raw = line.translateToString(
            trimRight: true,
            startCol: 0,
            endCol: col,
            skipNullCellsFollowingWide: true
        )
        let cleaned = String(raw.unicodeScalars.filter { $0.value != 0 })
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    static func extractCurrentCursorPromptDirectory(from terminal: SSHShellView) -> String? {
        guard let prefix = promptPrefixBeforeCursor(in: terminal.getTerminal()) else { return nil }
        return extractDirectoryFromPromptPrefix(prefix)
    }

    static func looksLikeIdlePromptBeforeCursor(in terminal: SSHShellView) -> Bool {
        let term = terminal.getTerminal()
        guard let prefix = promptPrefixBeforeCursor(in: term) else { return false }
        guard let last = prefix.last,
              (last == "$" || last == "#" || last == "%" || last == "❯" || last == "➜" || last == ">" || last == "λ" || last == "›") else {
            return false
        }
        if term.buffer.y + 1 < term.rows {
            for row in (term.buffer.y + 1)..<term.rows {
                if let below = activeScreenLine(term, screenRow: row)?
                    .translateToString(trimRight: true, skipNullCellsFollowingWide: true),
                   !below.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return false
                }
            }
        }
        return true
    }

    static func looksLikeShellPromptReturnBeforeCursor(in terminal: SSHShellView) -> Bool {
        let term = terminal.getTerminal()
        guard let prefix = promptPrefixBeforeCursor(in: term) else { return false }
        guard let last = prefix.last else { return false }
        if last == "$" || last == "%" {
            return true
        }
        if last == "#" && !prefix.hasSuffix("=#") && !prefix.hasSuffix("-#") {
            return true
        }
        if extractDirectoryFromPromptPrefix(prefix) != nil {
            return true
        }
        // AI CLIs (Claude Code / Codex / Gemini) also render bare `❯` prompts, often framed by box rules (`───`/`│`).
        // Only treat `❯` / `➜` / `λ` as a shell prompt return when it carries shell prompt context
        // (either non-box text before the glyph or a non-rule 2-line p10k/Starship header directly above).
        if last == "❯" || last == "➜" || last == "λ" {
            let beforeGlyph = String(prefix.dropLast()).trimmingCharacters(in: promptBoxChars)
            if !beforeGlyph.isEmpty {
                return true
            }
            if term.buffer.y > 0,
               let aboveRaw = activeScreenLine(term, screenRow: term.buffer.y - 1)?
                   .translateToString(trimRight: true, skipNullCellsFollowingWide: true) {
                let above = aboveRaw.trimmingCharacters(in: .whitespacesAndNewlines)
                let strippedRule = above.trimmingCharacters(in: promptBoxChars)
                if !strippedRule.isEmpty && !TerminalTitleResolver.looksLikeTUIStatusOrChrome(above) {
                    if above.contains("~") || above.contains("/") || above.contains("@") || above.contains("git:") {
                        return true
                    }
                }
            }
            return false
        }
        return false
    }

    func schedulePostCommandDirectorySync(
        cdTarget: String?,
        delayMilliseconds: Int,
        session: SSHTerminalSession,
        isStillCurrentGeneration: @escaping @MainActor () -> Bool,
        activeConnectionProvider: @escaping @MainActor () -> SSHInteractiveConnection?,
        onPublishVerified: @escaping @MainActor (String) -> Void,
        onHeuristicFallback: @escaping @MainActor (String) -> Void
    ) {
        guard !session.isDemo, session.status == .connected else { return }
        guard cdTarget != nil || session.shouldLiveSyncDirectory?() == true else { return }
        directoryProbeTask?.cancel()
        let baselineSeq = directoryChangeSeq
        let token = UUID()
        directoryProbeToken = token
        directoryProbeTask = Task { @MainActor [weak self, weak session] in
            defer {
                if let self, self.directoryProbeToken == token {
                    self.directoryProbeTask = nil
                }
            }
            if delayMilliseconds > 0 {
                do { try await Task.sleep(for: .milliseconds(delayMilliseconds)) } catch { return }
            }
            guard let self, let session, !Task.isCancelled,
                  self.directoryProbeToken == token,
                  isStillCurrentGeneration(),
                  session.status == .connected else { return }

            if self.directoryChangeSeq != baselineSeq {
                return
            }

            if let activeConnection = activeConnectionProvider() {
                guard cdTarget != nil || session.shouldLiveSyncDirectory?() == true else { return }
                if let probed = await activeConnection.probeInteractiveDirectory(),
                   !Task.isCancelled,
                   isStillCurrentGeneration(),
                   !probed.isEmpty {
                    onPublishVerified(probed)
                    return
                }
            }

            if self.directoryChangeSeq != baselineSeq {
                return
            }

            if !session.terminal.isAlternateScreen,
               let promptPath = Self.extractCurrentCursorPromptDirectory(from: session.terminal) {
                onPublishVerified(promptPath)
                return
            }

            if let cdTarget {
                onHeuristicFallback(cdTarget)
            }
        }
    }
}
