import Foundation

public struct ImportedSSHHostEntry: Identifiable, Hashable, Sendable {
    public var id: String
    public var alias: String
    public var hostName: String
    public var port: Int
    public var username: String
    public var identityFile: String?
    public var identityFiles: [String]
    public var certificateFile: String?
    public var identityAgent: String?
    public var proxyJump: String?
    public var connectTimeout: Int?
    public var portForwards: [SSHPortForwardRule]
    public var usesWildcard: Bool
    public var sourceFilePath: String?

    public init(
        id: String? = nil,
        alias: String,
        hostName: String,
        port: Int = 22,
        username: String = "",
        identityFile: String? = nil,
        identityFiles: [String] = [],
        certificateFile: String? = nil,
        identityAgent: String? = nil,
        proxyJump: String? = nil,
        connectTimeout: Int? = nil,
        portForwards: [SSHPortForwardRule] = [],
        usesWildcard: Bool = false,
        sourceFilePath: String? = nil
    ) {
        self.id = id ?? alias
        self.alias = alias
        self.hostName = hostName
        self.port = port
        self.username = username
        let normalizedFiles = Self.deduplicatedNonEmpty(
            (identityFile.map { [$0] } ?? []) + identityFiles
        )
        self.identityFiles = normalizedFiles
        self.identityFile = normalizedFiles.first
        self.certificateFile = (certificateFile?.isEmpty == false) ? certificateFile : nil
        self.identityAgent = (identityAgent?.isEmpty == false) ? identityAgent : nil
        self.proxyJump = (proxyJump?.isEmpty == false) ? proxyJump : nil
        self.connectTimeout = connectTimeout
        self.portForwards = portForwards
        self.usesWildcard = usesWildcard
        self.sourceFilePath = sourceFilePath
    }

    public var expandedIdentityFile: String? {
        guard let identityFile, !identityFile.isEmpty else { return nil }
        return SSHConfigImporter.expandTilde(identityFile)
    }

    public var expandedIdentityFiles: [String] {
        identityFiles.map { SSHConfigImporter.expandTilde($0) }
    }

    static func deduplicatedNonEmpty(_ values: [String]) -> [String] {
        var seen: Set<String> = []
        var out: [String] = []
        for raw in values {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            out.append(trimmed)
        }
        return out
    }
}

public struct SSHConfigImportPlan: Equatable, Sendable {
    public var servers: [ServerDefinition]
    /// Newly synthesized `SSHJumpChannel`s (ordered outermost-to-innermost) required by `ProxyJump` directives.
    public var synthesizedJumpChannels: [SSHJumpChannel]

    public init(servers: [ServerDefinition], synthesizedJumpChannels: [SSHJumpChannel]) {
        self.servers = servers
        self.synthesizedJumpChannels = synthesizedJumpChannels
    }
}

public enum SSHConfigImporter {
    private static let maximumIncludeDepth = 16

    public static let onePasswordAgentSocketPath = "~/Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock"
    public static let secretiveAgentSocketPath = "~/Library/Containers/com.maxgoedjen.Secretive.SecretAgent/Data/socket.ssh"

    struct HostBlock {
        var patterns: [String]
        var hostName: String?
        var username: String?
        var port: Int?
        var identityFiles: [String] = []
        var certificateFile: String?
        var identityAgent: String?
        var proxyJump: String?
        var proxyJumpCleared = false
        var connectTimeout: Int?
        var portForwards: [SSHPortForwardRule] = []
        var isIgnoredMatchBlock = false
        var sourcePath: String?
    }

    public static func expandTilde(_ path: String, homeDirectory: String? = nil) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("~") else { return trimmed }
        let rawHome = homeDirectory ?? NSHomeDirectory()
        let home = rawHome.hasSuffix("/") && rawHome.count > 1 ? String(rawHome.dropLast()) : rawHome
        if trimmed == "~" { return home }
        if trimmed.hasPrefix("~/") { return home + String(trimmed.dropFirst()) }
        return trimmed
    }

    /// Parses an OpenSSH config file on disk, recursively following `Include` directives (including globs
    /// such as `config.d/*` and `~/.orbstack/ssh/config`) with cycle protection.
    public static func parseFile(
        at configURL: URL,
        homeDirectory: String? = nil
    ) -> [ImportedSSHHostEntry] {
        let canonicalRoot = configURL.standardizedFileURL.resolvingSymlinksInPath().path
        guard let rootContent = try? String(contentsOf: configURL, encoding: .utf8) else {
            return []
        }
        let sshBaseDir = configURL.deletingLastPathComponent()
        return parse(
            rootContent,
            sourceFilePath: canonicalRoot,
            sshDirectory: sshBaseDir,
            homeDirectory: homeDirectory
        )
    }

    public static func parse(
        _ content: String,
        sourceFilePath: String? = nil,
        sshDirectory: URL? = nil,
        homeDirectory: String? = nil,
        includeResolver: ((String, URL?, String?) -> [(path: String, content: String)])? = nil
    ) -> [ImportedSSHHostEntry] {
        var blocks: [HostBlock] = [HostBlock(patterns: ["*"], sourcePath: sourceFilePath)]
        var orderedAliases: [String] = []
        var seenAliases: Set<String> = []
        var visitedFiles: Set<String> = []
        if let sourceFilePath {
            visitedFiles.insert(sourceFilePath)
        }

        let effectiveSSHDir: URL? = sshDirectory ?? sourceFilePath.map { URL(fileURLWithPath: $0).deletingLastPathComponent() }
        let resolver = includeResolver ?? defaultIncludeResolver

        parseIntoBlocks(
            content: content,
            sourcePath: sourceFilePath,
            enclosingPatterns: ["*"],
            depth: 0,
            sshDirectory: effectiveSSHDir,
            homeDirectory: homeDirectory,
            resolver: resolver,
            visitedFiles: &visitedFiles,
            blocks: &blocks,
            orderedAliases: &orderedAliases,
            seenAliases: &seenAliases
        )

        return orderedAliases.map { resolveEntry(alias: $0, blocks: blocks, homeDirectory: homeDirectory) }
    }

    // MARK: - Recursive Parsing & Directive Resolution

    private static func parseIntoBlocks(
        content: String,
        sourcePath: String?,
        enclosingPatterns: [String],
        depth: Int,
        sshDirectory: URL?,
        homeDirectory: String?,
        resolver: (String, URL?, String?) -> [(path: String, content: String)],
        visitedFiles: inout Set<String>,
        blocks: inout [HostBlock],
        orderedAliases: inout [String],
        seenAliases: inout Set<String>
    ) {
        var currentIndex = blocks.count - 1
        if blocks[currentIndex].patterns != enclosingPatterns {
            blocks.append(HostBlock(patterns: enclosingPatterns, sourcePath: sourcePath))
            currentIndex = blocks.count - 1
        }

        for rawLine in content.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let stripped = stripComment(from: String(rawLine)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !stripped.isEmpty, let (keyword, rawValue) = splitDirective(stripped) else { continue }

            if keyword == "include" {
                guard depth < maximumIncludeDepth, !blocks[currentIndex].isIgnoredMatchBlock else { continue }
                let activePatterns = blocks[currentIndex].patterns
                for pattern in tokenizeHostPatterns(rawValue) {
                    let includedFiles = resolver(pattern, sshDirectory, homeDirectory)
                    for included in includedFiles {
                        guard visitedFiles.insert(included.path).inserted else { continue }
                        parseIntoBlocks(
                            content: included.content,
                            sourcePath: included.path,
                            enclosingPatterns: activePatterns,
                            depth: depth + 1,
                            sshDirectory: sshDirectory,
                            homeDirectory: homeDirectory,
                            resolver: resolver,
                            visitedFiles: &visitedFiles,
                            blocks: &blocks,
                            orderedAliases: &orderedAliases,
                            seenAliases: &seenAliases
                        )
                        visitedFiles.remove(included.path)
                    }
                }
                blocks.append(HostBlock(patterns: activePatterns, sourcePath: sourcePath))
                currentIndex = blocks.count - 1
            } else if keyword == "host" {
                let patterns = tokenizeHostPatterns(rawValue)
                guard !patterns.isEmpty else { continue }
                blocks.append(HostBlock(patterns: patterns, sourcePath: sourcePath))
                currentIndex = blocks.count - 1
                for p in patterns where !p.hasPrefix("!") && !isWildcard(p) && seenAliases.insert(p).inserted {
                    orderedAliases.append(p)
                }
            } else if keyword == "match" {
                blocks.append(HostBlock(patterns: [], isIgnoredMatchBlock: true, sourcePath: sourcePath))
                currentIndex = blocks.count - 1
            } else if !blocks[currentIndex].isIgnoredMatchBlock {
                applyDirective(keyword: keyword, rawValue: rawValue, to: &blocks[currentIndex])
            }
        }
    }

    private static func defaultIncludeResolver(
        pattern: String,
        sshDirectory: URL?,
        homeDirectory: String?
    ) -> [(path: String, content: String)] {
        let trimmed = unquote(pattern)
        guard !trimmed.isEmpty else { return [] }
        let expanded: String
        if trimmed.hasPrefix("~") || trimmed.hasPrefix("/") {
            expanded = expandTilde(trimmed, homeDirectory: homeDirectory)
        } else if let sshDirectory {
            expanded = sshDirectory.appendingPathComponent(trimmed).path
        } else {
            let defaultSSH = expandTilde("~/.ssh", homeDirectory: homeDirectory)
            expanded = URL(fileURLWithPath: defaultSSH).appendingPathComponent(trimmed).path
        }

        var results: [(path: String, content: String)] = []
        for path in expandGlobPaths(expanded) {
            let url = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue,
                  let text = try? String(contentsOf: url, encoding: .utf8) else {
                continue
            }
            results.append((path: url.path, content: text))
        }
        return results
    }

    private static func expandGlobPaths(_ pattern: String) -> [String] {
        guard pattern.contains("*") || pattern.contains("?") else { return [pattern] }
        let isAbsolute = pattern.hasPrefix("/")
        let segments = pattern.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        var currentURLs: [URL] = [URL(fileURLWithPath: isAbsolute ? "/" : FileManager.default.currentDirectoryPath)]
        let fm = FileManager.default

        for segment in segments {
            var nextURLs: [URL] = []
            if segment.contains("*") || segment.contains("?") {
                for dirURL in currentURLs {
                    guard let children = try? fm.contentsOfDirectory(atPath: dirURL.path) else { continue }
                    for child in children.sorted() {
                        if child.hasPrefix(".") && !segment.hasPrefix(".") { continue }
                        if wildcardMatches(pattern: segment, text: child) {
                            nextURLs.append(dirURL.appendingPathComponent(child))
                        }
                    }
                }
            } else {
                for dirURL in currentURLs {
                    let candidate = dirURL.appendingPathComponent(segment)
                    if fm.fileExists(atPath: candidate.path) { nextURLs.append(candidate) }
                }
            }
            currentURLs = nextURLs
            if currentURLs.isEmpty { break }
        }
        return currentURLs.map(\.path).sorted()
    }

    private static func applyDirective(keyword: String, rawValue: String, to block: inout HostBlock) {
        let value = unquote(rawValue)
        guard !value.isEmpty else { return }
        switch keyword {
        case "hostname": if block.hostName == nil { block.hostName = value }
        case "user": if block.username == nil { block.username = value }
        case "port": if let p = Int(value), (1...65535).contains(p), block.port == nil { block.port = p }
        case "identityfile": block.identityFiles.append(value)
        case "certificatefile": if block.certificateFile == nil { block.certificateFile = value }
        case "identityagent": if block.identityAgent == nil { block.identityAgent = value }
        case "proxyjump":
            if block.proxyJump == nil && !block.proxyJumpCleared {
                if value.caseInsensitiveCompare("none") == .orderedSame { block.proxyJumpCleared = true }
                else { block.proxyJump = value }
            }
        case "connecttimeout": if let t = Int(value), t > 0, block.connectTimeout == nil { block.connectTimeout = t }
        case "localforward": if let r = parseForwardRule(rawValue: rawValue, isRemote: false) { block.portForwards.append(r) }
        case "remoteforward": if let r = parseForwardRule(rawValue: rawValue, isRemote: true) { block.portForwards.append(r) }
        case "dynamicforward": if let r = parseDynamicForwardRule(rawValue: rawValue) { block.portForwards.append(r) }
        default: break
        }
    }

    private static func resolveEntry(alias: String, blocks: [HostBlock], homeDirectory: String?) -> ImportedSSHHostEntry {
        var exact: [HostBlock] = [], specific: [HostBlock] = [], global: [HostBlock] = []
        for block in blocks where !block.isIgnoredMatchBlock {
            switch matchKind(of: block.patterns, against: alias) {
            case .none: break
            case .exact: exact.append(block)
            case .specificWildcard: specific.append(block)
            case .globalStar: global.append(block)
            }
        }
        let orderedBlocks = exact + specific + global
        var hostName: String?, username: String?, port: Int?, proxyJump: String?, timeout: Int?
        var certificateFile: String?, identityAgent: String?, sourcePath: String?
        var identityFiles: [String] = []
        var portForwards: [SSHPortForwardRule] = []
        var proxyJumpResolved = false

        for block in orderedBlocks {
            if sourcePath == nil, let s = block.sourcePath { sourcePath = s }
            if hostName == nil, let v = block.hostName { hostName = v }
            if username == nil, let v = block.username { username = v }
            if port == nil, let v = block.port { port = v }
            identityFiles.append(contentsOf: block.identityFiles)
            if certificateFile == nil, let v = block.certificateFile { certificateFile = v }
            if identityAgent == nil, let v = block.identityAgent { identityAgent = v }
            if !proxyJumpResolved {
                if block.proxyJumpCleared { proxyJump = nil; proxyJumpResolved = true }
                else if let v = block.proxyJump { proxyJump = v; proxyJumpResolved = true }
            }
            if timeout == nil, let v = block.connectTimeout { timeout = v }
            portForwards.append(contentsOf: block.portForwards)
        }

        let resolvedHost = (hostName ?? alias).replacingOccurrences(of: "%h", with: alias)
        let resolvedPort = port ?? 22
        let resolvedUser = username ?? ""
        let expandTokens: (String) -> String = { raw in
            raw.replacingOccurrences(of: "%h", with: resolvedHost)
                .replacingOccurrences(of: "%p", with: String(resolvedPort))
                .replacingOccurrences(of: "%r", with: resolvedUser.isEmpty ? NSUserName() : resolvedUser)
                .replacingOccurrences(of: "%d", with: expandTilde("~", homeDirectory: homeDirectory))
        }
        let finalIdentityFiles = ImportedSSHHostEntry.deduplicatedNonEmpty(identityFiles.map(expandTokens))
        let finalCert = certificateFile.map(expandTokens)
        let finalAgent: String? = identityAgent.map { raw in
            (raw.caseInsensitiveCompare("none") == .orderedSame || raw == "SSH_AUTH_SOCK") ? raw : expandTokens(raw)
        }
        var deduplicatedForwards: [SSHPortForwardRule] = []
        var seenSummaries: Set<String> = []
        for rule in portForwards where seenSummaries.insert(rule.cliSummary).inserted {
            deduplicatedForwards.append(rule)
        }

        return ImportedSSHHostEntry(
            id: alias, alias: alias, hostName: resolvedHost, port: resolvedPort, username: resolvedUser,
            identityFile: finalIdentityFiles.first, identityFiles: finalIdentityFiles,
            certificateFile: finalCert, identityAgent: finalAgent, proxyJump: proxyJump,
            connectTimeout: timeout, portForwards: deduplicatedForwards,
            usesWildcard: isWildcard(alias), sourceFilePath: sourcePath
        )
    }

    // MARK: - Glob & Lexical Helpers

    private enum PatternMatchKind { case none, exact, specificWildcard, globalStar }

    private static func matchKind(of patterns: [String], against alias: String) -> PatternMatchKind {
        var matched: PatternMatchKind = .none
        for pattern in patterns {
            if pattern.hasPrefix("!") {
                let sub = String(pattern.dropFirst())
                if !sub.isEmpty && wildcardMatches(pattern: sub, text: alias) { return .none }
                continue
            }
            guard wildcardMatches(pattern: pattern, text: alias) else { continue }
            if !isWildcard(pattern) { matched = .exact }
            else if pattern != "*" && matched != .exact { matched = .specificWildcard }
            else if pattern == "*" && matched == .none { matched = .globalStar }
        }
        return matched
    }

    static func isWildcard(_ pattern: String) -> Bool { pattern.contains("*") || pattern.contains("?") }

    static func wildcardMatches(pattern: String, text: String) -> Bool {
        let p = Array(pattern), t = Array(text)
        var pi = 0, ti = 0, starIdx = -1, matchIdx = 0
        while ti < t.count {
            if pi < p.count && (p[pi] == "?" || p[pi] == t[ti]) { pi += 1; ti += 1 }
            else if pi < p.count && p[pi] == "*" { starIdx = pi; matchIdx = ti; pi += 1 }
            else if starIdx != -1 { pi = starIdx + 1; matchIdx += 1; ti = matchIdx }
            else { return false }
        }
        while pi < p.count && p[pi] == "*" { pi += 1 }
        return pi == p.count
    }

    private static func stripComment(from line: String) -> String {
        var inDouble = false, inSingle = false, prevWS = true
        for idx in line.indices {
            let ch = line[idx]
            if ch == "\"" && !inSingle { inDouble.toggle() }
            else if ch == "'" && !inDouble { inSingle.toggle() }
            else if ch == "#" && !inDouble && !inSingle && prevWS { return String(line[..<idx]) }
            prevWS = ch == " " || ch == "\t"
        }
        return line
    }

    private static func splitDirective(_ line: String) -> (String, String)? {
        guard let sep = line.firstIndex(where: { $0 == " " || $0 == "\t" || $0 == "=" }) else { return nil }
        let key = line[..<sep].lowercased()
        var idx = sep
        while idx < line.endIndex && (line[idx] == " " || line[idx] == "\t") { idx = line.index(after: idx) }
        if idx < line.endIndex && line[idx] == "=" {
            idx = line.index(after: idx)
            while idx < line.endIndex && (line[idx] == " " || line[idx] == "\t") { idx = line.index(after: idx) }
        }
        let value = line[idx...].trimmingCharacters(in: .whitespacesAndNewlines)
        return (!key.isEmpty && !value.isEmpty) ? (key, value) : nil
    }

    static func tokenizeHostPatterns(_ raw: String) -> [String] {
        var result: [String] = [], current = "", quote: Character?
        for ch in raw {
            if let q = quote { if ch == q { quote = nil } else { current.append(ch) } }
            else if ch == "\"" || ch == "'" { quote = ch }
            else if ch == " " || ch == "\t" { if !current.isEmpty { result.append(current); current.removeAll() } }
            else { current.append(ch) }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    static func unquote(_ raw: String) -> String {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.count >= 2,
              (s.hasPrefix("\"") && s.hasSuffix("\"")) || (s.hasPrefix("'") && s.hasSuffix("'")) else { return s }
        return String(s.dropFirst().dropLast())
    }
}
