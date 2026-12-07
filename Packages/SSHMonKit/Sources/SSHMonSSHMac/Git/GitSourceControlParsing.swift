#if os(macOS)
import Darwin
import Foundation
import SSHMonCore

/// Typed error surface for `GitSourceControlRunner`.
public enum GitSourceControlError: Error, LocalizedError, Equatable, Sendable {
    case invalidArgument(String)
    case confirmationRequired(String)
    case repositoryNotFound(String)
    case executableMissing(String)
    case commandFailed(exitCode: Int32, stderr: String)
    case timedOut
    case outputLimitExceeded(Int)

    public var errorDescription: String? {
        switch self {
        case .invalidArgument(let msg): return "Invalid git argument: \(msg)"
        case .confirmationRequired(let msg): return msg
        case .repositoryNotFound(let path): return "Repository directory not found: \(path)"
        case .executableMissing(let path): return "Git executable not found at \(path)"
        case .commandFailed(let code, let stderr):
            let trimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "git failed with exit code \(code)" : "git failed (\(code)): \(trimmed)"
        case .timedOut: return "git command timed out"
        case .outputLimitExceeded(let limit): return "git output exceeded \(limit) bytes"
        }
    }
}

/// Bounded unified diff patch output returned by `GitSourceControlRunner.diff`.
public struct GitDiffOutput: Equatable, Sendable {
    public let patch: String
    public let byteCount: Int
    public let truncated: Bool

    public init(patch: String, byteCount: Int, truncated: Bool) {
        self.patch = patch
        self.byteCount = byteCount
        self.truncated = truncated
    }
}

extension GitSourceControlRunner {
    public static let dangerousGitEnvKeys: Set<String> = [
        "GIT_EXTERNAL_DIFF",
        "GIT_DIFF_OPTS",
        "GIT_PAGER",
        "GIT_DIR",
        "GIT_WORK_TREE",
        "GIT_INDEX_FILE",
        "GIT_COMMON_DIR",
        "GIT_OBJECT_DIRECTORY",
        "GIT_ALTERNATE_OBJECT_DIRECTORIES",
        "GIT_EXEC_PATH",
        "GIT_TEMPLATE_DIR"
    ]

    /// Strips `GIT_*` override/hook variables that bypass `-C repoPath` or inject external commands.
    public static func sanitizedGitEnvironment(
        from base: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var env: [String: String] = [:]
        env.reserveCapacity(base.count + 3)
        for (key, value) in base {
            let upper = key.uppercased()
            if dangerousGitEnvKeys.contains(upper) || upper.hasPrefix("GIT_CONFIG") {
                continue
            }
            env[key] = value
        }
        env["GIT_TERMINAL_PROMPT"] = "0"
        return env
    }

    // MARK: - Strict Input Validation

    public static func validateRepoURL(_ repo: URL) throws -> String {
        let path = repo.standardizedFileURL.path
        guard !path.isEmpty, !containsControlChars(path) else {
            throw GitSourceControlError.invalidArgument("repository path contains invalid characters")
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
            throw GitSourceControlError.repositoryNotFound(path)
        }
        return path
    }

    public static func validateRef(_ ref: String) throws {
        guard !ref.isEmpty, ref.utf8.count <= 256 else {
            throw GitSourceControlError.invalidArgument("git ref is empty or too long")
        }
        guard !ref.hasPrefix("-"), !ref.hasPrefix("+"), !ref.hasPrefix("."), !ref.hasPrefix("/"),
              !ref.hasSuffix("/"), !ref.hasSuffix("."), !ref.hasSuffix(".lock"),
              !ref.contains(".."), !ref.contains("//"), !ref.contains("/."), !ref.contains("@{"),
              !containsControlChars(ref) else {
            throw GitSourceControlError.invalidArgument("unsafe git ref")
        }
        let forbidden: Set<Character> = [" ", "\t", "\\", ":", "*", "?", "[", "]"]
        if ref.contains(where: { forbidden.contains($0) }) {
            throw GitSourceControlError.invalidArgument("git ref contains disallowed punctuation or whitespace")
        }
    }

    public static func validateRelativePath(_ path: String) throws {
        guard !path.isEmpty, path.utf8.count <= 1_024 else {
            throw GitSourceControlError.invalidArgument("path is empty or too long")
        }
        guard !path.hasPrefix("-"), !path.hasPrefix("/"), !path.contains("\\"),
              !path.contains(":"), !containsControlChars(path) else {
            throw GitSourceControlError.invalidArgument("unsafe relative path")
        }
        for segment in path.split(separator: "/", omittingEmptySubsequences: false) {
            if segment.isEmpty || segment == "." || segment == ".." || segment.lowercased() == ".git" {
                throw GitSourceControlError.invalidArgument("forbidden path segment")
            }
        }
    }

    /// Validates `path` lexically and verifies that every existing ancestor directory under `repoPath`
    /// resolves strictly within the canonical `repoPath` (blocking escaping & dangling parent symlinks
    /// while permitting deleted tracked leaves and tracked symlink leaves).
    public static func validateConfinedRelativePath(_ path: String, in repoPath: String) throws {
        try validateRelativePath(path)
        guard let canonicalRoot = canonicalPath(repoPath) else {
            throw GitSourceControlError.repositoryNotFound(repoPath)
        }
        let rootPrefix = canonicalRoot == "/" ? "/" : canonicalRoot + "/"
        let segments = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard segments.count > 1 else { return }

        var current = canonicalRoot
        for segment in segments.dropLast() {
            current = current == "/" ? "/\(segment)" : "\(current)/\(segment)"
            var st = stat()
            if lstat(current, &st) != 0 {
                if errno == ENOENT || errno == ENOTDIR { break }
                throw GitSourceControlError.invalidArgument("cannot inspect ancestor directory")
            }
            guard let resolved = canonicalPath(current) else {
                // Dangling symlink in parent chain fails closed.
                throw GitSourceControlError.invalidArgument("dangling or unresolvable symlink in path")
            }
            guard resolved == canonicalRoot || resolved.hasPrefix(rootPrefix) else {
                throw GitSourceControlError.invalidArgument("path escapes repository root via symlink")
            }
            if resolved != canonicalRoot {
                let rel = resolved.dropFirst(rootPrefix.count)
                if rel.split(separator: "/").contains(where: { $0.lowercased() == ".git" }) {
                    throw GitSourceControlError.invalidArgument("path resolves inside .git directory via symlink")
                }
            }
        }
    }

    private static func canonicalPath(_ path: String) -> String? {
        guard let resolved = Darwin.realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    public static func validateRemote(_ remote: String) throws {
        guard !remote.isEmpty, remote.utf8.count <= 128, !remote.hasPrefix("-"),
              !remote.contains(".."), !containsControlChars(remote) else {
            throw GitSourceControlError.invalidArgument("unsafe remote name")
        }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        guard remote.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            throw GitSourceControlError.invalidArgument("remote name contains disallowed characters")
        }
    }

    // MARK: - Porcelain v2 `-z` Parser

    public static func parsePorcelainV2Status(_ data: Data) -> GitRepositoryStatus {
        guard !data.isEmpty else { return GitRepositoryStatus(branch: "") }
        let tokens = data.split(separator: 0x00, omittingEmptySubsequences: false)
        var branch = ""
        var upstream: String?
        var ahead = 0
        var behind = 0
        var isDetached = false
        var hasConflicts = false
        var staged: [GitFileChange] = []
        var unstaged: [GitFileChange] = []
        var untracked: [GitFileChange] = []

        var i = 0
        while i < tokens.count {
            let entry = String(decoding: tokens[i], as: UTF8.self)
            i += 1
            guard !entry.isEmpty else { continue }

            if entry.hasPrefix("# branch.head ") {
                let name = String(entry.dropFirst("# branch.head ".count))
                if name == "(detached)" { isDetached = true; branch = "HEAD" } else { branch = name }
            } else if entry.hasPrefix("# branch.upstream ") {
                upstream = String(entry.dropFirst("# branch.upstream ".count))
            } else if entry.hasPrefix("# branch.ab ") {
                let parts = entry.dropFirst("# branch.ab ".count).split(separator: " ")
                if parts.count >= 2 {
                    let rawAhead = Int(parts[0]) ?? 0
                    let rawBehind = Int(parts[1]) ?? 0
                    ahead = rawAhead == Int.min ? Int.max : abs(rawAhead)
                    behind = rawBehind == Int.min ? Int.max : abs(rawBehind)
                }
            } else if entry.hasPrefix("1 ") {
                let parts = entry.split(separator: " ", maxSplits: 8, omittingEmptySubsequences: false)
                guard parts.count == 9, parts[1].count == 2 else { continue }
                let xy = Array(parts[1])
                let path = String(parts[8])
                if let st = statusForPorcelainCode(xy[0]) {
                    staged.append(GitFileChange(path: path, status: st, isStaged: true))
                }
                if let st = statusForPorcelainCode(xy[1]) {
                    unstaged.append(GitFileChange(path: path, status: st, isStaged: false))
                }
            } else if entry.hasPrefix("2 ") {
                let parts = entry.split(separator: " ", maxSplits: 9, omittingEmptySubsequences: false)
                let origPath: String?
                if i < tokens.count { origPath = String(decoding: tokens[i], as: UTF8.self); i += 1 } else { origPath = nil }
                guard parts.count == 10, parts[1].count == 2 else { continue }
                let xy = Array(parts[1])
                let path = String(parts[9])
                if let st = statusForPorcelainCode(xy[0]) {
                    staged.append(GitFileChange(path: path, oldPath: origPath, status: st, isStaged: true))
                }
                if let st = statusForPorcelainCode(xy[1]) {
                    unstaged.append(GitFileChange(path: path, oldPath: origPath, status: st, isStaged: false))
                }
            } else if entry.hasPrefix("u ") {
                let parts = entry.split(separator: " ", maxSplits: 10, omittingEmptySubsequences: false)
                guard parts.count == 11 else { continue }
                hasConflicts = true
                unstaged.append(GitFileChange(path: String(parts[10]), status: .modified, isStaged: false, isConflicted: true))
            } else if entry.hasPrefix("? ") {
                untracked.append(GitFileChange(path: String(entry.dropFirst(2)), status: .untracked, isStaged: false))
            }
        }
        return GitRepositoryStatus(
            branch: branch, upstream: upstream, ahead: ahead, behind: behind,
            staged: staged, unstaged: unstaged, untracked: untracked,
            hasConflicts: hasConflicts, isDetachedHead: isDetached
        )
    }

    static func trimIncompleteUTF8Tail(_ data: Data) -> Data {
        guard !data.isEmpty else { return data }
        var end = data.count
        var contCount = 0
        while end > 0 && contCount < 4 && (data[end - 1] & 0xC0) == 0x80 {
            end -= 1
            contCount += 1
        }
        guard end > 0 else { return data }
        let lead = data[end - 1]
        let expectedLen: Int
        if lead < 0x80 { expectedLen = 1 }
        else if (lead & 0xE0) == 0xC0 { expectedLen = 2 }
        else if (lead & 0xF0) == 0xE0 { expectedLen = 3 }
        else if (lead & 0xF8) == 0xF0 { expectedLen = 4 }
        else { return data.prefix(end - 1) }
        return (1 + contCount == expectedLen) ? data : data.prefix(end - 1)
    }

    static func containsControlChars(_ text: String) -> Bool {
        text.unicodeScalars.contains { s in
            s.value < 0x20 || s.value == 0x7F || (0x80...0x9F).contains(s.value)
        }
    }

    private static func statusForPorcelainCode(_ code: Character) -> DiffFileStatus? {
        switch code {
        case "A": return .added
        case "M": return .modified
        case "D": return .deleted
        case "R": return .renamed
        case "C": return .copied
        case "T": return .typeChanged
        default: return nil
        }
    }
}
#endif
