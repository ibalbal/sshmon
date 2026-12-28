import Foundation

/// Byte-accurate `<|airtty:v1|>` two-zone context packet serializer matching Python `copilot/packet.py`.
///
/// Zone 1 (`<|airtty:v1|>` ... `[recent]`) is session-stable and shared across all 8 tasks via
/// `llama-server` `cache_prompt: true`; Zone 2 (`[task]` ... `[output]\n`) carries only the short task tail.
/// Deterministic `<1ms` candidate synthesis and POSIX shell quoting live in `AirTTYCopilotPacket+Completion.swift`.
public enum AirTTYCopilotPacket {
    public static let version = "v1"
    public static let header = "<|airtty:v1|>"
    public static let endToken = "[end]"
    public static let noneToken = "<none>"
    public static let cannotToken = "<cannot>"

    public static let maxEnvItems = 24
    public static let maxBranches = 16
    public static let maxRecentItems = 3
    public static let maxRecentLines = 6
    public static let maxRecentChars = 160
    public static let maxExtraDirs = 3
    public static let maxCandidates = 8

    public static let netTools = ["ss", "lsof", "netstat", "ip"]
    public static let editTools = ["vim", "nvim", "vi", "nano"]
    public static let webTools = ["nginx", "httpd", "apache2", "caddy"]
    public static let coreTools = [
        "docker", "docker-compose", "podman", "kubectl", "helm", "git", "gh",
        "python3", "pip", "uv", "node", "npm", "pnpm", "go", "cargo", "make", "cmake",
        "psql", "pg_dump", "mysql", "mysqldump", "redis-cli", "sqlite3",
        "curl", "wget", "ssh", "scp", "rsync", "openssl", "tar", "gzip", "zip", "unzip",
        "find", "grep", "rg", "awk", "sed", "du", "df", "ps", "kill", "lsof", "jq",
        "tmux", "htop", "certbot", "ufw", "firewall-cmd", "iptables",
        "shasum", "sha256sum", "md5sum", "date", "stat", "realpath", "xargs", "diff",
        "apt", "apt-get", "dnf", "apk", "pacman", "brew",
        "systemctl", "rc-service", "service", "journalctl", "launchctl", "pytest",
    ]
    public static let shellBuiltins: Set<String> = [
        "cd", "echo", "printf", "test", "[", "true", "false", "exit", "export", "pwd",
        "type", "command", "unset", "read", "source", ".", "umask", "alias", "history", "clear",
    ]
    /// Standard POSIX + macOS base utilities present on real systems (`grader.py` `_COMMON_BINS` parity).
    public static let commonPosixBins: Set<String> = [
        "ls", "cat", "grep", "egrep", "fgrep", "find", "awk", "sed", "sort", "uniq", "head",
        "tail", "wc", "xargs", "cut", "tr", "tee", "diff", "du", "df", "ps", "top", "kill",
        "chmod", "chown", "cp", "mv", "rm", "mkdir", "rmdir", "touch", "ln", "stat", "file",
        "tar", "gzip", "gunzip", "zip", "unzip", "date", "id", "whoami", "uname", "hostname",
        "uptime", "echo", "printf", "sleep", "which", "env", "basename", "dirname", "less", "more",
        "pbcopy", "pbpaste", "open", "sw_vers", "diskutil", "defaults", "plutil", "codesign",
        "xcrun", "xcodebuild", "swift",
    ]
    public static let openEndedBareCommands: Set<String> = [
        "sed", "awk", "grep", "rg", "find", "echo", "printf", "cat", "ls", "rm", "cp", "mv",
        "chmod", "chown", "mkdir", "touch", "curl", "wget", "python3", "node", "jq", "tar",
        "kill", "ssh", "scp", "rsync", "xargs", "head", "tail", "wc", "du", "stat", "diff",
    ]

    static let subcommands: [String: [String]] = [
        "systemctl": ["status", "restart", "reload", "start", "stop", "enable", "disable", "daemon-reload", "list-units", "is-active"],
        "rc-service": ["status", "restart", "reload", "start", "stop"],
        "service": ["status", "restart", "reload", "start", "stop"],
        "git": ["status", "switch", "checkout", "pull", "push", "log", "diff", "branch", "stash", "restore", "add", "commit", "reset", "grep", "show", "rev-parse", "fetch"],
        "docker": ["ps", "logs", "exec", "restart", "stop", "start", "inspect", "compose", "images", "build", "rm", "stats"],
        "kubectl": ["get", "describe", "logs", "exec", "apply", "delete", "rollout", "top", "port-forward"],
        "brew": ["install", "list", "outdated", "upgrade", "services", "info", "uninstall", "doctor"],
        "apt": ["update", "upgrade", "install", "remove", "search", "autoremove"],
        "apk": ["add", "del", "update", "info", "search"],
        "dnf": ["install", "remove", "upgrade", "search", "info"],
    ]

    static let safePosixArgScalars = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "@%_-+=:,./"))
    static let quotedPathRegex = try! NSRegularExpression(pattern: #"['"]([^'"]+/[^'"]*)['"]"#)
    static let dirRefRegex = try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9_.-])(/(?:[^\s"'`]+/)+[^\s"'`]*)"#)

    public static func hostLine(_ host: AirTTYCopilotHostProfile) -> String {
        "\(host.osName) \(host.osVersion) · \(host.arch) · \(host.shellName) \(host.shellVersion) · \(host.packageManager) · \(host.initSystem) · \(host.userland.rawValue)"
    }

    public static func userLine(_ host: AirTTYCopilotHostProfile) -> String {
        let sudoTag = (host.hasSudo || host.bins.contains("sudo")) ? "sudo" : "nosudo"
        return "\(host.user) · \(sudoTag)"
    }

    public static func capsLine(_ host: AirTTYCopilotHostProfile) -> String {
        let bins = host.bins
        let net = netTools.filter { bins.contains($0) }
        let edit = editTools.filter { bins.contains($0) }
        let web = webTools.filter { bins.contains($0) }
        let skip = Set(net).union(edit).union(web)
        var seen = Set<String>()
        var tools: [String] = []
        for tool in coreTools where bins.contains(tool) && !skip.contains(tool) && seen.insert(tool).inserted {
            tools.append(tool)
            if tools.count == 18 { break }
        }
        let netText = net.isEmpty ? "-" : net.joined(separator: ",")
        let editText = edit.isEmpty ? "-" : edit.joined(separator: ",")
        let webText = web.isEmpty ? "-" : web.joined(separator: ",")
        let toolsText = tools.isEmpty ? "-" : tools.joined(separator: ",")
        return "net=\(netText) · edit=\(editText) · web=\(webText) · tools=\(toolsText)"
    }

    public static func sessionEnvLines(_ host: AirTTYCopilotHostProfile) -> [String] {
        var lines: [String] = []
        if !host.services.isEmpty { lines.append("services: " + clipItems(host.services)) }
        if !host.containers.isEmpty { lines.append("containers: " + clipItems(host.containers)) }
        if host.gitRepo != nil || host.gitBranch != nil || !host.gitBranches.isEmpty {
            let repo = host.gitRepo ?? ""
            let branch = host.gitBranch ?? ""
            let branches = clipItems(host.gitBranches, limit: maxBranches)
            let suffix = branches.isEmpty ? "" : " branches: \(branches)"
            lines.append("git: \(repo) branch=\(branch)\(suffix)".trimmingCharacters(in: .whitespaces))
        }
        if !host.k8sNamespaces.isEmpty { lines.append("k8s ns: " + clipItems(host.k8sNamespaces, limit: 8)) }
        if !host.k8sPods.isEmpty { lines.append("k8s pods: " + clipItems(host.k8sPods, limit: 12)) }
        if !host.aliases.isEmpty {
            let pairs = host.aliases.keys.sorted().prefix(maxEnvItems).compactMap { key -> String? in
                guard let val = host.aliases[key] else { return nil }
                return "\(key)=\(posixShellQuote(val))"
            }
            if !pairs.isEmpty { lines.append("aliases: " + pairs.joined(separator: " ")) }
        }
        if let cwdFiles = host.filesByDir[host.cwd], !cwdFiles.isEmpty {
            lines.append("files \(host.cwd): " + clipItems(cwdFiles))
        }
        return lines
    }

    public static func formatActions(_ actions: [AirTTYCopilotActionSchema]) -> [String] {
        actions.prefix(24).map { schema in
            let paramText = schema.params.map { "\($0.key):\($0.type)" }.joined(separator: ", ")
            let confirmTag = schema.confirm ? " confirm" : ""
            let desc = schema.descriptionText.trimmingCharacters(in: .whitespacesAndNewlines)
            return desc.isEmpty ? "\(schema.name)(\(paramText))\(confirmTag)" : "\(schema.name)(\(paramText))\(confirmTag) — \(desc)"
        }
    }

    public static func render(
        task: AirTTYCopilotTask,
        host: AirTTYCopilotHostProfile,
        text: String,
        memory: [String] = [],
        recent: [AirTTYCopilotRecentBlock] = [],
        meta: [String: String] = [:],
        actions: [AirTTYCopilotActionSchema] = [],
        snippet: AirTTYCopilotSnippet? = nil,
        extraDirs: [String]? = nil,
        candidates: [String]? = nil
    ) -> String {
        var out: [String] = [
            header, "[host] \(hostLine(host))", "[user] \(userLine(host))",
            "[caps] \(capsLine(host))", "[cwd] \(host.cwd)",
        ]
        for line in sessionEnvLines(host) { out.append("[env] \(line)") }
        for note in memory.prefix(8) {
            let clean = AirTTYCopilotSanitizer.sanitizeText(note).trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty { out.append("[memory] \(String(clean.prefix(200)))") }
        }
        for block in recent.prefix(maxRecentItems) {
            let cmd = AirTTYCopilotSanitizer.sanitizeText(block.command).trimmingCharacters(in: .whitespacesAndNewlines)
            let exitText = block.exitCode.map(String.init) ?? "?"
            out.append("[recent] $ \(String(cmd.prefix(160))) → \(exitText)")
            for line in AirTTYCopilotSanitizer.sanitizeLines(block.output, maxLines: maxRecentLines, maxChars: maxRecentChars) {
                out.append("[recent]   \(line)")
            }
        }

        out.append("[task] \(task.rawValue)")
        if !meta.isEmpty {
            let metaParts = meta.keys.sorted().compactMap { key -> String? in
                guard let val = meta[key], !val.isEmpty else { return nil }
                return "\(key)=\(val)"
            }
            if !metaParts.isEmpty { out.append("[meta] " + metaParts.joined(separator: " · ")) }
        }
        if task == .action && !actions.isEmpty {
            for line in formatActions(actions) { out.append("[actions] \(line)") }
        }

        var extraLines: [String] = []
        let dirs = extraDirs ?? extractRelevantDirs(host: host, text: text)
        for dir in dirs.prefix(maxExtraDirs) where dir != host.cwd {
            if let files = host.filesByDir[dir], !files.isEmpty {
                extraLines.append("files \(dir): " + clipItems(files))
            }
        }
        if task == .complete {
            let resolvedCandidates = candidates ?? computeCompleteCandidates(host: host, text: text, memory: memory, recent: recent)
            if !resolvedCandidates.isEmpty {
                extraLines.append("candidates: " + resolvedCandidates.prefix(maxCandidates).joined(separator: " | "))
            }
        }
        if let snippet, !snippet.lines.isEmpty {
            let cleanPath = AirTTYCopilotSanitizer.sanitizeText(snippet.path)
            extraLines.append("snippet \(cleanPath) (line \(snippet.line)):")
            for sline in snippet.lines.prefix(9) {
                extraLines.append("  " + String(AirTTYCopilotSanitizer.sanitizeText(sline).prefix(160)))
            }
        }
        for el in extraLines { out.append("[extra] \(el)") }

        var cleanInput = AirTTYCopilotSanitizer.sanitizeText(text)
        while cleanInput.last == "\n" { cleanInput.removeLast() }
        if task.usesMultilineInputBlock {
            out.append("[input]")
            if !cleanInput.isEmpty { out.append(cleanInput) }
        } else {
            out.append("[input] \(cleanInput)")
        }
        out.append("[output]")
        return out.joined(separator: "\n") + "\n"
    }

    public static func splitPrefixAndSuffix(_ prompt: String) -> (prefix: String, suffix: String) {
        let marker = "\n[task] "
        guard let range = prompt.range(of: marker) else { return (prompt, "") }
        let cut = prompt.index(after: range.lowerBound)
        return (String(prompt[..<cut]), String(prompt[cut...]))
    }
}
