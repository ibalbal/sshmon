#if os(macOS)
import Foundation
import SSHMonCore

/// Typed error surface for `GitHubCLIRunner`.
public enum GitHubCLIError: Error, LocalizedError, Equatable, Sendable {
    case cliNotInstalled
    case notAuthenticated(String)
    case noPullRequestFound
    case confirmationRequired(String)
    case invalidArgument(String)
    case commandFailed(exitCode: Int32, stderr: String)
    case decodingFailed(String)
    case timedOut

    public var errorDescription: String? {
        switch self {
        case .cliNotInstalled: return "GitHub CLI (gh) is not installed."
        case .notAuthenticated(let msg):
            return msg.isEmpty ? "GitHub CLI (gh) is not authenticated." : "GitHub CLI auth required: \(msg)"
        case .noPullRequestFound: return "No pull request found for the current branch."
        case .confirmationRequired(let msg): return msg
        case .invalidArgument(let msg): return "Invalid GitHub CLI argument: \(msg)"
        case .commandFailed(let code, let stderr):
            let clean = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return clean.isEmpty ? "gh failed with exit code \(code)" : "gh failed (\(code)): \(clean)"
        case .decodingFailed(let msg): return "Failed to decode gh output: \(msg)"
        case .timedOut: return "GitHub CLI command timed out."
        }
    }
}

/// Pure JSON parsers and direct-argv subprocess wrapper for GitHub CLI (`gh`).
/// Looks up `/opt/homebrew/bin/gh`, `/usr/local/bin/gh`, then `PATH` — never invokes a shell.
public actor GitHubCLIRunner {
    public static let preferredExecutablePaths = [
        "/opt/homebrew/bin/gh",
        "/usr/local/bin/gh"
    ]

    private let explicitExecutablePath: String?
    private let commandTimeout: TimeInterval

    public init(explicitExecutablePath: String? = nil, commandTimeout: TimeInterval = 25) {
        self.explicitExecutablePath = explicitExecutablePath
        self.commandTimeout = commandTimeout
    }

    public static func resolveExecutablePath(
        preferredPaths: [String] = GitHubCLIRunner.preferredExecutablePaths,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> String? {
        var candidates = preferredPaths
        if let rawPath = environment["PATH"] {
            for dir in rawPath.split(separator: ":") where !dir.isEmpty {
                let candidate = String(dir).hasSuffix("/") ? "\(dir)gh" : "\(dir)/gh"
                if !candidates.contains(candidate) {
                    candidates.append(candidate)
                }
            }
        }
        return candidates.first(where: isExecutable)
    }

    // MARK: - Subprocess Methods

    public func prStatus(in repo: URL) async throws -> PRSummary {
        let gh = try resolveOrThrow()
        let repoPath = try validateRepo(repo)
        let res = try await execGH(
            ghPath: gh,
            args: [
                "pr", "view", "--json",
                "number,title,url,state,isDraft,headRefName,baseRefName,mergeStateStatus,reviewDecision"
            ],
            repoPath: repoPath
        )
        return try Self.parsePRStatus(json: res.stdout)
    }

    public func prChecks(in repo: URL, prNumber: Int? = nil) async throws -> [PRCheckItem] {
        let gh = try resolveOrThrow()
        let repoPath = try validateRepo(repo)
        var args = ["pr", "checks"]
        if let prNumber {
            guard prNumber > 0 else {
                throw GitHubCLIError.invalidArgument("prNumber must be positive")
            }
            args.append(String(prNumber))
        }
        args.append(contentsOf: ["--json", "name,state,bucket,workflow,link,description"])
        let res = try await execGH(
            ghPath: gh,
            args: args,
            repoPath: repoPath,
            acceptedExitCodes: [0, 8] // `gh pr checks` returns 8 when checks are pending/failing.
        )
        return try Self.parsePRChecks(json: res.stdout)
    }

    /// Creates a pull request using `--body-file -` via stdin so arbitrary body text
    /// never leaks into argv/`ps`. Refuses to run unless `confirmed == true`.
    @discardableResult
    public func createPR(
        in repo: URL,
        title: String,
        body: String,
        base: String? = nil,
        draft: Bool = false,
        confirmed: Bool
    ) async throws -> String {
        guard confirmed else {
            throw GitHubCLIError.confirmationRequired("Creating a pull request requires explicit confirmation (confirmed: true)")
        }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty, cleanTitle.utf8.count <= 256, !containsControlChars(cleanTitle) else {
            throw GitHubCLIError.invalidArgument("PR title is empty, too long, or contains control characters")
        }
        guard !body.contains("\0") else {
            throw GitHubCLIError.invalidArgument("PR body must not contain NUL bytes")
        }
        if let base {
            do {
                try GitSourceControlRunner.validateRef(base)
            } catch {
                throw GitHubCLIError.invalidArgument("unsafe base branch ref")
            }
        }
        let gh = try resolveOrThrow()
        let repoPath = try validateRepo(repo)
        var args = ["pr", "create", "--title", cleanTitle, "--body-file", "-"]
        if let base { args.append(contentsOf: ["--base", base]) }
        if draft { args.append("--draft") }
        let res = try await execGH(
            ghPath: gh,
            args: args,
            repoPath: repoPath,
            stdinData: Data(body.utf8)
        )
        return DiffAgentNoteFormatter.sanitizeForTerminal(
            String(decoding: res.stdout, as: UTF8.self),
            allowNewlines: false
        ).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Pure Parsers & Terminal Prompt Formatter

    public static func parsePRStatus(json: Data) throws -> PRSummary {
        struct RawPR: Decodable {
            let number: Int
            let title: String
            let url: String
            let state: String
            let isDraft: Bool?
            let headRefName: String?
            let baseRefName: String?
            let mergeStateStatus: String?
            let reviewDecision: String?
        }
        do {
            let raw = try JSONDecoder().decode(RawPR.self, from: json)
            return PRSummary(
                number: raw.number, title: raw.title, url: raw.url, state: raw.state,
                isDraft: raw.isDraft ?? false, headRefName: raw.headRefName ?? "",
                baseRefName: raw.baseRefName ?? "", mergeStateStatus: raw.mergeStateStatus ?? "",
                reviewDecision: raw.reviewDecision ?? ""
            )
        } catch {
            throw GitHubCLIError.decodingFailed(error.localizedDescription)
        }
    }

    public static func parsePRChecks(json: Data) throws -> [PRCheckItem] {
        struct RawCheck: Decodable {
            let name: String
            let state: String?
            let bucket: String?
            let workflow: String?
            let link: String?
            let description: String?
            let summary: String?
        }
        do {
            let trimmed = String(decoding: json, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return [] }
            let raw = try JSONDecoder().decode([RawCheck].self, from: json)
            return raw.map {
                PRCheckItem(
                    name: $0.name, state: $0.state ?? "",
                    bucket: PRCheckBucket.parse(bucket: $0.bucket, state: $0.state),
                    workflow: $0.workflow ?? "", link: $0.link ?? "",
                    summary: $0.description ?? $0.summary ?? ""
                )
            }
        } catch {
            throw GitHubCLIError.decodingFailed(error.localizedDescription)
        }
    }

    /// Formats failing CI checks into a terminal-safe prompt note for 1-click "Send CI failure to terminal".
    /// Strips all ANSI CSI/OSC escapes, bracketed-paste breakouts (`\u{1B}[201~`), NULs, and control chars.
    public static func formatFailedChecksPrompt(
        _ checks: [PRCheckItem],
        prNumber: Int? = nil,
        includeCancelled: Bool = false,
        maxItems: Int = 20
    ) -> String {
        let failing = checks.filter { item in
            item.bucket == .fail || (includeCancelled && item.bucket == .cancel)
        }
        guard !failing.isEmpty, maxItems > 0 else { return "" }

        var lines: [String] = []
        if let prNumber, prNumber > 0 {
            lines.append("Please diagnose and fix the failing CI check(s) on PR #\(prNumber):")
        } else {
            lines.append("Please diagnose and fix the failing CI check(s):")
        }
        for item in failing.prefix(maxItems) {
            let safeName = cleanInline(item.name)
            let safeWorkflow = cleanInline(item.workflow)
            let safeState = cleanInline(item.state.isEmpty ? item.bucket.rawValue : item.state)
            let safeSummary = cleanInline(item.summary)
            let safeLink = cleanInline(item.link)

            let prefix = safeWorkflow.isEmpty ? safeName : "\(safeWorkflow) / \(safeName)"
            var row = "- **\(prefix)** [\(safeState)]"
            if !safeSummary.isEmpty {
                row += ": \(String(safeSummary.prefix(200)))"
            }
            if !safeLink.isEmpty {
                row += " (\(safeLink))"
            }
            lines.append(row)
        }
        if failing.count > maxItems {
            lines.append("(\(failing.count - maxItems) additional failing check(s) omitted)")
        }
        return lines.joined(separator: "\n")
    }

    private static func cleanInline(_ value: String) -> String {
        DiffAgentNoteFormatter.sanitizeForTerminal(value, allowNewlines: false)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func resolveOrThrow() throws -> String {
        if let explicit = explicitExecutablePath {
            guard FileManager.default.isExecutableFile(atPath: explicit) else {
                throw GitHubCLIError.cliNotInstalled
            }
            return explicit
        }
        guard let found = Self.resolveExecutablePath() else {
            throw GitHubCLIError.cliNotInstalled
        }
        return found
    }

    private func validateRepo(_ repo: URL) throws -> String {
        do {
            return try GitSourceControlRunner.validateRepoURL(repo)
        } catch {
            throw GitHubCLIError.invalidArgument(error.localizedDescription)
        }
    }

    private func execGH(
        ghPath: String,
        args: [String],
        repoPath: String,
        stdinData: Data? = nil,
        acceptedExitCodes: Set<Int32> = [0]
    ) async throws -> LocalSubprocessResult {
        var env = ProcessInfo.processInfo.environment
        env["GH_PROMPT_DISABLED"] = "1"
        env["NO_COLOR"] = "1"
        do {
            let res = try await LocalSubprocessRunner.run(
                executablePath: ghPath,
                arguments: args,
                currentDirectoryURL: URL(fileURLWithPath: repoPath, isDirectory: true),
                environment: env,
                stdinData: stdinData,
                timeout: commandTimeout
            )
            if acceptedExitCodes.contains(res.exitCode) {
                return res
            }
            let cleanErr = Self.cleanInline(String(decoding: res.stderr, as: UTF8.self))
            let lower = cleanErr.lowercased()
            if lower.contains("gh auth login") || lower.contains("not logged into")
                || lower.contains("authentication failed") || lower.contains("http 401")
                || lower.contains("requires authentication") {
                throw GitHubCLIError.notAuthenticated(cleanErr)
            }
            if lower.contains("no pull requests found") || lower.contains("could not resolve to a pullrequest") {
                throw GitHubCLIError.noPullRequestFound
            }
            throw GitHubCLIError.commandFailed(exitCode: res.exitCode, stderr: cleanErr)
        } catch let err as GitHubCLIError {
            throw err
        } catch LocalSubprocessError.executableMissing {
            throw GitHubCLIError.cliNotInstalled
        } catch LocalSubprocessError.timedOut {
            throw GitHubCLIError.timedOut
        } catch LocalSubprocessError.launchFailed(let msg) {
            throw GitHubCLIError.commandFailed(exitCode: -1, stderr: msg)
        } catch LocalSubprocessError.outputLimitExceeded(let limit) {
            throw GitHubCLIError.commandFailed(exitCode: -1, stderr: "output exceeded \(limit) bytes")
        }
    }

    private func containsControlChars(_ text: String) -> Bool {
        text.unicodeScalars.contains { s in
            s.value < 0x20 || s.value == 0x7F || (0x80...0x9F).contains(s.value)
        }
    }
}
#endif
