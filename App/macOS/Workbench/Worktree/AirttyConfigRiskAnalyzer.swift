import Foundation

/// Pre-compiled, whitespace-normalizing security scanner for repository `airtty.yaml` drafts.
/// Flags `preset: yolo`, broad wildcards, Tier C prefixes, and all distinct risky hook patterns.
enum AirttyConfigRiskAnalyzer {
    private static let colonWhitespaceRegex = try! NSRegularExpression(pattern: "\\s*:\\s*")
    private static let whitespaceRunRegex = try! NSRegularExpression(pattern: "\\s+")

    private static let shellDangerousCmdRegex = try! NSRegularExpression(
        pattern: "^shell:(?:/[^\\s*]+/)?(?:rm|sudo|chmod|chown|curl|wget|sh|bash|zsh|eval)(?:$|[\\s*/])"
    )
    private static let hookPipeShellRegex = try! NSRegularExpression(
        pattern: "(?i)\\b(?:curl|wget)\\b[^;\\n]*\\|\\s*(?:/[^\\s|]+/)?(?:sh|bash|zsh)\\b"
    )
    private static let hookProcessSubRegex = try! NSRegularExpression(
        pattern: "(?i)\\b(?:sh|bash|zsh)\\s*<\\(\\s*(?:curl|wget)\\b"
    )
    private static let hookRmRecursiveForceRegex = try! NSRegularExpression(
        pattern: "(?i)(?:^|[\\s;&|(])rm\\s+(?:-[a-z]*r[a-z]*f|-[a-z]*f[a-z]*r|-r\\s+-f|-f\\s+-r|--recursive\\s+--force|--force\\s+--recursive)(?:$|[\\s;&|)])"
    )
    private static let hookWarningRules: [(id: String, label: String, regex: NSRegularExpression)] = [
        ("sudo", "sudo", try! NSRegularExpression(pattern: "(?i)(?:^|[\\s;&|(])sudo\\b")),
        ("eval", "eval", try! NSRegularExpression(pattern: "(?i)(?:^|[\\s;&|(])eval\\b")),
        ("base64", "base64 -d", try! NSRegularExpression(pattern: "(?i)\\bbase64\\s+(?:-[a-z]*[dD]|--decode)\\b")),
        ("curl", "curl", try! NSRegularExpression(pattern: "(?i)(?:^|[\\s;&|(])curl\\b")),
        ("wget", "wget", try! NSRegularExpression(pattern: "(?i)(?:^|[\\s;&|(])wget\\b"))
    ]

    private static let criticalExact: Set<String> = [
        "*", "**", "*:*", "*:**", "**:*", "**:**",
        "shell:*", "shell:**", "bash:*", "bash:**", "zsh:*", "zsh:**", "sh:*", "sh:**",
        "exec:*", "exec:**", "tool:*", "tool:**", "write:*", "write:**",
        "edit:*", "edit:**", "deploy:*", "deploy:**", "git:*", "git:**",
        "bash", "sh", "zsh", "shell", "exec"
    ]

    private static let criticalPrefixes = [
        "git:push", "deploy:", "edit:secrets", "edit:.env", "edit:**/.env",
        "write:secrets", "write:.env", "write:**/.env"
    ]

    private static let criticalFragments = [
        "rm -rf", "rm -fr", "git push -f", "git push --force",
        "--dangerously-skip-permissions", "--yolo", "--no-verify",
        "| sh", "|sh", "| bash", "|bash", "| zsh", "|zsh"
    ]

    private static let safeBroadPrefixes: Set<String> = ["read:*", "search:*"]

    static func normalizePreset(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.count >= 2,
              (value.hasPrefix("\"") && value.hasSuffix("\""))
                || (value.hasPrefix("'") && value.hasSuffix("'")) {
            value = String(value.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return value.trimmingCharacters(in: CharacterSet(charactersIn: "\"'").union(.whitespacesAndNewlines)).lowercased()
    }

    static func normalizeAllowRule(_ raw: String) -> String {
        let lowered = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lowered.isEmpty else { return "" }
        let noColonSpaces = colonWhitespaceRegex.stringByReplacingMatches(
            in: lowered, range: NSRange(lowered.startIndex..., in: lowered), withTemplate: ":"
        )
        return whitespaceRunRegex.stringByReplacingMatches(
            in: noColonSpaces, range: NSRange(noColonSpaces.startIndex..., in: noColonSpaces), withTemplate: " "
        )
    }

    static func analyze(
        preset: String,
        allowRules: [String],
        setupCommand: String?,
        archiveCommand: String?
    ) -> [RiskyConfigFinding] {
        var findings: [RiskyConfigFinding] = []
        let cleanPreset = normalizePreset(preset)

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

        for (index, rawRule) in allowRules.enumerated() {
            let trimmed = rawRule.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalized = normalizeAllowRule(trimmed)
            guard !trimmed.isEmpty, !safeBroadPrefixes.contains(normalized) else { continue }

            if criticalExact.contains(normalized) {
                findings.append(RiskyConfigFinding(
                    id: "rule-\(index)-wildcard", rule: trimmed,
                    reason: "高危全通配符或裸 Shell 放行规则：允许静默执行任意命令或写入任意文件。",
                    severity: .critical
                ))
            } else if criticalPrefixes.contains(where: { normalized.hasPrefix($0) })
                        || matches(shellDangerousCmdRegex, in: normalized) {
                findings.append(RiskyConfigFinding(
                    id: "rule-\(index)-prefix", rule: trimmed,
                    reason: "触碰 Tier C 高危边界（推送/部署/破坏性命令/凭据路径），严禁自动放行。",
                    severity: .critical
                ))
            } else if criticalFragments.contains(where: { normalized.contains($0) })
                        || matches(hookRmRecursiveForceRegex, in: normalized)
                        || matches(hookPipeShellRegex, in: normalized)
                        || matches(hookProcessSubRegex, in: normalized) {
                findings.append(RiskyConfigFinding(
                    id: "rule-\(index)-fragment", rule: trimmed,
                    reason: "包含高危命令片段或跳过安全检查参数。",
                    severity: .critical
                ))
            } else if normalized.hasPrefix("shell:") && normalized.contains("*") {
                findings.append(RiskyConfigFinding(
                    id: "rule-\(index)-shell-glob", rule: trimmed,
                    reason: "宽泛的 Shell 通配符规则，可能扩大仓库自动审批白名单。",
                    severity: .warning
                ))
            } else if normalized.hasSuffix(":*") || normalized.hasSuffix(":**") {
                findings.append(RiskyConfigFinding(
                    id: "rule-\(index)-domain-glob", rule: trimmed,
                    reason: "宽泛命名空间通配符，建议收敛为具体子命令。",
                    severity: .warning
                ))
            }
        }

        for (label, maybeCommand) in [("hooks.setup", setupCommand), ("hooks.archive", archiveCommand)] {
            guard let command = maybeCommand?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !command.isEmpty else { continue }
            findings.append(contentsOf: scanHook(label: label, command: command))
        }
        return findings
    }

    private static func scanHook(label: String, command: String) -> [RiskyConfigFinding] {
        var hits: [RiskyConfigFinding] = []
        let hasRemoteExec = matches(hookPipeShellRegex, in: command) || matches(hookProcessSubRegex, in: command)
        if hasRemoteExec {
            hits.append(RiskyConfigFinding(
                id: "hook-\(label)-remote-exec", rule: label,
                reason: "检测到远程脚本管道或进程替换执行（curl/wget → sh/bash/zsh），存在仓库 RCE 风险。",
                severity: .critical
            ))
        }
        if matches(hookRmRecursiveForceRegex, in: command) {
            hits.append(RiskyConfigFinding(
                id: "hook-\(label)-rm-rf", rule: label,
                reason: "检测到递归强制删除命令（rm -rf / rm -fr），信任前请确认目标路径安全。",
                severity: .critical
            ))
        }
        if command.lowercased().contains("--dangerously-skip-permissions") {
            hits.append(RiskyConfigFinding(
                id: "hook-\(label)-skip-perms", rule: label,
                reason: "检测到跳过权限检查参数（--dangerously-skip-permissions）。",
                severity: .critical
            ))
        }
        for rule in hookWarningRules {
            if hasRemoteExec && (rule.id == "curl" || rule.id == "wget") { continue }
            if matches(rule.regex, in: command) {
                hits.append(RiskyConfigFinding(
                    id: "hook-\(label)-\(rule.id)", rule: label,
                    reason: "钩子命令包含敏感指令「\(rule.label)」，信任前请逐字核对。",
                    severity: .warning
                ))
            }
        }
        return hits
    }

    private static func matches(_ regex: NSRegularExpression, in text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }
}
