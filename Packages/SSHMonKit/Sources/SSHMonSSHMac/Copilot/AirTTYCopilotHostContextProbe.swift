#if os(macOS)
import Foundation
import SSHMonCore

/// Non-intrusive, zero-subprocess host context builder for `This Mac` (`LocalPTYSession`)
/// and remote `SSHTerminalSession` panes (`<|airtty:v1|>` Zone-1 `[host]`, `[user]`, `[caps]`, `[cwd]`, `[env]`).
public enum AirTTYCopilotHostContextProbe {
    private struct LocalBaseFacts: Sendable {
        let osVersion: String
        let arch: String
        let shellName: String
        let shellVersion: String
        let packageManager: String
        let user: String
        let bins: Set<String>
    }

    private static let universalRemotePosixBins: Set<String> = [
        "ls", "cat", "grep", "egrep", "fgrep", "find", "awk", "sed", "sort", "uniq", "head",
        "tail", "wc", "xargs", "cut", "tr", "tee", "diff", "du", "df", "ps", "top", "kill",
        "chmod", "chown", "cp", "mv", "rm", "mkdir", "rmdir", "touch", "ln", "stat", "file",
        "tar", "gzip", "gunzip", "date", "id", "whoami", "uname", "hostname", "uptime",
        "echo", "printf", "sleep", "which", "env", "basename", "dirname", "less", "more",
    ]

    private static let cachedLocalBase: LocalBaseFacts = {
        let ver = ProcessInfo.processInfo.operatingSystemVersion
        let osVer = "\(ver.majorVersion).\(ver.minorVersion)"
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif

        let shellPath = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let shellName = URL(fileURLWithPath: shellPath).lastPathComponent
        let shellVersion = (shellName == "zsh") ? "5.9" : "5.2"

        let fm = FileManager.default
        let searchDirs = [
            "/opt/homebrew/bin", "/opt/homebrew/sbin",
            "/usr/local/bin", "/usr/local/sbin",
            "/usr/bin", "/bin", "/usr/sbin", "/sbin",
        ]
        let knownNames = Set(
            AirTTYCopilotPacket.netTools
            + AirTTYCopilotPacket.editTools
            + AirTTYCopilotPacket.webTools
            + AirTTYCopilotPacket.coreTools
            + ["sudo"]
        ).union(AirTTYCopilotPacket.commonPosixBins)

        var discovered = Set<String>()
        for dir in searchDirs {
            for tool in knownNames where !discovered.contains(tool) {
                if fm.isExecutableFile(atPath: "\(dir)/\(tool)") {
                    discovered.insert(tool)
                }
            }
        }
        let pkg = discovered.contains("brew") ? "brew" : "-"
        let user = NSUserName()
        return LocalBaseFacts(
            osVersion: osVer,
            arch: arch,
            shellName: shellName.isEmpty ? "zsh" : shellName,
            shellVersion: shellVersion,
            packageManager: pkg,
            user: user.isEmpty ? "user" : user,
            bins: discovered
        )
    }()

    public static func buildLocalMacProfile(
        workingDirectory: String,
        history: [String] = []
    ) -> AirTTYCopilotHostProfile {
        let base = cachedLocalBase
        let resolvedCwd = normalizeLocalDirectory(workingDirectory)
        let cwdFiles = listLocalDirectoryEntries(at: resolvedCwd, limit: 32)
        var filesMap: [String: [String]] = [:]
        if !cwdFiles.isEmpty {
            filesMap[resolvedCwd] = cwdFiles
        }
        let gitInfo = inspectLocalGitMetadata(startingAt: resolvedCwd)
        return AirTTYCopilotHostProfile(
            osName: "macos",
            osVersion: base.osVersion,
            arch: base.arch,
            shellName: base.shellName,
            shellVersion: base.shellVersion,
            packageManager: base.packageManager,
            initSystem: "launchd",
            userland: .bsd,
            user: base.user,
            hasSudo: true,
            bins: base.bins,
            cwd: resolvedCwd,
            gitRepo: gitInfo?.repoName,
            gitBranch: gitInfo?.branch,
            gitBranches: gitInfo?.branches ?? [],
            filesByDir: filesMap,
            history: history
        )
    }

    public static func buildRemoteProfile(
        username: String,
        hostInfo: LinuxHostInfo?,
        workingDirectory: String,
        knownFilesByDir: [String: [String]] = [:],
        services: [String] = [],
        containers: [String] = [],
        history: [String] = []
    ) -> AirTTYCopilotHostProfile {
        let parsed = classifyRemoteOperatingSystem(hostInfo)
        let cleanUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveUser = cleanUser.isEmpty ? "root" : cleanUser
        let cleanCwd = workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveCwd = cleanCwd.isEmpty ? "~" : cleanCwd
        return AirTTYCopilotHostProfile(
            osName: parsed.osName,
            osVersion: parsed.osVersion,
            arch: parsed.arch,
            shellName: parsed.shellName,
            shellVersion: parsed.shellVersion,
            packageManager: parsed.packageManager,
            initSystem: parsed.initSystem,
            userland: parsed.userland,
            user: effectiveUser,
            hasSudo: true,
            bins: parsed.defaultBins,
            cwd: effectiveCwd,
            services: services,
            containers: containers,
            filesByDir: knownFilesByDir,
            history: history
        )
    }

    // MARK: - Helpers

    private static func normalizeLocalDirectory(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "~" {
            return (NSHomeDirectory() as NSString).standardizingPath
        }
        return (trimmed as NSString).expandingTildeInPath
    }

    private static func listLocalDirectoryEntries(at path: String, limit: Int) -> [String] {
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: path) else { return [] }
        return Array(
            items
                .filter { $0 != ".DS_Store" }
                .sorted()
                .prefix(limit)
        )
    }

    private static func inspectLocalGitMetadata(
        startingAt directory: String
    ) -> (repoName: String, branch: String, branches: [String])? {
        let fm = FileManager.default
        var current = URL(fileURLWithPath: directory, isDirectory: true).standardizedFileURL
        for _ in 0..<6 {
            let dotGit = current.appendingPathComponent(".git")
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: dotGit.path, isDirectory: &isDir) {
                let gitDir: URL
                if isDir.boolValue {
                    gitDir = dotGit
                } else if let pointer = try? String(contentsOf: dotGit, encoding: .utf8),
                          let prefixRange = pointer.range(of: "gitdir:") {
                    let target = pointer[prefixRange.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                    gitDir = URL(fileURLWithPath: target, relativeTo: current).standardizedFileURL
                } else {
                    return nil
                }
                let headURL = gitDir.appendingPathComponent("HEAD")
                guard let headRaw = (try? String(contentsOf: headURL, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) else {
                    return nil
                }
                let branch: String
                if headRaw.hasPrefix("ref: refs/heads/") {
                    branch = String(headRaw.dropFirst("ref: refs/heads/".count))
                } else {
                    branch = String(headRaw.prefix(8))
                }
                let headsDir = gitDir.appendingPathComponent("refs/heads", isDirectory: true)
                var branches = (try? fm.contentsOfDirectory(atPath: headsDir.path))?.sorted() ?? []
                if !branch.isEmpty && !branches.contains(branch) {
                    branches.insert(branch, at: 0)
                }
                return (current.lastPathComponent, branch, Array(branches.prefix(AirTTYCopilotPacket.maxBranches)))
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            current = parent
        }
        return nil
    }

    private struct ClassifiedOS {
        let osName: String
        let osVersion: String
        let arch: String
        let shellName: String
        let shellVersion: String
        let packageManager: String
        let initSystem: String
        let userland: AirTTYCopilotUserland
        let defaultBins: Set<String>
    }

    private static func classifyRemoteOperatingSystem(_ info: LinuxHostInfo?) -> ClassifiedOS {
        let rawOS = (info?.operatingSystem ?? "").lowercased()
        let rawKernel = (info?.kernel ?? "").lowercased()
        let arch = (rawKernel.contains("aarch64") || rawKernel.contains("arm64")) ? "arm64" : "x86_64"

        if rawOS.contains("macos") || rawOS.contains("darwin") || rawKernel.contains("darwin") {
            let macSpecific: Set<String> = [
                "lsof", "netstat", "vim", "vi", "nano", "git", "curl", "shasum",
                "brew", "launchctl", "ssh", "scp", "rsync", "openssl", "python3",
                "pbcopy", "pbpaste", "open", "sw_vers", "diskutil", "defaults",
            ]
            return ClassifiedOS(
                osName: "macos", osVersion: extractVersion(from: rawOS, fallback: "15.0"), arch: arch,
                shellName: "zsh", shellVersion: "5.9", packageManager: "brew", initSystem: "launchd",
                userland: .bsd,
                defaultBins: universalRemotePosixBins.union(macSpecific)
            )
        }
        if rawOS.contains("alpine") {
            let alpineSpecific: Set<String> = ["netstat", "ip", "vi", "apk", "rc-service", "sha256sum", "curl", "wget"]
            return ClassifiedOS(
                osName: "alpine", osVersion: extractVersion(from: rawOS, fallback: "3.20"), arch: arch,
                shellName: "ash", shellVersion: "1.36", packageManager: "apk", initSystem: "openrc",
                userland: .busybox,
                defaultBins: universalRemotePosixBins.union(alpineSpecific)
            )
        }
        if rawOS.contains("rocky") || rawOS.contains("alma") || rawOS.contains("centos") || rawOS.contains("rhel") || rawOS.contains("fedora") {
            let name = rawOS.contains("fedora") ? "fedora" : (rawOS.contains("alma") ? "almalinux" : "rocky")
            let rhelSpecific: Set<String> = [
                "ss", "ip", "vim", "vi", "dnf", "systemctl", "journalctl", "firewall-cmd",
                "git", "python3", "curl", "sha256sum", "realpath", "ssh", "scp", "openssl",
            ]
            return ClassifiedOS(
                osName: name, osVersion: extractVersion(from: rawOS, fallback: "9.3"), arch: arch,
                shellName: "bash", shellVersion: "5.1", packageManager: "dnf", initSystem: "systemd",
                userland: .gnu,
                defaultBins: universalRemotePosixBins.union(rhelSpecific)
            )
        }
        let debName = rawOS.contains("debian") ? "debian" : "ubuntu"
        let debVer = extractVersion(from: rawOS, fallback: debName == "debian" ? "12" : "24.04")
        let debSpecific: Set<String> = [
            "ss", "lsof", "ip", "vim", "vi", "nano", "apt", "apt-get", "systemctl", "journalctl",
            "ufw", "git", "python3", "curl", "wget", "sha256sum", "realpath", "ssh", "scp", "rsync", "openssl",
        ]
        return ClassifiedOS(
            osName: debName, osVersion: debVer, arch: arch,
            shellName: "bash", shellVersion: "5.2", packageManager: "apt", initSystem: "systemd",
            userland: .gnu,
            defaultBins: universalRemotePosixBins.union(debSpecific)
        )
    }

    private static func extractVersion(from text: String, fallback: String) -> String {
        guard let rx = try? NSRegularExpression(pattern: #"\b(\d+(?:\.\d+)?)\b"#) else { return fallback }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        if let m = rx.firstMatch(in: text, range: range), let r = Range(m.range(at: 1), in: text) {
            return String(text[r])
        }
        return fallback
    }
}
#endif
