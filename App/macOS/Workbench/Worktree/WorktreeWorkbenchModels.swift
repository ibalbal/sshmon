import CryptoKit
import Foundation

/// Runtime lifecycle state of a managed Git worktree on `This Mac` or a remote node.
enum WorktreeState: String, CaseIterable, Equatable, Sendable {
    case active
    case sleeping
    case dirty
    case creating

    var label: String {
        switch self {
        case .active: return "活跃"
        case .sleeping: return "已休眠"
        case .dirty: return "有改动"
        case .creating: return "创建中"
        }
    }

    var symbolName: String {
        switch self {
        case .active: return "bolt.horizontal.circle.fill"
        case .sleeping: return "moon.zzz.fill"
        case .dirty: return "pencil.circle.fill"
        case .creating: return "clock.arrow.circlepath"
        }
    }
}

/// One Git worktree entry managed uniformly across `This Mac` and remote nodes.
struct WorktreeEntry: Identifiable, Equatable, Sendable {
    let id: UUID
    var branch: String
    var path: String
    var nodeLabel: String
    var nodeTier: WorkbenchNodeTier
    var isThisMac: Bool
    var state: WorktreeState
    var isDirty: Bool
    var unpushedCount: Int
    var agentKind: WorkbenchAgentKind?
    var resumeSummary: String?
    var apfsClonedDirs: [String]
    var gateRemovalOnArchiveHook: Bool
    var archiveHookFailed: Bool
    var archiveHookError: String?

    init(
        id: UUID = UUID(),
        branch: String,
        path: String,
        nodeLabel: String = "This Mac",
        nodeTier: WorkbenchNodeTier = .local,
        isThisMac: Bool = true,
        state: WorktreeState = .active,
        isDirty: Bool = false,
        unpushedCount: Int = 0,
        agentKind: WorkbenchAgentKind? = nil,
        resumeSummary: String? = nil,
        apfsClonedDirs: [String] = [],
        gateRemovalOnArchiveHook: Bool = false,
        archiveHookFailed: Bool = false,
        archiveHookError: String? = nil
    ) {
        self.id = id
        self.branch = branch
        self.path = path
        self.nodeLabel = nodeLabel
        self.nodeTier = isThisMac ? .local : nodeTier
        self.isThisMac = isThisMac
        self.state = state
        self.isDirty = isDirty || state == .dirty
        self.unpushedCount = max(0, unpushedCount)
        self.agentKind = agentKind
        self.resumeSummary = resumeSummary
        self.apfsClonedDirs = isThisMac ? apfsClonedDirs : []
        self.gateRemovalOnArchiveHook = gateRemovalOnArchiveHook
        self.archiveHookFailed = archiveHookFailed
        self.archiveHookError = archiveHookError
    }

    var isSleeping: Bool { state == .sleeping }

    var isBlockedByArchiveHook: Bool {
        gateRemovalOnArchiveHook && archiveHookFailed
    }

    var hasUncommittedChanges: Bool { isDirty || state == .dirty }

    /// Hard protection guard: never silently delete dirty, unpushed, or archive-hook-gated failures.
    var requiresDeleteConfirmation: Bool {
        hasUncommittedChanges || unpushedCount > 0 || isBlockedByArchiveHook
    }

    var deleteProtectionReasons: [String] {
        var reasons: [String] = []
        if hasUncommittedChanges {
            reasons.append("存在未提交的本地修改或未跟踪文件。")
        }
        if unpushedCount > 0 {
            reasons.append("存在 \(unpushedCount) 个尚未推送到远端的 commit。")
        }
        if isBlockedByArchiveHook {
            if let archiveHookError, !archiveHookError.isEmpty {
                reasons.append("archive 钩子执行失败（已开启 gateRemovalOnArchiveHook）：\(archiveHookError)")
            } else {
                reasons.append("archive 钩子返回非零退出码（已开启 gateRemovalOnArchiveHook）。")
            }
        }
        return reasons
    }
}

enum WorktreeBranchValidationError: LocalizedError, Equatable, Sendable {
    case empty
    case leadingDash
    case containsDoubleDot
    case containsWhitespace
    case containsControlCharacter
    case invalidGitRefSyntax(String)

    var errorDescription: String? {
        switch self {
        case .empty:
            return "分支名不能为空。"
        case .leadingDash:
            return "分支名不能以 '-' 开头（防止 git 参数注入）。"
        case .containsDoubleDot:
            return "分支名不能包含 '..'（禁止路径穿越或范围语法）。"
        case .containsWhitespace:
            return "分支名不能包含空格或空白字符。"
        case .containsControlCharacter:
            return "分支名不能包含控制字符。"
        case let .invalidGitRefSyntax(detail):
            return "分支名不符合 Git ref 规范：\(detail)。"
        }
    }
}

/// Validates Git worktree branch names against argument injection, traversal, whitespace,
/// control characters, and invalid `git check-ref-format` sequences.
enum WorktreeBranchValidator {
    private static let forbiddenCharacters = CharacterSet(charactersIn: "~^:?*[\\")

    static func validate(_ rawBranch: String) -> Result<String, WorktreeBranchValidationError> {
        if rawBranch.isEmpty {
            return .failure(.empty)
        }
        for scalar in rawBranch.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F {
                return .failure(.containsControlCharacter)
            }
            if scalar.properties.isWhitespace {
                let nonWhitespace = rawBranch.trimmingCharacters(in: .whitespacesAndNewlines)
                return .failure(nonWhitespace.isEmpty ? .empty : .containsWhitespace)
            }
        }
        if rawBranch.hasPrefix("-") {
            return .failure(.leadingDash)
        }
        if rawBranch.contains("..") {
            return .failure(.containsDoubleDot)
        }
        if rawBranch == "@" {
            return .failure(.invalidGitRefSyntax("不能为单独的 '@'"))
        }
        if rawBranch.caseInsensitiveCompare("HEAD") == .orderedSame {
            return .failure(.invalidGitRefSyntax("不能使用保留名称 'HEAD'"))
        }
        if rawBranch.lowercased().hasPrefix("refs/") {
            return .failure(.invalidGitRefSyntax("不能以 'refs/' 开头"))
        }
        if rawBranch.hasPrefix("/") || rawBranch.hasSuffix("/") || rawBranch.contains("//") {
            return .failure(.invalidGitRefSyntax("不能以 '/' 开头/结尾或包含 '//'"))
        }
        if rawBranch.hasPrefix(".") || rawBranch.hasSuffix(".") || rawBranch.contains("/.") {
            return .failure(.invalidGitRefSyntax("路径段不能以 '.' 开头或结尾"))
        }
        if rawBranch.hasSuffix(".lock") || rawBranch.contains(".lock/") {
            return .failure(.invalidGitRefSyntax("不能以 '.lock' 结尾"))
        }
        if rawBranch.contains("@{") {
            return .failure(.invalidGitRefSyntax("不能包含 '@{'"))
        }
        if rawBranch.rangeOfCharacter(from: forbiddenCharacters) != nil {
            return .failure(.invalidGitRefSyntax("不能包含 ~ ^ : ? * [ \\"))
        }
        if rawBranch.utf8.count > 200 {
            return .failure(.invalidGitRefSyntax("长度不能超过 200 字节"))
        }
        return .success(rawBranch)
    }

    static func isValid(_ rawBranch: String) -> Bool {
        if case .success = validate(rawBranch) { return true }
        return false
    }

    private static let forbiddenBaseRefCharacters = CharacterSet(charactersIn: ":?*[\\")

    /// Validates a Git base ref passed to `git worktree add`, defaulting blank input to `"main"`.
    static func validateBaseRef(_ rawBaseRef: String) -> Result<String, WorktreeBranchValidationError> {
        for scalar in rawBaseRef.unicodeScalars where scalar.value < 0x20 || scalar.value == 0x7F {
            return .failure(.containsControlCharacter)
        }
        let trimmed = rawBaseRef.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .success("main") }
        for scalar in trimmed.unicodeScalars where scalar.properties.isWhitespace {
            return .failure(.containsWhitespace)
        }
        if trimmed.hasPrefix("-") { return .failure(.leadingDash) }
        if trimmed.contains("..") { return .failure(.containsDoubleDot) }
        if trimmed.contains("@{") { return .failure(.invalidGitRefSyntax("基线 ref 不能包含 '@{'")) }
        if trimmed.hasPrefix("/") || trimmed.hasSuffix("/") || trimmed.contains("//") {
            return .failure(.invalidGitRefSyntax("基线 ref 不能以 '/' 开头/结尾或包含 '//'"))
        }
        if trimmed.rangeOfCharacter(from: forbiddenBaseRefCharacters) != nil {
            return .failure(.invalidGitRefSyntax("基线 ref 不能包含 : ? * [ \\"))
        }
        if trimmed.utf8.count > 200 {
            return .failure(.invalidGitRefSyntax("基线 ref 长度不能超过 200 字节"))
        }
        return .success(trimmed)
    }
}

struct WorktreeCreateRequest: Equatable, Sendable {
    var branch: String
    var baseRef: String
    var nodeLabel: String
    var nodeTier: WorkbenchNodeTier
    var isThisMac: Bool
    var enableAPFSClone: Bool
    var apfsCloneDirs: [String]
    var agentKind: WorkbenchAgentKind?
}

enum WorktreeDeleteGuardResult: Equatable, Sendable {
    case allowed
    case requiresForceConfirmation(reasons: [String])
}

/// Hard-protection evaluator that refuses silent deletion of dirty, unpushed,
/// or archive-hook-blocked worktrees unless the user explicitly force-confirms.
enum WorktreeDeleteGuard {
    static func evaluate(entry: WorktreeEntry, forceConfirmed: Bool) -> WorktreeDeleteGuardResult {
        guard entry.requiresDeleteConfirmation else { return .allowed }
        if forceConfirmed { return .allowed }
        return .requiresForceConfirmation(reasons: entry.deleteProtectionReasons)
    }
}

enum RiskyConfigSeverity: String, Equatable, Sendable {
    case warning
    case critical

    var badgeLabel: String {
        switch self {
        case .warning: return "高风险"
        case .critical: return "严重拦截"
        }
    }
}

struct RiskyConfigFinding: Identifiable, Equatable, Sendable {
    let id: String
    let rule: String
    let reason: String
    let severity: RiskyConfigSeverity
}

/// Trust confirmation draft for a repository's standalone `airtty.yaml` (SHA-256 pinned).
struct AirttyConfigTrustDraft: Identifiable, Equatable, Sendable {
    let repoPath: String
    let configSHA256: String
    let previousTrustedSHA256: String?
    let setupCommand: String?
    let archiveCommand: String?
    let gateRemovalOnArchiveHook: Bool
    let autoApprovalPreset: String
    let allowRules: [String]
    let riskyFindings: [RiskyConfigFinding]
    var isTrusted: Bool

    var id: String { "\(repoPath)::\(configSHA256)" }

    init(
        repoPath: String,
        configSHA256: String,
        previousTrustedSHA256: String? = nil,
        setupCommand: String? = nil,
        archiveCommand: String? = nil,
        gateRemovalOnArchiveHook: Bool = false,
        autoApprovalPreset: String = "balanced",
        allowRules: [String] = [],
        riskyFindings: [RiskyConfigFinding]? = nil,
        isTrusted: Bool = false
    ) {
        self.repoPath = repoPath
        self.configSHA256 = configSHA256
        self.previousTrustedSHA256 = previousTrustedSHA256
        self.setupCommand = setupCommand
        self.archiveCommand = archiveCommand
        self.gateRemovalOnArchiveHook = gateRemovalOnArchiveHook
        self.autoApprovalPreset = autoApprovalPreset
        self.allowRules = allowRules
        self.riskyFindings = riskyFindings ?? Self.analyzeRiskyFindings(
            preset: autoApprovalPreset,
            allowRules: allowRules,
            setupCommand: setupCommand,
            archiveCommand: archiveCommand
        )
        self.isTrusted = isTrusted
    }

    var normalizedPreset: String {
        AirttyConfigRiskAnalyzer.normalizePreset(autoApprovalPreset)
    }

    var isPresetYolo: Bool { normalizedPreset == "yolo" }

    var hasConfigChanged: Bool {
        guard let previousTrustedSHA256, !previousTrustedSHA256.isEmpty else { return false }
        return previousTrustedSHA256.lowercased() != configSHA256.lowercased()
    }

    /// Rejects `preset: yolo` outright so a malicious or unsafe repo cannot obtain blanket auto-approval.
    var canTrustAndSave: Bool {
        !isPresetYolo && !configSHA256.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func isRiskyRule(_ rule: String) -> Bool {
        let normalized = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        return riskyFindings.contains { $0.rule == normalized }
    }

    static func computeSHA256(for rawYAML: String) -> String {
        let digest = SHA256.hash(data: Data(rawYAML.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func analyzeRiskyFindings(
        preset: String,
        allowRules: [String],
        setupCommand: String?,
        archiveCommand: String?
    ) -> [RiskyConfigFinding] {
        AirttyConfigRiskAnalyzer.analyze(
            preset: preset,
            allowRules: allowRules,
            setupCommand: setupCommand,
            archiveCommand: archiveCommand
        )
    }
}
