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

    /// Hard protection guard: never silently delete dirty, unpushed, or archive-hook-gated failures.
    var requiresDeleteConfirmation: Bool {
        isDirty || unpushedCount > 0 || isBlockedByArchiveHook
    }

    var deleteProtectionReasons: [String] {
        var reasons: [String] = []
        if isDirty {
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
        autoApprovalPreset.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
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
        var findings: [RiskyConfigFinding] = []
        let cleanPreset = preset.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if cleanPreset == "yolo" {
            findings.append(RiskyConfigFinding(
                id: "preset-yolo",
                rule: "autoApproval.preset: yolo",
                reason: "禁止使用 preset: yolo（绕过分级自动审批与 Tier C 硬红线），必须改为 strict 或 balanced。",
                severity: .critical
            ))
        } else if !cleanPreset.isEmpty && cleanPreset != "strict" && cleanPreset != "balanced" {
            findings.append(RiskyConfigFinding(
                id: "preset-unknown-\(cleanPreset)",
                rule: "autoApproval.preset: \(preset)",
                reason: "未知的 autoApproval.preset，仅推荐使用 strict 或 balanced。",
                severity: .warning
            ))
        }

        let criticalExact: Set<String> = [
            "*", "*:*", "shell:*", "bash:*", "zsh:*", "sh:*",
            "exec:*", "tool:*", "write:*", "edit:*", "deploy:*", "git:*"
        ]
        let criticalPrefixes = [
            "git:push", "deploy:", "shell:rm", "shell:sudo", "shell:chmod",
            "shell:chown", "shell:curl", "shell:wget", "shell:sh ", "shell:bash ",
            "shell:eval", "edit:secrets", "edit:.env", "edit:**/.env"
        ]
        let criticalFragments = [
            "rm -rf", "git push -f", "git push --force", "--dangerously-skip-permissions",
            "--yolo", "--no-verify", "| sh", "| bash"
        ]
        let safeBroadPrefixes: Set<String> = ["read:*", "search:*"]

        for (index, rawRule) in allowRules.enumerated() {
            let trimmed = rawRule.trimmingCharacters(in: .whitespacesAndNewlines)
            let lowered = trimmed.lowercased().replacingOccurrences(of: ": *", with: ":*")
            guard !trimmed.isEmpty, !safeBroadPrefixes.contains(lowered) else { continue }

            if criticalExact.contains(lowered) {
                findings.append(RiskyConfigFinding(
                    id: "rule-\(index)-wildcard",
                    rule: trimmed,
                    reason: "高危全通配符放行规则：允许静默执行任意命令或写入任意文件。",
                    severity: .critical
                ))
            } else if criticalPrefixes.contains(where: { lowered.hasPrefix($0) }) {
                findings.append(RiskyConfigFinding(
                    id: "rule-\(index)-prefix",
                    rule: trimmed,
                    reason: "触碰 Tier C 高危边界（推送/部署/破坏性命令/凭据路径），严禁自动放行。",
                    severity: .critical
                ))
            } else if criticalFragments.contains(where: { lowered.contains($0) }) {
                findings.append(RiskyConfigFinding(
                    id: "rule-\(index)-fragment",
                    rule: trimmed,
                    reason: "包含高危命令片段或跳过安全检查参数。",
                    severity: .critical
                ))
            } else if lowered.hasPrefix("shell:") && lowered.contains("*") {
                findings.append(RiskyConfigFinding(
                    id: "rule-\(index)-shell-glob",
                    rule: trimmed,
                    reason: "宽泛的 Shell 通配符规则，可能扩大仓库自动审批白名单。",
                    severity: .warning
                ))
            } else if lowered.hasSuffix(":*") {
                findings.append(RiskyConfigFinding(
                    id: "rule-\(index)-domain-glob",
                    rule: trimmed,
                    reason: "宽泛命名空间通配符，建议收敛为具体子命令。",
                    severity: .warning
                ))
            }
        }

        let hookChecks: [(String, String?)] = [("hooks.setup", setupCommand), ("hooks.archive", archiveCommand)]
        let riskyHookTokens = ["curl ", "wget ", "rm -rf /", "sudo ", "eval ", "base64 -d"]
        for (label, maybeCommand) in hookChecks {
            guard let command = maybeCommand?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !command.isEmpty else { continue }
            let lowered = command.lowercased()
            if (lowered.contains("curl ") || lowered.contains("wget "))
                && (lowered.contains("| sh") || lowered.contains("| bash")) {
                findings.append(RiskyConfigFinding(
                    id: "hook-\(label)-pipe-shell",
                    rule: label,
                    reason: "检测到远程脚本管道执行（curl/wget | sh），存在仓库 RCE 风险。",
                    severity: .critical
                ))
            } else if let hit = riskyHookTokens.first(where: { lowered.contains($0) }) {
                findings.append(RiskyConfigFinding(
                    id: "hook-\(label)-\(hit.trimmingCharacters(in: .whitespaces))",
                    rule: label,
                    reason: "钩子命令包含敏感指令「\(hit.trimmingCharacters(in: .whitespaces))」，信任前请逐字核对。",
                    severity: .warning
                ))
            }
        }

        return findings
    }
}
