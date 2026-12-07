#if os(macOS)
import Foundation
import SSHMonCore

/// Direct `/usr/bin/git` runner with strict argument validation (zero shell interpolation,
/// `--` before refs/paths, rejection of leading `-` and `..` traversal) plus in-flight
/// request coalescing and short debounce caching against subprocess storms.
public actor GitSourceControlRunner {
    public static let defaultGitPath = "/usr/bin/git"
    public static let defaultMaxDiffBytes = 524_288
    public static let maxAllowedDiffBytes = 2 * 1_024 * 1_024

    private struct DiffKey: Hashable {
        let repoPath: String
        let baseRef: String?
        let path: String?
        let staged: Bool
        let maxBytes: Int
    }

    private let gitPath: String
    private let debounceInterval: Duration
    private let commandTimeout: TimeInterval
    private let clock = ContinuousClock()

    private var inFlightStatus: [String: Task<GitRepositoryStatus, Error>] = [:]
    private var cachedStatus: [String: (timestamp: ContinuousClock.Instant, status: GitRepositoryStatus)] = [:]
    private var statusGeneration: [String: UInt64] = [:]
    private var inFlightDiff: [DiffKey: Task<GitDiffOutput, Error>] = [:]

    public init(
        gitExecutablePath: String = GitSourceControlRunner.defaultGitPath,
        debounceInterval: Duration = .milliseconds(150),
        commandTimeout: TimeInterval = 25
    ) {
        self.gitPath = gitExecutablePath
        self.debounceInterval = debounceInterval
        self.commandTimeout = commandTimeout
    }

    public func status(in repo: URL, forceRefresh: Bool = false) async throws -> GitRepositoryStatus {
        let repoPath = try Self.validateRepoURL(repo)
        if !forceRefresh, debounceInterval > .zero, let cached = cachedStatus[repoPath] {
            if cached.timestamp.duration(to: clock.now) < debounceInterval {
                return cached.status
            }
        }
        if let existing = inFlightStatus[repoPath] {
            return try await existing.value
        }
        let gen = statusGeneration[repoPath, default: 0]
        let git = gitPath
        let timeout = commandTimeout
        let task = Task<GitRepositoryStatus, Error> {
            let res = try await Self.execGit(
                gitPath: git,
                args: ["-C", repoPath, "status", "--porcelain=v2", "--branch", "-z", "--untracked-files=all"],
                timeout: timeout
            )
            return Self.parsePorcelainV2Status(res.stdout)
        }
        inFlightStatus[repoPath] = task
        defer {
            if statusGeneration[repoPath, default: 0] == gen {
                inFlightStatus[repoPath] = nil
            }
        }
        let result = try await task.value
        if statusGeneration[repoPath, default: 0] == gen {
            cachedStatus[repoPath] = (clock.now, result)
        }
        return result
    }

    private func invalidateStatus(for repoPath: String) {
        statusGeneration[repoPath, default: 0] &+= 1
        cachedStatus[repoPath] = nil
        inFlightStatus[repoPath] = nil
    }

    public func diff(
        in repo: URL,
        baseRef: String? = nil,
        path: String? = nil,
        staged: Bool = false,
        maxBytes: Int = GitSourceControlRunner.defaultMaxDiffBytes
    ) async throws -> GitDiffOutput {
        let repoPath = try Self.validateRepoURL(repo)
        let cleanBase = baseRef?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveBase = (cleanBase?.isEmpty == false) ? cleanBase : nil
        if let effectiveBase { try Self.validateRef(effectiveBase) }
        if let path { try Self.validateConfinedRelativePath(path, in: repoPath) }
        let boundedMax = min(max(1, maxBytes), Self.maxAllowedDiffBytes)

        let key = DiffKey(repoPath: repoPath, baseRef: effectiveBase, path: path, staged: staged, maxBytes: boundedMax)
        if let existing = inFlightDiff[key] {
            return try await existing.value
        }
        let git = gitPath
        let timeout = commandTimeout
        let task = Task<GitDiffOutput, Error> {
            var args = ["-C", repoPath, "diff", "--no-ext-diff", "--no-color", "--find-renames"]
            if staged { args.append("--cached") }
            if let effectiveBase { args.append(effectiveBase) }
            args.append("--")
            if let path { args.append(path) }
            let res = try await Self.execGit(
                gitPath: git,
                args: args,
                timeout: timeout,
                maxStdoutBytes: boundedMax,
                truncateStdoutOnLimit: true
            )
            let safeData = res.stdoutTruncated ? Self.trimIncompleteUTF8Tail(res.stdout) : res.stdout
            return GitDiffOutput(
                patch: String(decoding: safeData, as: UTF8.self),
                byteCount: safeData.count,
                truncated: res.stdoutTruncated
            )
        }
        inFlightDiff[key] = task
        defer { inFlightDiff[key] = nil }
        return try await task.value
    }

    public func stage(paths: [String], in repo: URL) async throws {
        let repoPath = try Self.validateRepoURL(repo)
        guard !paths.isEmpty else {
            throw GitSourceControlError.invalidArgument("at least one path is required to stage")
        }
        for p in paths { try Self.validateConfinedRelativePath(p, in: repoPath) }
        invalidateStatus(for: repoPath)
        defer { invalidateStatus(for: repoPath) }
        _ = try await Self.execGit(
            gitPath: gitPath,
            args: ["-C", repoPath, "add", "--"] + paths,
            timeout: commandTimeout
        )
    }

    public func unstage(paths: [String], in repo: URL) async throws {
        let repoPath = try Self.validateRepoURL(repo)
        guard !paths.isEmpty else {
            throw GitSourceControlError.invalidArgument("at least one path is required to unstage")
        }
        for p in paths { try Self.validateConfinedRelativePath(p, in: repoPath) }
        invalidateStatus(for: repoPath)
        defer { invalidateStatus(for: repoPath) }
        do {
            _ = try await Self.execGit(
                gitPath: gitPath,
                args: ["-C", repoPath, "restore", "--staged", "--"] + paths,
                timeout: commandTimeout
            )
        } catch let GitSourceControlError.commandFailed(_, stderr)
            where stderr.lowercased().contains("could not resolve") && stderr.lowercased().contains("head") {
            _ = try await Self.execGit(
                gitPath: gitPath,
                args: ["-C", repoPath, "rm", "--cached", "--quiet", "--"] + paths,
                timeout: commandTimeout
            )
        }
    }

    /// Commits staged changes reading the message via `-F -` on stdin so arbitrary UTF-8
    /// commit messages never appear in process argument lists (`ps`).
    @discardableResult
    public func commit(message: String, in repo: URL) async throws -> String {
        let repoPath = try Self.validateRepoURL(repo)
        guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw GitSourceControlError.invalidArgument("commit message must not be empty")
        }
        guard !message.contains("\0") else {
            throw GitSourceControlError.invalidArgument("commit message must not contain NUL bytes")
        }
        invalidateStatus(for: repoPath)
        defer { invalidateStatus(for: repoPath) }
        _ = try await Self.execGit(
            gitPath: gitPath,
            args: ["-C", repoPath, "commit", "-F", "-"],
            stdinData: Data(message.utf8),
            timeout: commandTimeout
        )
        let rev = try await Self.execGit(
            gitPath: gitPath,
            args: ["-C", repoPath, "rev-parse", "--short", "HEAD"],
            timeout: commandTimeout
        )
        return String(decoding: rev.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Pushes commits to `remote`. Refuses to execute unless `confirmed == true`.
    @discardableResult
    public func push(
        in repo: URL,
        remote: String = "origin",
        branch: String? = nil,
        setUpstream: Bool = false,
        confirmed: Bool
    ) async throws -> String {
        guard confirmed else {
            throw GitSourceControlError.confirmationRequired("git push requires explicit confirmation (confirmed: true)")
        }
        let repoPath = try Self.validateRepoURL(repo)
        try Self.validateRemote(remote)
        if let branch { try Self.validateRef(branch) }
        invalidateStatus(for: repoPath)
        defer { invalidateStatus(for: repoPath) }
        var args = ["-C", repoPath, "push"]
        if setUpstream { args.append("-u") }
        args.append("--")
        args.append(remote)
        if let branch { args.append(branch) }
        let res = try await Self.execGit(gitPath: gitPath, args: args, timeout: max(commandTimeout, 60))
        let out = String(decoding: res.stdout + res.stderr, as: UTF8.self)
        return DiffAgentNoteFormatter.sanitizeForTerminal(out).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func execGit(
        gitPath: String,
        args: [String],
        stdinData: Data? = nil,
        timeout: TimeInterval,
        maxStdoutBytes: Int = 2 * 1_024 * 1_024,
        truncateStdoutOnLimit: Bool = false
    ) async throws -> LocalSubprocessResult {
        var env = sanitizedGitEnvironment()
        env["LC_ALL"] = "C"
        env["GIT_OPTIONAL_LOCKS"] = "0"
        do {
            let res = try await LocalSubprocessRunner.run(
                executablePath: gitPath,
                arguments: args,
                environment: env,
                stdinData: stdinData,
                timeout: timeout,
                maxStdoutBytes: maxStdoutBytes,
                truncateStdoutOnLimit: truncateStdoutOnLimit
            )
            if res.stdoutTruncated && truncateStdoutOnLimit { return res }
            guard res.exitCode == 0 else {
                let errText = DiffAgentNoteFormatter.sanitizeForTerminal(
                    String(decoding: res.stderr, as: UTF8.self),
                    allowNewlines: false
                )
                throw GitSourceControlError.commandFailed(exitCode: res.exitCode, stderr: errText)
            }
            return res
        } catch let err as GitSourceControlError {
            throw err
        } catch LocalSubprocessError.executableMissing(let path) {
            throw GitSourceControlError.executableMissing(path)
        } catch LocalSubprocessError.timedOut {
            throw GitSourceControlError.timedOut
        } catch LocalSubprocessError.outputLimitExceeded(let limit) {
            throw GitSourceControlError.outputLimitExceeded(limit)
        } catch LocalSubprocessError.launchFailed(let msg) {
            throw GitSourceControlError.commandFailed(exitCode: -1, stderr: msg)
        }
    }
}
#endif
