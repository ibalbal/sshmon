import Foundation

/// Live semantic / AI CLI activity classification for iOS terminal sessions
/// (Claude Code, Gemini CLI, Codex CLI, Aider, and interactive shells).
public enum MobileTerminalActivityState: Equatable, Sendable {
    case idle
    case runningCommand
    case aiWorking(summary: String)
    case aiWaitingApproval(summary: String)

    public var isAIActive: Bool {
        switch self {
        case .aiWorking, .aiWaitingApproval: return true
        case .idle, .runningCommand: return false
        }
    }

    public var isWaitingApproval: Bool {
        if case .aiWaitingApproval = self { return true }
        return false
    }

    public var shortBadgeText: String? {
        switch self {
        case .idle: return nil
        case .runningCommand: return "运行中"
        case .aiWorking(let summary): return summary.isEmpty ? "AI 思考中" : summary
        case .aiWaitingApproval: return "AI 待确认"
        }
    }
}

public enum MobileAICLIActivityDetector {
    private static let boxAndSpaceChars: CharacterSet = {
        var cs = CharacterSet.whitespacesAndNewlines
        cs.insert(charactersIn: "│┃┆┇┊┋╎╏║▏▕─━┌┐└┘├┤┬┴┼╭╮╯╰")
        return cs
    }()

    /// Analyzes recent terminal viewport lines (bottom 14 non-empty lines) and classifies AI CLI state + localhost dev port.
    public static func analyzeViewport(text: String) -> (activity: MobileTerminalActivityState, detectedLocalhostPort: Int?) {
        let rawLines = text
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: boxAndSpaceChars) }
        let nonEmpty = rawLines.filter { !$0.isEmpty }
        let tail = Array(nonEmpty.suffix(14))

        let port = detectRecentLocalhostPort(in: tail)
        guard !tail.isEmpty else { return (.idle, port) }

        if let approvalPrompt = detectApprovalPrompt(in: tail) {
            return (.aiWaitingApproval(summary: approvalPrompt), port)
        }

        if let busySummary = detectAIWorkingSpinner(in: tail) {
            return (.aiWorking(summary: busySummary), port)
        }

        if let lastLine = tail.last, isShellIdlePrompt(lastLine) {
            return (.idle, port)
        }

        return (.idle, port)
    }

    public static func detectRecentLocalhostPort(in lines: [String]) -> Int? {
        guard let regex = try? NSRegularExpression(
            pattern: #"(?:https?://)?(?:localhost|127\.0\.0\.1|0\.0\.0\.0):(\d{2,5})\b"#,
            options: [.caseInsensitive]
        ) else { return nil }

        for line in lines.reversed() {
            let ns = line as NSString
            let matches = regex.matches(in: line, range: NSRange(location: 0, length: ns.length))
            for m in matches.reversed() where m.numberOfRanges >= 2 {
                if let port = Int(ns.substring(with: m.range(at: 1))),
                   (1024...65535).contains(port),
                   port != 22 {
                    return port
                }
            }
        }
        return nil
    }

    private static func detectApprovalPrompt(in lines: [String]) -> String? {
        let approvalMarkers = [
            "do you want to proceed",
            "do you want to make this edit",
            "do you want to run",
            "do you want to create",
            "do you want to overwrite",
            "do you want to execute",
            "would you like to run",
            "would you like to proceed",
            "allow execution of",
            "allow this tool",
            "waiting for approval",
            "waiting for confirmation",
            "press enter to confirm",
            "confirm or esc to cancel",
            "esc to reject",
            "esc to deny",
        ]

        var sawYesChoice = false
        var sawNoChoice = false

        for (idx, line) in lines.enumerated() {
            let lower = line.lowercased()
            if approvalMarkers.contains(where: { lower.contains($0) }) {
                return String(line.prefix(48))
            }
            if lower.contains("enter to confirm") && lower.contains("esc to cancel") {
                return "等待回车确认执行"
            }
            if lines.count - 1 - idx <= 2 && line.count <= 120 {
                if lower.contains("(y/n)") || lower.contains("[y/n]") || lower.contains("[yes/no]") {
                    return String(line.prefix(48))
                }
            }
            let cleaned = stripChoicePrefix(lower)
            if cleaned.hasPrefix("1. yes") || cleaned.hasPrefix("yes, allow") || cleaned.hasPrefix("yes, proceed") || cleaned.hasPrefix("allow once") {
                sawYesChoice = true
            }
            if cleaned.hasPrefix("2. no") || cleaned.hasPrefix("3. no") || cleaned.hasPrefix("no, ") || cleaned == "deny" {
                sawNoChoice = true
            }
        }

        if sawYesChoice && sawNoChoice {
            return "AI 工具执行待拍板"
        }
        return nil
    }

    private static func stripChoicePrefix(_ s: String) -> String {
        var idx = s.startIndex
        let prefixes: Set<Character> = [">", "❯", "▸", "▶", "•", "*", "-"]
        while idx < s.endIndex && (prefixes.contains(s[idx]) || s[idx].isWhitespace) {
            idx = s.index(after: idx)
        }
        return String(s[idx...])
    }

    private static func detectAIWorkingSpinner(in lines: [String]) -> String? {
        let interruptMarkers = [
            "esc to interrupt",
            "ctrl+c to interrupt",
            "ctrl-c to interrupt",
            "(esc to cancel,",
            "(esc to cancel ·",
        ]

        for (idx, line) in lines.enumerated() {
            let lower = line.lowercased()
            let distFromBottom = lines.count - 1 - idx

            if interruptMarkers.contains(where: { lower.contains($0) }) {
                return "AI 执行中"
            }

            guard let firstScalar = line.unicodeScalars.first else { continue }
            let v = firstScalar.value

            // Braille spinner (`U+2801...U+28FF`) or Claude/Gemini sparkle near bottom
            if (0x2801...0x28FF).contains(v) && distFromBottom <= 4 {
                return "AI 思考中"
            }

            let isSparkle = v == 0x2733 || v == 0x2736 || v == 0x273B || v == 0x273D || v == 0x2722 || v == 0x2726
            if isSparkle && distFromBottom <= 4 && (line.contains("…") || line.contains("...")) {
                return "AI 推理中"
            }

            if v == 0x23BF && lower.contains("running") {
                return "AI 运行工具"
            }
        }
        return nil
    }

    private static func isShellIdlePrompt(_ line: String) -> Bool {
        guard let last = line.last else { return false }
        return last == "$" || last == "#" || last == "%" || last == "❯" || last == "➜"
    }
}
