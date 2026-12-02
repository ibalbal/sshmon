//
//  SemanticLinkHit.swift
//  SwiftTerm
//
//  Structured semantic classification for explicit (OSC 8) and implicit terminal links.
//

import Foundation

/// Structured classification of a terminal link hit (OSC 8 explicit hyperlink or implicit viewport match).
public enum SemanticLinkHit: Equatable, Sendable {
    /// Remote HTTP(S) web URL (non-loopback host).
    case web(URL)
    /// Loopback / local listener HTTP(S) URL (`localhost`, `127.x.x.x`, `0.0.0.0`, `::1`) with resolved TCP port.
    case localhost(URL, port: Int)
    /// Local or remote filesystem path with optional 1-based line and column coordinates.
    case file(path: String, line: Int?, column: Int?)

    /// Convenience URL representation (`http`/`https` URL for `.web`/`.localhost`, or `file://` URL for `.file`).
    public var url: URL? {
        switch self {
        case .web(let url), .localhost(let url, _):
            return url
        case .file(let path, _, _):
            return URL(fileURLWithPath: path)
        }
    }

    /// Human-readable representation suitable for status previews or copy actions.
    public var displayString: String {
        switch self {
        case .web(let url), .localhost(let url, _):
            return url.absoluteString
        case .file(let path, let line, let column):
            if let line, let column {
                return "\(path):\(line):\(column)"
            } else if let line {
                return "\(path):\(line)"
            }
            return path
        }
    }

    /// Classifies a raw OSC 8 URI or implicit viewport match into a structured `SemanticLinkHit`.
    /// - Parameters:
    ///   - rawLink: Raw matched text or OSC 8 URI.
    ///   - currentDirectory: Optional POSIX working directory (or `file://` directory URL) used to
    ///     lexically resolve relative file paths without touching the local host filesystem.
    public static func classify(_ rawLink: String, currentDirectory: String? = nil) -> SemanticLinkHit? {
        let trimmed = rawLink.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // 1. Explicit http:// or https:// URLs
        let lower = trimmed.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            guard let url = makeURLPreservingUTF8(trimmed),
                  let scheme = url.scheme?.lowercased(),
                  (scheme == "http" || scheme == "https"),
                  let host = url.host, !host.isEmpty else {
                return nil
            }
            if isLocalhostHost(host) {
                let defaultPort = (scheme == "https") ? 443 : 80
                let port = url.port ?? defaultPort
                guard (1...65535).contains(port) else { return nil }
                return .localhost(url, port: port)
            }
            return .web(url)
        }

        // 2. Bare loopback host:port[/path] (e.g. "localhost:3000/api", "127.0.0.1:8080", "[::1]:5173")
        if let bareLocal = parseBareLocalhostURL(trimmed) {
            return .localhost(bareLocal.url, port: bareLocal.port)
        }

        // 3. Explicit file:// URLs (e.g. "file://host/path/to/file.swift#L42" or "file:///abs/path.go:18:4")
        if lower.hasPrefix("file:") {
            return parseFileURL(trimmed, currentDirectory: currentDirectory)
        }

        // Reject other non-file URI schemes (mailto:, ssh:, git://, tel:, etc.) from file classification
        if hasNonFileURIScheme(trimmed) {
            return nil
        }

        // 4. POSIX / relative file paths with optional :line[:col], #Lline[Ccol], or (line[,col])
        return parseFilePath(trimmed, currentDirectory: currentDirectory)
    }

    // MARK: - Internal Parsers

    static func makeURLPreservingUTF8(_ string: String) -> URL? {
        if let direct = URL(string: string), direct.host != nil || direct.scheme?.lowercased() == "file" {
            return direct
        }
        // Encode raw UTF-8 scalars (common in UTF-8 OSC 8 hyperlinks) while preserving existing %XX escapes and URI delimiters.
        var encoded = ""
        encoded.reserveCapacity(string.utf8.count)
        let bytes = Array(string.utf8)
        var i = 0
        while i < bytes.count {
            let b = bytes[i]
            if b == 0x25, i + 2 < bytes.count, isHexDigit(bytes[i + 1]), isHexDigit(bytes[i + 2]) {
                encoded.append(Character(UnicodeScalar(b)))
                encoded.append(Character(UnicodeScalar(bytes[i + 1])))
                encoded.append(Character(UnicodeScalar(bytes[i + 2])))
                i += 3
                continue
            }
            if b >= 0x21 && b <= 0x7E && b != 0x22 && b != 0x3C && b != 0x3E && b != 0x5C && b != 0x5E && b != 0x60 {
                encoded.append(Character(UnicodeScalar(b)))
            } else {
                encoded.append(String(format: "%%%02X", b))
            }
            i += 1
        }
        return URL(string: encoded)
    }

    private static func isHexDigit(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x46) || (byte >= 0x61 && byte <= 0x66)
    }

    private static func isLocalhostHost(_ rawHost: String) -> Bool {
        let host = rawHost.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if host == "localhost" || host == "0.0.0.0" || host == "::1" || host == "0:0:0:0:0:0:0:1" {
            return true
        }
        if host.hasPrefix("127.") {
            let octets = host.split(separator: ".", omittingEmptySubsequences: false)
            if octets.count == 4 && octets.allSatisfy({ part in
                guard let v = Int(part) else { return false }
                return (0...255).contains(v)
            }) {
                return true
            }
        }
        return false
    }

    private static func parseBareLocalhostURL(_ text: String) -> (url: URL, port: Int)? {
        let hostEnd: String.Index
        if text.hasPrefix("[::1]:") {
            hostEnd = text.index(text.startIndex, offsetBy: 5)
        } else if let colon = text.firstIndex(of: ":") {
            let candidateHost = String(text[..<colon])
            guard isLocalhostHost(candidateHost) else { return nil }
            hostEnd = colon
        } else {
            return nil
        }

        let afterColon = text.index(after: hostEnd)
        guard afterColon < text.endIndex else { return nil }
        var portEnd = afterColon
        while portEnd < text.endIndex, text[portEnd].isWholeNumber, text[portEnd].isASCII {
            portEnd = text.index(after: portEnd)
        }
        guard portEnd > afterColon,
              let port = Int(text[afterColon..<portEnd]),
              (1...65535).contains(port) else {
            return nil
        }
        if portEnd < text.endIndex {
            let nextChar = text[portEnd]
            guard nextChar == "/" || nextChar == "?" || nextChar == "#" else {
                return nil
            }
        }

        guard let url = makeURLPreservingUTF8("http://\(text)") else { return nil }
        return (url, port)
    }

    private static func parseFileURL(_ raw: String, currentDirectory: String?) -> SemanticLinkHit? {
        var working = raw
        var fragmentLine: Int?
        var fragmentCol: Int?

        if let hashIdx = working.firstIndex(of: "#") {
            let fragment = String(working[working.index(after: hashIdx)...])
            working = String(working[..<hashIdx])
            let parsedFrag = parseFragmentLineColumn(fragment)
            fragmentLine = parsedFrag.line
            fragmentCol = parsedFrag.column
        }

        guard let url = makeURLPreservingUTF8(working),
              url.scheme?.lowercased() == "file" else {
            return nil
        }

        var decodedPath = url.path.removingPercentEncoding ?? url.path
        guard !decodedPath.isEmpty else { return nil }

        let extracted = splitTrailingLineColumn(from: decodedPath)
        decodedPath = extracted.path
        let line = extracted.line ?? fragmentLine
        let column = extracted.column ?? fragmentCol
        let resolved = resolvePOSIXPath(decodedPath, currentDirectory: currentDirectory)
        guard !resolved.isEmpty else { return nil }
        return .file(path: resolved, line: line, column: column)
    }

    private static func parseFilePath(_ raw: String, currentDirectory: String?) -> SemanticLinkHit? {
        var working = raw
        // Strip trailing grep/compiler colon if preceded by digits (e.g. "/abs/path.go:142:")
        if working.hasSuffix(":") {
            working.removeLast()
        }

        var fragmentLine: Int?
        var fragmentCol: Int?
        if let hashIdx = working.lastIndex(of: "#") {
            let fragment = String(working[working.index(after: hashIdx)...])
            let parsed = parseFragmentLineColumn(fragment)
            if parsed.line != nil {
                fragmentLine = parsed.line
                fragmentCol = parsed.column
                working = String(working[..<hashIdx])
            }
        }

        let extracted = splitTrailingLineColumn(from: working)
        let candidatePath = extracted.path.trimmingCharacters(in: .whitespaces)
        guard isLikelyFilesystemPath(candidatePath) else { return nil }

        let resolved = resolvePOSIXPath(candidatePath, currentDirectory: currentDirectory)
        let line = extracted.line ?? fragmentLine
        let column = extracted.column ?? fragmentCol
        return .file(path: resolved, line: line, column: column)
    }

    private static func parseFragmentLineColumn(_ fragment: String) -> (line: Int?, column: Int?) {
        // Matches: L142, L142C8, L142-L150, 142
        var body = fragment
        if body.hasPrefix("L") || body.hasPrefix("l") {
            body.removeFirst()
        }
        if let dash = body.firstIndex(of: "-") {
            body = String(body[..<dash])
        }
        if let cIdx = body.firstIndex(where: { $0 == "C" || $0 == "c" || $0 == ":" }) {
            let linePart = body[..<cIdx]
            let colPart = body[body.index(after: cIdx)...]
            if let line = positiveInt(linePart) {
                return (line, positiveInt(colPart))
            }
            return (nil, nil)
        }
        return (positiveInt(body[...]), nil)
    }

    private static func splitTrailingLineColumn(from input: String) -> (path: String, line: Int?, column: Int?) {
        // 1. Parenthesized suffix: path/file.ts(42,10) or path/file.ts(42)
        if input.hasSuffix(")"), let openParen = input.lastIndex(of: "("), openParen > input.startIndex {
            let inside = input[input.index(after: openParen)..<input.index(before: input.endIndex)]
            let parts = inside.split(separator: ",", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count == 1, let line = positiveInt(parts[0][...]) {
                return (String(input[..<openParen]), line, nil)
            }
            if parts.count == 2, let line = positiveInt(parts[0][...]), let col = positiveInt(parts[1][...]) {
                return (String(input[..<openParen]), line, col)
            }
        }

        // 2. Colon suffix: path/file.go:142:8 or path/file.go:142
        if let lastColon = input.lastIndex(of: ":"), lastColon > input.startIndex {
            let tail1 = input[input.index(after: lastColon)...]
            if let num1 = positiveInt(tail1) {
                let prefix1 = input[..<lastColon]
                if let prevColon = prefix1.lastIndex(of: ":"), prevColon > prefix1.startIndex {
                    let tail0 = prefix1[prefix1.index(after: prevColon)...]
                    if let num0 = positiveInt(tail0) {
                        return (String(prefix1[..<prevColon]), num0, num1)
                    }
                }
                return (String(prefix1), num1, nil)
            }
        }

        return (input, nil, nil)
    }

    private static func positiveInt(_ slice: Substring) -> Int? {
        guard !slice.isEmpty, slice.allSatisfy({ $0.isASCII && $0.isWholeNumber }),
              let val = Int(slice), val > 0 else {
            return nil
        }
        return val
    }

    private static func hasNonFileURIScheme(_ text: String) -> Bool {
        guard let colon = text.firstIndex(of: ":") else { return false }
        let scheme = text[..<colon]
        guard let first = scheme.first, first.isASCII && first.isLetter else { return false }
        let validScheme = scheme.allSatisfy { ch in
            ch.isASCII && (ch.isLetter || ch.isNumber || ch == "+" || ch == "-" || ch == ".")
        }
        guard validScheme else { return false }
        let rest = text[text.index(after: colon)...]
        if rest.hasPrefix("//") {
            return true
        }
        let knownOpaqueSchemes: Set<String> = ["mailto", "tel", "magnet", "ssh", "news", "urn", "javascript", "data"]
        return knownOpaqueSchemes.contains(scheme.lowercased())
    }

    private static func isLikelyFilesystemPath(_ path: String) -> Bool {
        guard !path.isEmpty else { return false }
        if path.hasPrefix("/") && !path.hasPrefix("//") {
            return path.count > 1
        }
        if path.hasPrefix("./") || path.hasPrefix("../") || path.hasPrefix("~/") {
            return path.count > 2
        }
        // Bare relative path like "src/main.rs" or "App/macOS/Foo.swift"
        guard path.contains("/"),
              let first = path.first,
              (first.isLetter || first.isNumber || first == "." || first == "_") else {
            return false
        }
        return !path.hasPrefix("//")
    }

    static func resolvePOSIXPath(_ rawPath: String, currentDirectory: String?) -> String {
        guard let rawCwd = currentDirectory?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawCwd.isEmpty else {
            if rawPath.hasPrefix("/") {
                return normalizePOSIXAbsolutePath(rawPath)
            }
            return rawPath
        }

        let cwdPath = extractDirectoryPath(from: rawCwd)
        guard !cwdPath.isEmpty else { return rawPath }

        if rawPath.hasPrefix("/") {
            return normalizePOSIXAbsolutePath(rawPath)
        }
        if rawPath.hasPrefix("~/") {
            return rawPath
        }
        if cwdPath.hasPrefix("/") {
            return normalizePOSIXAbsolutePath(cwdPath + "/" + rawPath)
        }
        return cwdPath.hasSuffix("/") ? (cwdPath + rawPath) : (cwdPath + "/" + rawPath)
    }

    private static func extractDirectoryPath(from cwd: String) -> String {
        if cwd.lowercased().hasPrefix("file:"),
           let url = makeURLPreservingUTF8(cwd) {
            return url.path.removingPercentEncoding ?? url.path
        }
        return cwd
    }

    private static func normalizePOSIXAbsolutePath(_ path: String) -> String {
        var stack: [Substring] = []
        for segment in path.split(separator: "/", omittingEmptySubsequences: true) {
            if segment == "." {
                continue
            } else if segment == ".." {
                if !stack.isEmpty {
                    stack.removeLast()
                }
            } else {
                stack.append(segment)
            }
        }
        return "/" + stack.joined(separator: "/")
    }
}
