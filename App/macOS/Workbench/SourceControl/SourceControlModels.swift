import Foundation
import SSHMonCore
import SSHMonSSHMac

/// Injectable local Git surface (`GitSourceControlRunner` in production, mocks in tests).
protocol GitSourceControlRunning: Sendable {
    func status(in repo: URL, forceRefresh: Bool) async throws -> GitRepositoryStatus
    func diff(in repo: URL, baseRef: String?, path: String?, staged: Bool, maxBytes: Int) async throws -> GitDiffOutput
    func stage(paths: [String], in repo: URL) async throws
    func unstage(paths: [String], in repo: URL) async throws
    func commit(message: String, in repo: URL) async throws -> String
    func push(in repo: URL, remote: String, branch: String?, setUpstream: Bool, confirmed: Bool) async throws -> String
}

/// Injectable GitHub CLI surface (`GitHubCLIRunner` in production, mocks in tests).
protocol GitHubCLIRunning: Sendable {
    func prStatus(in repo: URL) async throws -> PRSummary
    func prChecks(in repo: URL, prNumber: Int?) async throws -> [PRCheckItem]
    func createPR(in repo: URL, title: String, body: String, base: String?, draft: Bool, confirmed: Bool) async throws -> String
}

extension GitSourceControlRunner: GitSourceControlRunning {}
extension GitHubCLIRunner: GitHubCLIRunning {}

/// Placeholder runner used on the Mac App Store track, where spawning `/usr/bin/git` / `gh`
/// subprocesses is not permitted. Every call fails fast with a user-facing explanation.
struct SandboxUnavailableSourceControlRunner: GitSourceControlRunning, GitHubCLIRunning {
    static let message = "App Store 沙盒版无法直接调用本机 git / gh，请使用官网直装版或通过 airtty-netd 访问。"

    struct UnavailableError: LocalizedError, Equatable, Sendable {
        var errorDescription: String? { SandboxUnavailableSourceControlRunner.message }
    }

    private func fail<T>() throws -> T { throw UnavailableError() }

    func status(in repo: URL, forceRefresh: Bool) async throws -> GitRepositoryStatus { try fail() }
    func diff(in repo: URL, baseRef: String?, path: String?, staged: Bool, maxBytes: Int) async throws -> GitDiffOutput { try fail() }
    func stage(paths: [String], in repo: URL) async throws { let _: Void = try fail() }
    func unstage(paths: [String], in repo: URL) async throws { let _: Void = try fail() }
    func commit(message: String, in repo: URL) async throws -> String { try fail() }
    func push(in repo: URL, remote: String, branch: String?, setUpstream: Bool, confirmed: Bool) async throws -> String { try fail() }
    func prStatus(in repo: URL) async throws -> PRSummary { throw GitHubCLIError.cliNotInstalled }
    func prChecks(in repo: URL, prNumber: Int?) async throws -> [PRCheckItem] { throw GitHubCLIError.cliNotInstalled }
    func createPR(in repo: URL, title: String, body: String, base: String?, draft: Bool, confirmed: Bool) async throws -> String {
        throw GitHubCLIError.cliNotInstalled
    }
}

/// Track-aware factory: real subprocess runners on Direct builds, sandbox placeholders under MAS.
enum SourceControlRunnerFactory {
    static var isSubprocessAvailable: Bool {
        #if SSHMON_MAS
        return false
        #else
        return true
        #endif
    }

    static func makeGitRunner() -> any GitSourceControlRunning {
        #if SSHMON_MAS
        return SandboxUnavailableSourceControlRunner()
        #else
        return GitSourceControlRunner()
        #endif
    }

    static func makeGitHubRunner() -> any GitHubCLIRunning {
        #if SSHMON_MAS
        return SandboxUnavailableSourceControlRunner()
        #else
        return GitHubCLIRunner()
        #endif
    }
}

/// GitHub CLI availability surfaced in the PR / Checks panels.
enum GitHubCLIAvailability: Equatable, Sendable {
    case unknown
    case ready
    case notInstalled
    case notAuthenticated(String)
    case noPullRequest

    var hint: String? {
        switch self {
        case .unknown, .ready: return nil
        case .notInstalled: return "未检测到 GitHub CLI：请运行 `brew install gh` 后重试。"
        case .notAuthenticated: return "GitHub CLI 未登录：请在终端运行 `gh auth login`。"
        case .noPullRequest: return "当前分支尚无 Pull Request。"
        }
    }
}

/// Draft for the confirmed `gh pr create` sheet.
struct SourceControlPRDraft: Equatable, Sendable {
    var title = ""
    var body = ""
    var base = ""
    var isDraft = false

    var trimmedTitle: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }
    var trimmedBase: String? {
        let value = base.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}

/// Validates CI check links before opening them externally (strict `https://` only).
enum ChecksLinkValidator {
    static func safeExternalURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 2_048,
              !trimmed.unicodeScalars.contains(where: { $0.value < 0x21 || $0.value == 0x7F }),
              let components = URLComponents(string: trimmed),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              let url = components.url else {
            return nil
        }
        return url
    }
}

/// Maps runner errors into short Chinese status strings without leaking stderr control bytes.
enum SourceControlErrorFormatter {
    static func message(for error: Error) -> String {
        let raw: String
        if let git = error as? GitSourceControlError {
            raw = git.errorDescription ?? "git 操作失败"
        } else if let gh = error as? GitHubCLIError {
            raw = gh.errorDescription ?? "gh 操作失败"
        } else {
            raw = error.localizedDescription
        }
        let clean = DiffAgentNoteFormatter.sanitizeForTerminal(raw, allowNewlines: false)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(clean.prefix(400))
    }
}
