import Foundation

/// Direct-argv CLI turn specification produced by `BotCLIInvocationBuilder`.
/// Local execution passes `arguments` straight to `Foundation.Process` with zero shell interpolation.
public struct BotCLIInvocation: Equatable, Hashable, Sendable {
    public var engine: String
    public var executableName: String
    public var arguments: [String]
    public var environmentOverrides: [String: String]
    public var supportsStructuredJSON: Bool

    public init(
        engine: String? = nil,
        executableName: String,
        arguments: [String],
        environmentOverrides: [String: String] = [:],
        supportsStructuredJSON: Bool = true
    ) {
        let resolvedEngine = engine ?? executableName
        self.engine = BotCLIInvocationBuilder.resolveConcreteEngine(resolvedEngine)
        self.executableName = executableName
        self.arguments = arguments
        self.environmentOverrides = environmentOverrides
        self.supportsStructuredJSON = supportsStructuredJSON
    }
}

/// Verified CLI argument and strict POSIX shell command builder for all 5 supported engines:
/// `claude` (2.1.337), `codex` (0.169.0), `gemini` (0.68.0), `agy` (1.5.25), and `opencode` (1.18.15).
public enum BotCLIInvocationBuilder: Sendable {
    public static let concreteEngines: [String] = ["claude", "codex", "gemini", "agy", "opencode"]

    /// Resolves `"auto"` or unrecognized names to a concrete executable engine identifier (`fallback`, default `"claude"`).
    /// Callers with host discovery data should resolve `"auto"` before invoking the builder.
    public static func resolveConcreteEngine(_ engine: String, fallback: String = "claude") -> String {
        let lower = engine.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if concreteEngines.contains(lower) { return lower }
        let fb = fallback.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return concreteEngines.contains(fb) ? fb : "claude"
    }

    /// Builds a verified non-interactive streaming turn invocation (`argv` array, zero shell interpolation).
    public static func buildTurnInvocation(
        engine: String,
        prompt: String,
        workingDirectory: String = "~",
        resumeSessionRef: String? = nil,
        approvalMode: ApprovalMode = .balanced
    ) -> BotCLIInvocation {
        let concrete = resolveConcreteEngine(engine)
        let cleanPrompt = stripNUL(prompt)
        let cleanRef = sanitizeSessionRef(resumeSessionRef)
        let explicitDir = explicitNonTildeDirectory(workingDirectory)

        switch concrete {
        case "claude":
            // Claude Code 2.1.x requires `--verbose` whenever `--print` is paired with `--output-format stream-json`.
            var args = [
                "--print",
                "--verbose",
                "--output-format", "stream-json",
                "--include-partial-messages",
            ]
            if let cleanRef {
                args += ["--resume", cleanRef]
            }
            args += ["--permission-mode", claudePermissionMode(for: approvalMode)]
            args += ["--", cleanPrompt]
            return BotCLIInvocation(
                engine: "claude",
                executableName: "claude",
                arguments: args,
                environmentOverrides: [:],
                supportsStructuredJSON: true
            )

        case "codex":
            // Codex CLI 0.169.0: `codex exec resume` omits `-C`, `-s`, `--color`, and `--approve-for-me`;
            // cwd is enforced via `Process.currentDirectoryURL` locally and `cd --` remotely.
            if let cleanRef {
                var args = ["exec", "resume", "--json", "--skip-git-repo-check"]
                args += codexResumeConfigArgs(for: approvalMode)
                args += ["--", cleanRef, cleanPrompt]
                return BotCLIInvocation(
                    engine: "codex",
                    executableName: "codex",
                    arguments: args,
                    environmentOverrides: [:],
                    supportsStructuredJSON: true
                )
            }
            var args = ["exec", "--json", "--skip-git-repo-check", "--color", "never"]
            args += codexExecApprovalArgs(for: approvalMode)
            if let explicitDir {
                args += ["-C", explicitDir]
            }
            args += ["--", cleanPrompt]
            return BotCLIInvocation(
                engine: "codex",
                executableName: "codex",
                arguments: args,
                environmentOverrides: [:],
                supportsStructuredJSON: true
            )

        case "gemini":
            // Gemini CLI 0.68.0: attach prompt with `--prompt=...` so leading dashes never look like flags in yargs.
            var args = ["--output-format", "stream-json"]
            if let cleanRef {
                args += ["--resume", cleanRef]
            }
            args += ["--approval-mode", geminiApprovalMode(for: approvalMode)]
            args.append("--prompt=\(cleanPrompt)")
            return BotCLIInvocation(
                engine: "gemini",
                executableName: "gemini",
                arguments: args,
                environmentOverrides: [:],
                supportsStructuredJSON: true
            )

        case "agy":
            // Antigravity CLI 1.5.25: `--print` is a STRING option taking the prompt value directly (`--print=...`).
            var args = ["--output-format", "stream-json"]
            if let cleanRef {
                args.append("--resume=\(cleanRef)")
            }
            args += ["--mode", agyMode(for: approvalMode)]
            args.append("--print=\(cleanPrompt)")
            return BotCLIInvocation(
                engine: "agy",
                executableName: "agy",
                arguments: args,
                environmentOverrides: [:],
                supportsStructuredJSON: true
            )

        case "opencode":
            // OpenCode CLI 1.18.15: `opencode run --format json [--session <id>] [--dir <path>] [--auto] -- <msg>`.
            var args = ["run", "--format", "json"]
            if let cleanRef {
                args += ["--session", cleanRef]
            }
            if let explicitDir {
                args += ["--dir", explicitDir]
            }
            if approvalMode == .autonomous {
                args.append("--auto")
            }
            args += ["--", cleanPrompt]
            return BotCLIInvocation(
                engine: "opencode",
                executableName: "opencode",
                arguments: args,
                environmentOverrides: [:],
                supportsStructuredJSON: true
            )

        default:
            return buildTurnInvocation(
                engine: "claude",
                prompt: cleanPrompt,
                workingDirectory: workingDirectory,
                resumeSessionRef: cleanRef,
                approvalMode: approvalMode
            )
        }
    }

    /// Formats a remote POSIX shell command using strict single-quote escaping (`'...'` with `'\''`).
    /// Safe against `$(...)`, backticks, `;`, `|`, `&`, newlines, quotes, and glob metacharacters.
    public static func buildRemoteShellCommand(
        invocation: BotCLIInvocation,
        workingDirectory: String = "~",
        resolvedBinary: String? = nil,
        enrichedPATHPrefix: String? = nil
    ) -> String {
        let dirExpr = posixDirectoryExpression(workingDirectory)
        let binary = cleanBinary(resolvedBinary, fallback: invocation.executableName)
        var envMap = invocation.environmentOverrides
        let extraEnvPATH = envMap.removeValue(forKey: "PATH")

        let pathPrefix = mergedPATHPrefix(
            binaryPath: binary,
            enrichedPATHPrefix: enrichedPATHPrefix,
            additionalPATH: extraEnvPATH
        )

        var commandParts: [String] = []
        if let pathPrefix {
            commandParts.append("PATH=\(posixSingleQuote(pathPrefix)):\"$PATH\"")
        }
        for key in envMap.keys.sorted() where isValidPOSIXEnvName(key) {
            if let val = envMap[key] {
                commandParts.append("\(key)=\(posixSingleQuote(val))")
            }
        }
        commandParts.append(posixSingleQuote(binary))
        commandParts.append(contentsOf: invocation.arguments.map(posixSingleQuote))
        return "cd -- \(dirExpr) && \(commandParts.joined(separator: " ")) </dev/null"
    }

    /// Builds a strictly POSIX-quoted shell command to launch or resume an interactive CLI inside a Metal PTY tab.
    public static func buildInteractivePTYCommand(
        engine: String,
        workingDirectory: String = "~",
        resumeSessionRef: String? = nil,
        resolvedBinary: String? = nil,
        initialPrompt: String? = nil,
        approvalMode: ApprovalMode? = nil,
        enrichedPATHPrefix: String? = nil
    ) -> String {
        let concrete = resolveConcreteEngine(engine)
        let binary = cleanBinary(resolvedBinary, fallback: concrete)
        let cleanRef = sanitizeSessionRef(resumeSessionRef)
        let cleanPrompt = initialPrompt.flatMap { raw -> String? in
            let stripped = stripNUL(raw)
            return stripped.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : stripped
        }
        let explicitDir = explicitNonTildeDirectory(workingDirectory)

        var args: [String] = []
        switch concrete {
        case "claude":
            if let cleanRef {
                args += ["--resume", cleanRef]
            }
            if let approvalMode {
                args += ["--permission-mode", claudePermissionMode(for: approvalMode)]
            }
            if let cleanPrompt {
                args += ["--", cleanPrompt]
            }

        case "codex":
            if let cleanRef {
                args.append("resume")
                if let approvalMode {
                    args += codexExecApprovalArgs(for: approvalMode)
                }
                if let explicitDir {
                    args += ["-C", explicitDir]
                }
                args += ["--", cleanRef]
                if let cleanPrompt {
                    args.append(cleanPrompt)
                }
            } else {
                if let approvalMode {
                    args += codexExecApprovalArgs(for: approvalMode)
                }
                if let explicitDir {
                    args += ["-C", explicitDir]
                }
                if let cleanPrompt {
                    args += ["--", cleanPrompt]
                }
            }

        case "gemini":
            if let cleanRef {
                args += ["--resume", cleanRef]
            }
            if let approvalMode {
                args += ["--approval-mode", geminiApprovalMode(for: approvalMode)]
            }
            if let cleanPrompt {
                args.append("--prompt-interactive=\(cleanPrompt)")
            }

        case "agy":
            if let cleanRef {
                args.append("--resume=\(cleanRef)")
            }
            if let approvalMode {
                args += ["--mode", agyMode(for: approvalMode)]
            }
            if let cleanPrompt {
                args.append("--prompt-interactive=\(cleanPrompt)")
            }

        case "opencode":
            if let cleanRef {
                args += ["--session", cleanRef]
            }
            if approvalMode == .autonomous {
                args.append("--auto")
            }
            if let cleanPrompt {
                args.append("--prompt=\(cleanPrompt)")
            }

        default:
            break
        }

        let dirExpr = posixDirectoryExpression(workingDirectory)
        var parts: [String] = []
        if let pathPrefix = mergedPATHPrefix(
            binaryPath: binary,
            enrichedPATHPrefix: enrichedPATHPrefix,
            additionalPATH: nil
        ) {
            parts.append("PATH=\(posixSingleQuote(pathPrefix)):\"$PATH\"")
        }
        parts.append(posixSingleQuote(binary))
        parts.append(contentsOf: args.map(posixSingleQuote))
        return "cd -- \(dirExpr) && \(parts.joined(separator: " "))"
    }

    /// Strict POSIX single-quote wrapper stripping NUL bytes and replacing every `'` with `'\''`.
    public static func posixSingleQuote(_ value: String) -> String {
        let safe = stripNUL(value)
        if safe.isEmpty { return "''" }
        return "'" + safe.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Formats a directory argument for POSIX `cd -- <expr>`, expanding only a leading `~` or `~/`.
    public static func posixDirectoryExpression(_ workingDirectory: String) -> String {
        let trimmed = stripNUL(workingDirectory).trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "~" {
            return "\"$HOME\""
        }
        if trimmed.hasPrefix("~/") {
            let suffix = String(trimmed.dropFirst(2))
            if suffix.isEmpty { return "\"$HOME\"" }
            return "\"$HOME/\"\(posixSingleQuote(suffix))"
        }
        return posixSingleQuote(trimmed)
    }

    // MARK: - Private Helpers

    private static func claudePermissionMode(for mode: ApprovalMode) -> String {
        switch mode {
        case .strict: return "plan"
        case .balanced: return "acceptEdits"
        case .autonomous: return "auto"
        }
    }

    private static func codexExecApprovalArgs(for mode: ApprovalMode) -> [String] {
        switch mode {
        case .strict: return ["-s", "read-only"]
        case .balanced: return ["-s", "workspace-write"]
        case .autonomous: return ["--approve-for-me"]
        }
    }

    private static func codexResumeConfigArgs(for mode: ApprovalMode) -> [String] {
        switch mode {
        case .strict:
            return ["-c", "sandbox_mode=\"read-only\""]
        case .balanced:
            return ["-c", "sandbox_mode=\"workspace-write\""]
        case .autonomous:
            return ["-c", "sandbox_mode=\"workspace-write\"", "-c", "approval_policy=\"never\""]
        }
    }

    private static func geminiApprovalMode(for mode: ApprovalMode) -> String {
        switch mode {
        case .strict: return "plan"
        case .balanced: return "auto_edit"
        case .autonomous: return "yolo"
        }
    }

    private static func agyMode(for mode: ApprovalMode) -> String {
        switch mode {
        case .strict: return "plan"
        case .balanced: return "accept-edits"
        case .autonomous: return "auto"
        }
    }

    private static func sanitizeSessionRef(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        if trimmed.hasPrefix("-") { return nil }
        if trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
            return nil
        }
        return trimmed
    }

    private static func explicitNonTildeDirectory(_ raw: String) -> String? {
        let trimmed = stripNUL(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "~", !trimmed.hasPrefix("~/") else { return nil }
        return trimmed
    }

    private static func cleanBinary(_ resolved: String?, fallback: String) -> String {
        let candidate = stripNUL(resolved ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return candidate.isEmpty ? fallback : candidate
    }

    private static func mergedPATHPrefix(
        binaryPath: String,
        enrichedPATHPrefix: String?,
        additionalPATH: String?
    ) -> String? {
        var segments: [String] = []
        var seen = Set<String>()
        func add(_ entry: String) {
            let trimmed = stripNUL(entry).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { return }
            segments.append(trimmed)
        }
        if binaryPath.contains("/") {
            let dir = URL(fileURLWithPath: binaryPath).deletingLastPathComponent().path
            if !dir.isEmpty { add(dir) }
        }
        for raw in [enrichedPATHPrefix, additionalPATH].compactMap({ $0 }) {
            for part in raw.split(separator: ":", omittingEmptySubsequences: true) {
                add(String(part))
            }
        }
        return segments.isEmpty ? nil : segments.joined(separator: ":")
    }

    private static func isValidPOSIXEnvName(_ key: String) -> Bool {
        let bytes = Array(key.utf8)
        guard let first = bytes.first,
              (0x41...0x5A).contains(first) || (0x61...0x7A).contains(first) || first == 0x5F else {
            return false
        }
        return bytes.allSatisfy {
            (0x41...0x5A).contains($0) || (0x61...0x7A).contains($0) || (0x30...0x39).contains($0) || $0 == 0x5F
        }
    }

    private static func stripNUL(_ text: String) -> String {
        text.utf8.contains(0x00) ? text.replacingOccurrences(of: "\0", with: "") : text
    }
}
