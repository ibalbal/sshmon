import Foundation

public struct ImportedSSHHostEntry: Identifiable, Hashable, Sendable {
    public var id: String
    public var alias: String
    public var hostName: String
    public var port: Int
    public var username: String
    public var identityFile: String?
    public var proxyJump: String?
    public var connectTimeout: Int?
    public var usesWildcard: Bool

    public init(
        id: String? = nil,
        alias: String,
        hostName: String,
        port: Int = 22,
        username: String = "",
        identityFile: String? = nil,
        proxyJump: String? = nil,
        connectTimeout: Int? = nil,
        usesWildcard: Bool = false
    ) {
        self.id = id ?? alias
        self.alias = alias
        self.hostName = hostName
        self.port = port
        self.username = username
        self.identityFile = identityFile
        self.proxyJump = proxyJump
        self.connectTimeout = connectTimeout
        self.usesWildcard = usesWildcard
    }

    public var expandedIdentityFile: String? {
        guard let identityFile, !identityFile.isEmpty else { return nil }
        return SSHConfigImporter.expandTilde(identityFile)
    }
}

public enum SSHConfigImporter {
    private struct HostBlock {
        var patterns: [String]
        var hostName: String?
        var username: String?
        var port: Int?
        var identityFile: String?
        var proxyJump: String?
        var proxyJumpCleared = false
        var connectTimeout: Int?
        var isIgnoredMatchBlock = false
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

    public static func parse(_ content: String) -> [ImportedSSHHostEntry] {
        var blocks: [HostBlock] = [HostBlock(patterns: ["*"])]
        var current = 0
        var orderedAliases: [String] = []
        var seenAliases: Set<String> = []

        for rawLine in content.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let stripped = stripComment(from: String(rawLine)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !stripped.isEmpty, let (keyword, rawValue) = splitDirective(stripped) else { continue }
            if keyword == "host" {
                let patterns = tokenizeHostPatterns(rawValue)
                guard !patterns.isEmpty else { continue }
                blocks.append(HostBlock(patterns: patterns))
                current = blocks.count - 1
                for p in patterns where !p.hasPrefix("!") && !isWildcard(p) && seenAliases.insert(p).inserted {
                    orderedAliases.append(p)
                }
            } else if keyword == "match" {
                blocks.append(HostBlock(patterns: [], isIgnoredMatchBlock: true))
                current = blocks.count - 1
            } else if !blocks[current].isIgnoredMatchBlock {
                applyDirective(keyword: keyword, value: unquote(rawValue), to: &blocks[current])
            }
        }
        return orderedAliases.map { resolveEntry(alias: $0, blocks: blocks) }
    }

    public static func makeServerDefinition(from entry: ImportedSSHHostEntry) -> ServerDefinition {
        let trimmedHost = entry.hostName.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedKey = entry.identityFile?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hasKey = !trimmedKey.isEmpty
        return ServerDefinition(
            name: entry.alias,
            host: trimmedHost.isEmpty ? entry.alias : trimmedHost,
            port: (1...65535).contains(entry.port) ? entry.port : 22,
            username: entry.username.trimmingCharacters(in: .whitespacesAndNewlines),
            authentication: hasKey ? .privateKey : .password,
            privateKeyPath: hasKey ? trimmedKey : "",
            usesSSHConfig: false,
            connectionTimeoutSeconds: entry.connectTimeout.map { min(300, max(5, $0)) } ?? 30,
            sshEngineMode: .native
        )
    }

    private static func applyDirective(keyword: String, value: String, to block: inout HostBlock) {
        guard !value.isEmpty else { return }
        switch keyword {
        case "hostname": if block.hostName == nil { block.hostName = value }
        case "user": if block.username == nil { block.username = value }
        case "port": if let p = Int(value), (1...65535).contains(p), block.port == nil { block.port = p }
        case "identityfile": if block.identityFile == nil { block.identityFile = value }
        case "proxyjump":
            if block.proxyJump == nil && !block.proxyJumpCleared {
                if value.caseInsensitiveCompare("none") == .orderedSame { block.proxyJumpCleared = true }
                else { block.proxyJump = value }
            }
        case "connecttimeout": if let t = Int(value), t > 0, block.connectTimeout == nil { block.connectTimeout = t }
        default: break
        }
    }

    private static func resolveEntry(alias: String, blocks: [HostBlock]) -> ImportedSSHHostEntry {
        var exact: [HostBlock] = [], specific: [HostBlock] = [], global: [HostBlock] = []
        for block in blocks where !block.isIgnoredMatchBlock {
            switch matchKind(of: block.patterns, against: alias) {
            case .none: break
            case .exact: exact.append(block)
            case .specificWildcard: specific.append(block)
            case .globalStar: global.append(block)
            }
        }
        var hostName: String?, username: String?, port: Int?, identityFile: String?, proxyJump: String?, timeout: Int?
        var proxyJumpResolved = false
        for block in (exact + specific + global) {
            if hostName == nil, let v = block.hostName { hostName = v }
            if username == nil, let v = block.username { username = v }
            if port == nil, let v = block.port { port = v }
            if identityFile == nil, let v = block.identityFile { identityFile = v }
            if !proxyJumpResolved {
                if block.proxyJumpCleared { proxyJump = nil; proxyJumpResolved = true }
                else if let v = block.proxyJump { proxyJump = v; proxyJumpResolved = true }
            }
            if timeout == nil, let v = block.connectTimeout { timeout = v }
        }
        return ImportedSSHHostEntry(
            id: alias,
            alias: alias,
            hostName: (hostName ?? alias).replacingOccurrences(of: "%h", with: alias),
            port: port ?? 22,
            username: username ?? "",
            identityFile: identityFile,
            proxyJump: proxyJump,
            connectTimeout: timeout,
            usesWildcard: isWildcard(alias)
        )
    }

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

    private static func isWildcard(_ pattern: String) -> Bool {
        pattern.contains("*") || pattern.contains("?")
    }

    private static func wildcardMatches(pattern: String, text: String) -> Bool {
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

    private static func tokenizeHostPatterns(_ raw: String) -> [String] {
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

    private static func unquote(_ raw: String) -> String {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.count >= 2,
              (s.hasPrefix("\"") && s.hasSuffix("\"")) || (s.hasPrefix("'") && s.hasSuffix("'")) else { return s }
        return String(s.dropFirst().dropLast())
    }
}
