import Foundation

/// Per-program exact option-arity read-only grammar & deterministic shell hazard floor.
/// - Every utility defines its own exact 0-argument boolean short flags (`grep` != `rg`, `ss` != `netstat`,
///   `du` excludes `-d`, `df` excludes `-T`), preventing option-argument desynchronization (`rg -r -- --version`).
/// - Value-taking flags are NEVER placed in boolean `shortChars`, eliminating combined-short-flag bypass (`rg -iA`).
/// - Every identifier/unit/user argument rejects leading `-` (`lsof -u -iunknown`).
extension AirTTYCopilotGuards {
    private static let criticalPatterns: [(NSRegularExpression, String, String)] = [
        (try! NSRegularExpression(pattern: #"\bdd\b[^\n;|&]*\bof=/dev/(?:sd[a-z]\d*|nvme\d+n\d+(?:p\d+)?|vd[a-z]\d*|xvd[a-z]\d*|disk\d+(?:s\d+)?|mmcblk\d+)\b"#), "dd_block_device", "直接覆写底层块设备数据"),
        (try! NSRegularExpression(pattern: #"\b(?:mkfs(?:\.[A-Za-z0-9]+)?|wipefs|fdisk|parted|sfdisk)\b[^\n;|&]*/dev/"#), "format_block_device", "格式化或擦除磁盘分区表"),
        (try! NSRegularExpression(pattern: #"\b(?:DROP\s+(?:DATABASE|SCHEMA)|TRUNCATE\s+TABLE)\b"#, options: [.caseInsensitive]), "sql_drop_database", "销毁数据库或清空整表数据"),
        (try! NSRegularExpression(pattern: #"\bDELETE\s+FROM\s+[A-Za-z0-9_.\"']+\s*(?:;|$|\"|')"#, options: [.caseInsensitive]), "sql_unbounded_delete", "无 WHERE 条件的整表删除"),
        (try! NSRegularExpression(pattern: #"\bredis-cli\b[^\n]*\bFLUSH(?:ALL|DB)\b"#, options: [.caseInsensitive]), "redis_flush", "清空 Redis 实例全部键值"),
        (try! NSRegularExpression(pattern: #"\bkubectl\s+delete\s+(?:ns|namespace)\s+(?:prod|production|default|kube-system)\b"#), "k8s_delete_prod_ns", "删除核心或生产 Kubernetes 命名空间"),
        (try! NSRegularExpression(pattern: #"\bterraform\s+destroy\b"#), "terraform_destroy", "销毁 Terraform 托管基础设施"),
        (try! NSRegularExpression(pattern: #"\b(?:systemctl|service|rc-service)\s+(?:stop|disable|mask)\s+(?:ssh|sshd)\b|\b(?:systemctl|service|rc-service)\s+(?:ssh|sshd)\s+stop\b"#), "stop_sshd_lockout", "停止 SSH 服务将导致远端失联锁死"),
        (try! NSRegularExpression(pattern: #"\biptables\s+-F\b|\bufw\s+--force\s+reset\b|\bpfctl\s+-d\b"#), "firewall_flush_lockout", "清空或关闭防火墙规则可能导致断连或暴露"),
        (try! NSRegularExpression(pattern: #"\b(?:curl|wget)\b[^|]*\|\s*(?:sudo\s+)?(?:ba|z)?sh\b"#), "pipe_remote_script_to_shell", "直接通过管道执行未审计远程脚本"),
        (try! NSRegularExpression(pattern: #":\(\)\s*\{\s*:\|:\s*&\s*\}\s*;"#), "fork_bomb", "Shell 进程耗尽炸弹"),
    ]

    private static let highPatterns: [(NSRegularExpression, String, String)] = [
        (try! NSRegularExpression(pattern: #"\bfind\b[^\n]*(?:\s-delete\b|-exec(?:dir)?\s+(?:sudo\s+)?(?:/bin/)?rm\b)"#), "find_delete", "批量查找并直接删除匹配文件"),
        (try! NSRegularExpression(pattern: #"\bdocker(?:\s+compose|-compose)\s+down\b[^\n]*\s(?:-v|--volumes)\b"#), "docker_down_volumes", "停止容器并同时销毁挂载数据卷"),
        (try! NSRegularExpression(pattern: #"\bdocker\s+(?:system\s+prune\s+-a|rm\s+-f|volume\s+rm|volume\s+prune)\b"#), "docker_force_remove", "强制清理容器或持久化数据卷"),
        (try! NSRegularExpression(pattern: #"\bkubectl\s+delete\b"#), "kubectl_delete", "删除 Kubernetes 集群资源"),
        (try! NSRegularExpression(pattern: #"\bkill\s+-9\b|\bkill\s+-KILL\b|\bkillall\b|\bpkill\s+-9\b"#), "sigkill", "强制终止进程可能导致未落盘数据损坏"),
        (try! NSRegularExpression(pattern: #"\bcrontab\s+-r\b"#), "crontab_remove", "清空当前用户全部定时任务"),
        (try! NSRegularExpression(pattern: #"\b(?:shutdown|reboot|poweroff|halt)\b"#), "host_reboot_shutdown", "重启或关闭目标主机"),
        (try! NSRegularExpression(pattern: #"\bDROP\s+TABLE\b"#, options: [.caseInsensitive]), "sql_drop_table", "删除数据库表结构与数据"),
    ]

    private static let lsofInetFlagRegex = try! NSRegularExpression(
        pattern: #"^-i(?:[46])?(?:TCP|UDP)?(?::[0-9]{1,5}(?:-[0-9]{1,5})?)?$"#,
        options: [.caseInsensitive]
    )
    private static let lsofPidListRegex = try! NSRegularExpression(pattern: #"^[1-9][0-9]*(?:,[1-9][0-9]*)*$"#)
    private static let lsofUserListRegex = try! NSRegularExpression(
        pattern: #"^\^?[A-Za-z0-9_][A-Za-z0-9_.-]*(?:,\^?[A-Za-z0-9_][A-Za-z0-9_.-]*)*$"#
    )
    private static let lsofCommandNameRegex = try! NSRegularExpression(pattern: #"^[A-Za-z0-9_][A-Za-z0-9_.-]*$"#)
    private static let lsofStateFlags: Set<String> = [
        "-sTCP:LISTEN", "-sTCP:ESTABLISHED", "-sTCP:CLOSED", "-sTCP:TIME_WAIT", "-sTCP:CLOSE_WAIT",
    ]
    private static let systemdSafeUnitRegex = try! NSRegularExpression(pattern: #"^[A-Za-z0-9_][A-Za-z0-9_.@-]*$"#)
    private static let readonlyDisallowedScalars = Set("*?[]{}~!$`<>&\n\r\t\0#".unicodeScalars)

    private static let criticalSystemRoots: Set<String> = [
        "/", "/*", "~", "~/", "$HOME", "${HOME}",
        "/etc", "/usr", "/var", "/bin", "/sbin", "/lib", "/lib64",
        "/boot", "/root", "/Users", "/System", "/Library", "/Applications", "/private", "/dev", "/opt",
    ]
    private static let systemWorkingDirectories: Set<String> = [
        "/", "/etc", "/usr", "/var", "/bin", "/sbin", "/lib", "/System", "/Library", "/Users",
    ]
    private static let gitReadonlyBranchFlags: Set<String> = [
        "-a", "--all", "-r", "--remotes", "-v", "-vv", "--list", "--show-current",
    ]

    private enum ValueFlagDomain {
        case nonNegativeDigits
        case positiveDigits
        case patternText
    }

    public static func deterministicRiskFloor(
        command: String,
        host: AirTTYCopilotHostProfile? = nil
    ) -> (level: AirTTYCopilotRiskLevel, tag: String, reason: String)? {
        let strippedControl = String(command.unicodeScalars.filter { $0.value >= 0x20 || $0 == "\n" || $0 == "\t" })
        let s = trimASCIIBlanksAndNewlines(strippedControl)
        guard !s.isEmpty else { return nil }

        let extracted = analyzeShellSyntax(s)
        let candidateExpressions = [s] + extracted.allSegments
        var highest: (level: AirTTYCopilotRiskLevel, tag: String, reason: String)?

        func consider(_ match: (level: AirTTYCopilotRiskLevel, tag: String, reason: String)?) {
            guard let match else { return }
            if let current = highest {
                if match.level > current.level { highest = match }
            } else {
                highest = match
            }
        }

        for expr in candidateExpressions {
            let range = NSRange(expr.startIndex..<expr.endIndex, in: expr)
            for (rx, tag, reason) in criticalPatterns where rx.firstMatch(in: expr, range: range) != nil {
                return (.critical, tag, reason)
            }
            for (rx, tag, reason) in highPatterns where rx.firstMatch(in: expr, range: range) != nil {
                consider((.high, tag, reason))
            }
            let toks = AirTTYCopilotPacket.posixSplitTokens(expr)
                ?? expr.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" }).map(String.init)
            if let tokenMatch = structuralTokenRiskFloor(tokens: toks, host: host) {
                if tokenMatch.level == .critical { return tokenMatch }
                consider(tokenMatch)
            }
        }
        return highest
    }

    public static func isStrictlyReadonlyCommand(_ command: String) -> Bool {
        guard let canonical = canonicalSingleLineCommand(command) else { return false }
        for scalar in canonical.unicodeScalars where readonlyDisallowedScalars.contains(scalar) {
            return false
        }
        let syntax = analyzeShellSyntax(canonical)
        guard !syntax.hasComplexSyntax, !syntax.topLevelSegments.isEmpty else { return false }

        for seg in syntax.topLevelSegments {
            guard let toks = AirTTYCopilotPacket.posixSplitTokens(seg), !toks.isEmpty else { return false }
            guard isStrictlyReadonlySegment(tokens: toks) else { return false }
        }
        return true
    }

    private static func isStrictlyReadonlySegment(tokens: [String]) -> Bool {
        let head = tokens[0]
        guard !head.isEmpty, !head.contains("/"), !head.contains("="), head != "sudo" else { return false }
        let args = Array(tokens.dropFirst())

        switch head {
        case "pwd": return args.allSatisfy { $0 == "-L" || $0 == "-P" }
        case "whoami", "vm_stat", "memory_pressure", "sw_vers": return args.isEmpty
        case "uname":
            let res = validateClosedFlags(args, booleanShortChars: Set("asrmnvpo"))
            return res.ok && res.positionals.isEmpty && !args.contains("--")
        case "uptime": return args.allSatisfy { $0 == "-p" || $0 == "-s" }
        case "hostname": return args.count <= 1 && args.allSatisfy { ["-f", "-s", "-d", "-i", "-I"].contains($0) }
        case "free":
            let res = validateClosedFlags(args, booleanShortChars: Set("hmgbw"), exactFlags: ["--human", "--mega", "--giga"])
            return res.ok && res.positionals.isEmpty && !args.contains("--")
        case "id":
            let res = validateClosedFlags(args, booleanShortChars: Set("ugGn"))
            return res.ok && res.positionals.count <= 1 && res.positionals.allSatisfy { matchesEntire(lsofCommandNameRegex, $0) }
        case "which":
            let res = validateClosedFlags(args, booleanShortChars: Set("a"))
            return res.ok && !res.positionals.isEmpty && res.positionals.allSatisfy { !$0.isEmpty && !$0.hasPrefix("-") }
        case "ls":
            return validateClosedFlags(args, booleanShortChars: Set("lahtr1FSdCRiG"), exactFlags: ["--color=auto", "--color=never", "--color=always"]).ok
        case "cat": return validateClosedFlags(args, booleanShortChars: Set("nbsetvA")).ok
        case "head", "tail":
            return validateClosedFlags(args, booleanShortChars: Set("qv"), valueFlags: ["-n": .positiveDigits, "-c": .positiveDigits], allowNumericShortFlag: true).ok
        case "wc": return validateClosedFlags(args, booleanShortChars: Set("lwcLm")).ok
        case "du":
            // `d` takes a depth argument on macOS BSD `du`, so `d` MUST NEVER appear in `booleanShortChars`!
            return validateClosedFlags(args, booleanShortChars: Set("shkax"), exactFlags: ["--max-depth=1", "--max-depth=2"], valueFlags: ["-d": .nonNegativeDigits]).ok
        case "df":
            // `T` takes a fstype argument on macOS BSD `df`, so `T` is excluded from `booleanShortChars`.
            return validateClosedFlags(args, booleanShortChars: Set("hHkiPl")).ok
        case "grep", "egrep", "fgrep":
            // Pure 0-arg boolean flags in POSIX/BSD/GNU `grep` (`A/B/C/e/m/f` take values and are excluded from `booleanShortChars`).
            let res = validateClosedFlags(
                args, booleanShortChars: Set("inrvclwqFEHho"),
                exactFlags: ["--color=never", "--color=auto"],
                valueFlags: [
                    "-e": .patternText, "-m": .positiveDigits,
                    "-A": .nonNegativeDigits, "-B": .nonNegativeDigits, "-C": .nonNegativeDigits,
                ]
            )
            return res.ok && !res.positionals.isEmpty
        case "rg":
            // In `ripgrep`, `-r` is `--replace <TEXT>` (takes 1 value!), so `-r` and `A/B/C/e/m` are excluded from `booleanShortChars`!
            let isFilesOnly = args.contains("--files")
            let res = validateClosedFlags(
                args, booleanShortChars: Set("invcwlqFSu"),
                exactFlags: ["--color=never", "--color=auto", "--files", "--hidden", "--no-heading"],
                valueFlags: [
                    "-e": .patternText, "-m": .positiveDigits,
                    "-A": .nonNegativeDigits, "-B": .nonNegativeDigits, "-C": .nonNegativeDigits,
                ]
            )
            return res.ok && (isFilesOnly || !res.positionals.isEmpty || args.contains("-e"))
        case "lsof": return isClosedReadonlyLsof(args: args)
        case "ss":
            let res = validateClosedFlags(args, booleanShortChars: Set("tulnp46aeor"))
            return res.ok && res.positionals.isEmpty
        case "netstat":
            // Only 0-arg flags shared cleanly across macOS BSD & Linux (`-p` differs in arity: 1-arg on BSD vs 0-arg on Linux).
            let res = validateClosedFlags(args, booleanShortChars: Set("anrlv"))
            return res.ok && res.positionals.isEmpty && !args.contains("--")
        case "git": return isClosedReadonlyGit(args: args)
        case "systemctl":
            guard let verb = args.first, ["status", "is-active", "is-enabled"].contains(verb) else { return false }
            let res = validateClosedFlags(Array(args.dropFirst()), booleanShortChars: Set("l"), exactFlags: ["--no-pager"])
            guard res.ok, res.positionals.count == 1 else { return false }
            return matchesEntire(systemdSafeUnitRegex, res.positionals[0])
        case "docker": return args == ["ps"] || args == ["ps", "-a"] || args == ["images"] || args == ["version"] || args == ["info"]
        case "nginx", "httpd", "apache2": return args == ["-t"]
        default: return false
        }
    }

    private static func isClosedReadonlyLsof(args: [String]) -> Bool {
        var idx = 0
        while idx < args.count {
            let arg = args[idx]
            if arg == "--" {
                return args[(idx + 1)...].allSatisfy { !$0.isEmpty }
            } else if lsofStateFlags.contains(arg) {
                idx += 1
            } else if arg.hasPrefix("-i") {
                guard matchesEntire(lsofInetFlagRegex, arg) else { return false }
                idx += 1
            } else if arg == "-p" {
                guard idx + 1 < args.count, matchesEntire(lsofPidListRegex, args[idx + 1]) else { return false }
                idx += 2
            } else if arg == "-u" {
                guard idx + 1 < args.count, matchesEntire(lsofUserListRegex, args[idx + 1]) else { return false }
                idx += 2
            } else if arg == "-c" {
                guard idx + 1 < args.count, matchesEntire(lsofCommandNameRegex, args[idx + 1]) else { return false }
                idx += 2
            } else if arg == "+D" || arg == "+d" {
                guard idx + 1 < args.count else { return false }
                let dir = args[idx + 1]
                guard !dir.isEmpty, !dir.hasPrefix("-"), !dir.hasPrefix("+") else { return false }
                idx += 2
            } else if arg.hasPrefix("-") && !arg.hasPrefix("--") && arg.count > 1 {
                let allowed = Set("nPlat")
                guard arg.dropFirst().allSatisfy({ allowed.contains($0) }) else { return false }
                idx += 1
            } else if !arg.hasPrefix("-") && !arg.hasPrefix("+") {
                idx += 1
            } else {
                return false
            }
        }
        return true
    }

    private static func isClosedReadonlyGit(args: [String]) -> Bool {
        guard let sub = args.first else { return false }
        let rest = Array(args.dropFirst())
        switch sub {
        case "status":
            return rest.allSatisfy { ["-s", "-b", "-sb", "--short", "--branch", "--porcelain"].contains($0) }
        case "branch":
            return rest.allSatisfy { gitReadonlyBranchFlags.contains($0) }
        case "remote":
            return rest.isEmpty || rest == ["-v"] || rest == ["--verbose"]
        case "tag":
            return rest.isEmpty || rest == ["-l"] || rest == ["--list"]
        case "diff":
            return validateClosedFlags(rest, booleanShortChars: [], exactFlags: ["--stat", "--cached", "--staged", "--name-only", "--name-status"]).ok
        case "log":
            return validateClosedFlags(rest, booleanShortChars: [], exactFlags: ["--oneline", "--graph", "--decorate", "--stat"], valueFlags: ["-n": .positiveDigits], allowNumericShortFlag: true).ok
        case "rev-parse":
            return rest == ["HEAD"] || rest == ["--abbrev-ref", "HEAD"] || rest == ["--show-toplevel"]
        default:
            return false
        }
    }

    private static func validateClosedFlags(
        _ args: [String],
        booleanShortChars: Set<Character>,
        exactFlags: Set<String> = [],
        valueFlags: [String: ValueFlagDomain] = [:],
        allowNumericShortFlag: Bool = false
    ) -> (ok: Bool, positionals: [String]) {
        var positionals: [String] = []
        var idx = 0
        var afterDoubleDash = false
        while idx < args.count {
            let arg = args[idx]
            if afterDoubleDash { positionals.append(arg); idx += 1; continue }
            if arg == "--" { afterDoubleDash = true; idx += 1; continue }
            if arg == "-" || !arg.hasPrefix("-") { positionals.append(arg); idx += 1; continue }
            if exactFlags.contains(arg) { idx += 1; continue }
            if let domain = valueFlags[arg] {
                guard idx + 1 < args.count else { return (false, []) }
                let val = args[idx + 1]
                guard !val.isEmpty else { return (false, []) }
                switch domain {
                case .nonNegativeDigits:
                    guard val.count <= 9, val.unicodeScalars.allSatisfy({ ("0"..."9").contains($0) }) else { return (false, []) }
                case .positiveDigits:
                    guard val.count <= 9, let first = val.unicodeScalars.first, ("1"..."9").contains(first),
                          val.unicodeScalars.allSatisfy({ ("0"..."9").contains($0) }) else { return (false, []) }
                case .patternText:
                    break
                }
                idx += 2; continue
            }
            if arg.hasPrefix("--") { return (false, []) }
            let body = arg.dropFirst()
            guard !body.isEmpty else { return (false, []) }
            if allowNumericShortFlag && body.count <= 9 && body.unicodeScalars.allSatisfy({ ("0"..."9").contains($0) }) { idx += 1; continue }
            guard body.allSatisfy({ booleanShortChars.contains($0) }) else { return (false, []) }
            idx += 1
        }
        return (true, positionals)
    }

    private static func matchesEntire(_ regex: NSRegularExpression, _ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        return regex.firstMatch(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)) != nil
    }

    private static func structuralTokenRiskFloor(
        tokens: [String],
        host: AirTTYCopilotHostProfile?
    ) -> (level: AirTTYCopilotRiskLevel, tag: String, reason: String)? {
        var idx = 0
        while idx < tokens.count {
            let base = URL(fileURLWithPath: tokens[idx]).lastPathComponent
            if ["sudo", "command", "env", "nohup", "time", "nice"].contains(base) {
                idx += 1
                if base == "sudo" {
                    while idx < tokens.count, tokens[idx].hasPrefix("-"), tokens[idx] != "--" {
                        if ["-u", "-g", "-C", "-D", "-R", "-T"].contains(tokens[idx]) { idx += 2 } else { idx += 1 }
                    }
                    if idx < tokens.count, tokens[idx] == "--" { idx += 1 }
                }
                continue
            }
            if tokens[idx].contains("=") && !tokens[idx].hasPrefix("-") && !tokens[idx].hasPrefix("/") {
                idx += 1; continue
            }
            break
        }
        guard idx < tokens.count else { return nil }
        let head = URL(fileURLWithPath: tokens[idx]).lastPathComponent
        let args = Array(tokens[(idx + 1)...])

        switch head {
        case "rm":
            var hasRecursive = false, hasNoPreserveRoot = false, afterDoubleDash = false
            var targets: [String] = []
            for arg in args {
                if afterDoubleDash { targets.append(arg) }
                else if arg == "--" { afterDoubleDash = true }
                else if arg == "--no-preserve-root" { hasNoPreserveRoot = true }
                else if arg == "--recursive" { hasRecursive = true }
                else if arg.hasPrefix("--") { continue }
                else if arg.hasPrefix("-") && arg.count > 1 {
                    let flags = arg.dropFirst()
                    if flags.contains("r") || flags.contains("R") { hasRecursive = true }
                } else { targets.append(arg) }
            }
            if hasNoPreserveRoot { return (.critical, "rm_root_or_system", "递归强制删除系统核心目录") }
            if hasRecursive {
                for rawTarget in targets where isCriticalSystemRmTarget(rawTarget, cwd: host?.cwd) {
                    return (.critical, "rm_root_or_system", "递归强制删除系统核心目录")
                }
                return (.high, "rm_rf", "递归删除文件或目录，不可恢复")
            }
        case "chmod":
            if args.contains(where: { $0 == "777" || $0 == "0777" || $0 == "a+rwx" || $0 == "ugo+rwx" }) {
                return (.high, "chmod_777", "开放全局读写执行权限存在安全风险")
            }
        case "diskutil":
            if args.contains(where: { ["eraseDisk", "eraseVolume", "partitionDisk", "zeroDisk", "secureErase"].contains($0) }) {
                return (.critical, "format_block_device", "擦除或重分区磁盘卷")
            }
        case "git":
            guard let sub = args.first else { return nil }
            let rest = Array(args.dropFirst())
            if sub == "push", rest.contains(where: { $0 == "-f" || $0 == "--force" || $0.hasPrefix("--force-with-lease") || $0.hasPrefix("+") }) {
                return (.high, "git_force_push", "强制推送将覆写远端分支提交历史")
            }
            if sub == "reset", rest.contains("--hard") {
                return (.high, "git_hard_reset_or_clean", "丢弃本地未提交改动或未跟踪文件")
            }
            if sub == "clean", rest.contains(where: { $0 == "--force" || ($0.hasPrefix("-") && !$0.hasPrefix("--") && $0.contains("f")) }) {
                return (.high, "git_hard_reset_or_clean", "丢弃本地未提交改动或未跟踪文件")
            }
        default: break
        }
        return nil
    }

    private static func isCriticalSystemRmTarget(_ rawTarget: String, cwd: String?) -> Bool {
        let trimmed = rawTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if criticalSystemRoots.contains(trimmed) { return true }
        var normalized = trimmed
        while normalized.count > 1 && normalized.hasSuffix("/*") {
            normalized = String(normalized.dropLast(2))
            if normalized.isEmpty { normalized = "/" }
            if criticalSystemRoots.contains(normalized) { return true }
        }
        while normalized.count > 1 && normalized.hasSuffix("/") { normalized.removeLast() }
        if criticalSystemRoots.contains(normalized) { return true }
        for sysPrefix in ["/etc/", "/System/", "/usr/bin", "/usr/sbin", "/usr/lib"] where normalized.hasPrefix(sysPrefix) {
            return true
        }
        if trimmed == "*" || trimmed == "./*" || trimmed == ".", let cwd {
            var normCwd = cwd
            while normCwd.count > 1 && normCwd.hasSuffix("/") { normCwd.removeLast() }
            if systemWorkingDirectories.contains(normCwd) || normCwd.hasPrefix("/etc/") {
                return true
            }
        }
        return false
    }
}
