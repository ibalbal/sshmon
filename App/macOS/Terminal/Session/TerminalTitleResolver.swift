import Foundation
import SSHMonCore
import SSHMonShared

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
        // Leading Busy AI Glyph (`◐`..`◕`, `◰`..`◷`, Braille `U+2801...U+28FF`, `✦`, `✧`, `✶`, `✻`, `✽`, `✢`, `⏳`, `⌛`, `🔄`, `⏲`)
        if (0x25D0...0x25D5).contains(v)
            || (0x25F0...0x25F7).contains(v)
            || (0x2801...0x28FF).contains(v)
            || v == 0x2726 || v == 0x2727 || v == 0x2736 || v == 0x273B || v == 0x273D || v == 0x2722
            || v == 0x23F3 || v == 0x231B || v == 0x1F504 || v == 0x23F2 {
            return .busy
        }
        let lowerBody = rawBody.lowercased()
        let idlePhrases = [
            " - ready", "— ready", "action required",
            "waiting for input", "waiting for approval", "needs approval"
        ]
        if idlePhrases.contains(where: { lowerBody.contains($0) }) {
            return .idle
        }
        let busyPhrases = [
            "working...", "working…", " - working", "— working",
            "thinking...", "thinking…", " - thinking", "— thinking",
            "running...", "running…", " - running", "— running",
            "generating...", "generating…"
        ]
        if busyPhrases.contains(where: { lowerBody.contains($0) }) {
            return .busy
        }
        return .none
    }

    static func isMultiplexerCommand(_ rawCommand: String) -> Bool {
        let trimmed = rawCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let firstToken = String(trimmed.split(whereSeparator: \.isWhitespace).first ?? Substring(trimmed))
        let base = (firstToken as NSString).lastPathComponent.lowercased()
        return base == "tmux" || base == "screen" || base == "zellij"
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
        case .daemonRestarting:
            return L10n.tr("连接服务重启中…")
        case .failed:
            return "连接失败"
        case .ended:
            return hasStarted ? "连接已中断" : "会话已结束"
        case .preview:
            switch activityState {
            case .interactiveTUI:
                return activeCommand.isEmpty ? "全屏交互" : activeCommand
            case .waitingApproval:
                return activeCommand.isEmpty ? "AI 待拍板确认" : "\(activeCommand) · 待拍板"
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
            case .waitingApproval:
                return activeCommand.isEmpty ? "AI 待拍板确认" : "\(activeCommand) · 待拍板"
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
        case .daemonRestarting:
            return (badge, L10n.tr("连接服务重启中…"), serverPrefix, false)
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
