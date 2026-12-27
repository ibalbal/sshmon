import Foundation

// MARK: - User ID, Username & Coordination Server URL Normalization (`ACC-00-interface.md §1.1, §1.5`)

/// Reports whether `id` is a valid non-empty opaque immutable user identifier (1...128 UTF-8 bytes, no whitespace/control).
public func isValidImmutableUserID(_ id: String) -> Bool {
    let byteCount = id.utf8.count
    guard byteCount > 0, byteCount <= 128 else { return false }
    for scalar in id.unicodeScalars {
        if scalar.properties.isWhitespace || scalar.properties.generalCategory == .control {
            return false
        }
    }
    return true
}

/// Canonicalizes a login username matching Go `proto.NormalizeUsername` (`strings.ToLower(strings.TrimSpace(raw))`) (`§1.5`).
public func normalizeUsername(_ raw: String) -> String {
    goToLower(ACCGoString.trimSpace(raw))
}

/// Replicates Go `strings.ToLower` (per-rune `unicode.ToLower` without context-sensitive SpecialCasing).
/// Maps `U+0130` (`İ`) to ASCII `i` (`U+0069`) and Greek `U+03A3` (`Σ`) unconditionally to `σ` (`U+03C3`).
private func goToLower(_ raw: String) -> String {
    var out = String()
    out.reserveCapacity(raw.utf8.count)
    for scalar in raw.unicodeScalars {
        if scalar.value == 0x0130 {
            out.unicodeScalars.append(Unicode.Scalar(0x0069))
        } else {
            let mapped = scalar.properties.lowercaseMapping
            if mapped.unicodeScalars.count == 1, let single = mapped.unicodeScalars.first {
                out.unicodeScalars.append(single)
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
    }
    return out
}

/// Canonicalizes a coordination server locator URL matching Go `proto.NormalizeServerURL` 1:1 (`§1.1`).
/// Operates on raw UTF-8 structural byte delimiters (`://`, `/`, `?`, `#`, `@`, `:`, `[`, `]`) so
/// grapheme clustering (e.g. `a/\u{0301}b`) never merges a slash with a combining accent, normalizes
/// path segments as raw bytes, and applies Go `net/url.parseHost` + `strings.ToLower` (`U+FFFD` replacement
/// on invalid non-UTF-8 percent-encoded host bytes).
public func normalizeServerURL(_ raw: String) throws -> String {
    let trimmed = ACCGoString.trimSpace(raw)
    guard !trimmed.isEmpty else {
        throw ACCContractError.invalidServerURL("serverUrl is required")
    }
    for scalar in trimmed.unicodeScalars {
        if scalar.properties.isWhitespace || scalar.properties.generalCategory == .control {
            throw ACCContractError.invalidServerURL("contains invalid whitespace or control characters")
        }
    }
    let trimmedBytes = Array(trimmed.utf8)
    guard let schemeSep = findSubsequence([0x3A, 0x2F, 0x2F], in: trimmedBytes[...]) else {
        throw ACCContractError.invalidServerURL("must use scheme://authority form")
    }
    let scheme = goToLower(String(decoding: trimmedBytes[..<schemeSep], as: UTF8.self))
    guard scheme == "http" || scheme == "https" else {
        throw ACCContractError.invalidServerURL("scheme must be http or https")
    }
    let afterScheme = trimmedBytes[(schemeSep + 3)...]
    if afterScheme.contains(0x3F) || afterScheme.contains(0x23) { // '?' or '#'
        throw ACCContractError.invalidServerURL("must not include userinfo, query, or fragment")
    }
    let authorityBytes: ArraySlice<UInt8>
    let rawPathBytes: ArraySlice<UInt8>
    if let slashIdx = afterScheme.firstIndex(of: 0x2F) { // '/'
        authorityBytes = afterScheme[..<slashIdx]
        rawPathBytes = afterScheme[slashIdx...]
    } else {
        authorityBytes = afterScheme
        rawPathBytes = []
    }
    guard !authorityBytes.isEmpty, !authorityBytes.contains(0x40) else { // '@'
        throw ACCContractError.invalidServerURL("must include host without userinfo")
    }
    let hostPort = try normalizeAuthority(authorityBytes, scheme: scheme)
    let normalizedPath = try normalizeServerURLPath(rawPathBytes)
    return "\(scheme)://\(hostPort)\(normalizedPath)"
}

private func normalizeAuthority(_ authorityBytes: ArraySlice<UInt8>, scheme: String) throws -> String {
    let parsedHostBytes = try goParseHost(authorityBytes)
    guard !parsedHostBytes.isEmpty, parsedHostBytes.last != 0x3A else { // ':'
        throw ACCContractError.invalidServerURL("serverUrl host is required")
    }

    // Replicates Go `url.splitHostPort` (`Hostname()` / `Port()`) on raw unescaped bytes.
    var rawHostBytes = parsedHostBytes[...]
    var portBytes: ArraySlice<UInt8> = []
    if let colon = rawHostBytes.lastIndex(of: 0x3A) {
        let colonPort = rawHostBytes[colon...]
        if isValidOptionalURLPort(colonPort) {
            portBytes = rawHostBytes[(colon + 1)...]
            rawHostBytes = rawHostBytes[..<colon]
        }
    }
    if rawHostBytes.first == 0x5B, rawHostBytes.last == 0x5D { // '[...]'
        rawHostBytes = rawHostBytes.dropFirst().dropLast()
    }
    // Go `strings.ToLower` decodes invalid UTF-8 byte sequences into U+FFFD, matching `String(decoding:as: UTF8.self)`.
    let host = goToLower(String(decoding: rawHostBytes, as: UTF8.self))
    guard !host.isEmpty else {
        throw ACCContractError.invalidServerURL("serverUrl host is required")
    }

    var normalizedPort = ""
    if !portBytes.isEmpty {
        guard let portNum = ACCNetworkValidation.parseGoUint16Port(portBytes) else {
            throw ACCContractError.invalidServerURL("invalid port")
        }
        if !((scheme == "http" && portNum == 80) || (scheme == "https" && portNum == 443)) {
            normalizedPort = String(portNum)
        }
    }

    if host.contains(":") {
        return normalizedPort.isEmpty ? "[\(host)]" : "[\(host)]:\(normalizedPort)"
    }
    return normalizedPort.isEmpty ? host : "\(host):\(normalizedPort)"
}

/// Replicates Go `net/url.parseHost` (`url.go:625-672`) byte-for-byte, preserving raw unescaped bytes.
private func goParseHost(_ authorityBytes: ArraySlice<UInt8>) throws -> [UInt8] {
    let bytes = Array(authorityBytes)
    if bytes.first == 0x5B { // '['
        guard let closeIdx = bytes.lastIndex(of: 0x5D) else {
            throw ACCContractError.invalidServerURL("missing ']' in host")
        }
        let colonPort = bytes[(closeIdx + 1)...]
        guard isValidOptionalURLPort(colonPort) else {
            throw ACCContractError.invalidServerURL("invalid port after host")
        }
        let bracketPrefix = bytes[..<closeIdx]
        if let zoneIdx = findSubsequence([0x25, 0x32, 0x35], in: bracketPrefix) { // "%25"
            let part1 = try goUnescapeHostBytes(bytes[..<zoneIdx], isZone: false)
            let part2 = try goUnescapeHostBytes(bytes[zoneIdx..<closeIdx], isZone: true)
            let part3 = try goUnescapeHostBytes(bytes[closeIdx...], isZone: false)
            return part1 + part2 + part3
        }
    } else if let lastColon = bytes.lastIndex(of: 0x3A) {
        guard isValidOptionalURLPort(bytes[lastColon...]) else {
            throw ACCContractError.invalidServerURL("invalid port after host")
        }
    }
    return try goUnescapeHostBytes(bytes[...], isZone: false)
}

private func isValidOptionalURLPort(_ portBytes: ArraySlice<UInt8>) -> Bool {
    if portBytes.isEmpty { return true }
    guard portBytes.first == 0x3A else { return false }
    return portBytes.dropFirst().allSatisfy { (0x30...0x39).contains($0) }
}

private func findSubsequence(_ needle: [UInt8], in haystack: ArraySlice<UInt8>) -> Int? {
    guard needle.count <= haystack.count else { return nil }
    let limit = haystack.endIndex - needle.count
    var idx = haystack.startIndex
    while idx <= limit {
        var matched = true
        for offset in 0..<needle.count where haystack[idx + offset] != needle[offset] {
            matched = false
            break
        }
        if matched { return idx }
        idx += 1
    }
    return nil
}

/// Replicates Go `net/url.unescape(s, encodeHost|encodeZone)` (`url.go:202-265`).
private func goUnescapeHostBytes(_ slice: ArraySlice<UInt8>, isZone: Bool) throws -> [UInt8] {
    var out: [UInt8] = []
    out.reserveCapacity(slice.count)
    var i = slice.startIndex
    while i < slice.endIndex {
        let b = slice[i]
        if b == 0x25 { // '%'
            guard i + 2 < slice.endIndex,
                  let hi = hexNibble(slice[i + 1]),
                  let lo = hexNibble(slice[i + 2]) else {
                throw ACCContractError.invalidServerURL("invalid percent escape in host")
            }
            let decoded = (hi << 4) | lo
            let isLiteralPct25 = slice[i + 1] == 0x32 && slice[i + 2] == 0x35
            if !isZone {
                if hi < 8 && !isLiteralPct25 {
                    throw ACCContractError.invalidServerURL("ASCII percent escape not allowed in host")
                }
            } else if !isLiteralPct25 && decoded != 0x20 && goShouldEscapeHostByte(decoded) {
                throw ACCContractError.invalidServerURL("invalid percent escape in IPv6 zone")
            }
            out.append(decoded)
            i += 3
        } else {
            if b < 0x80 && goShouldEscapeHostByte(b) {
                throw ACCContractError.invalidServerURL("invalid character in host name")
            }
            out.append(b)
            i += 1
        }
    }
    return out
}

/// Replicates Go `net/url.shouldEscape(c, encodeHost)` (`url.go:103-178`).
private func goShouldEscapeHostByte(_ b: UInt8) -> Bool {
    if (0x61...0x7A).contains(b) || (0x41...0x5A).contains(b) || (0x30...0x39).contains(b) {
        return false
    }
    switch b {
    case 0x21, 0x24, 0x26, 0x27, 0x28, 0x29, 0x2A, 0x2B, 0x2C, 0x3B, 0x3D,
         0x3A, 0x5B, 0x5D, 0x3C, 0x3E, 0x22, // ! $ & ' ( ) * + , ; = : [ ] < > "
         0x2D, 0x5F, 0x2E, 0x7E: // - _ . ~
        return false
    default:
        return true
    }
}

private func normalizeServerURLPath(_ rawPathBytes: ArraySlice<UInt8>) throws -> String {
    if rawPathBytes.isEmpty || rawPathBytes.elementsEqual([0x2F]) {
        return ""
    }
    var cleaned: [String] = []
    for segmentBytes in splitRawBytes(rawPathBytes, separator: 0x2F) {
        if segmentBytes.isEmpty || segmentBytes.elementsEqual([0x2E]) {
            continue
        }
        if segmentBytes.elementsEqual([0x2E, 0x2E]) {
            if !cleaned.isEmpty { cleaned.removeLast() }
            continue
        }
        let decodedBytes = try percentUnescapePathSegmentBytes(segmentBytes)
        if decodedBytes.contains(0x00) {
            throw ACCContractError.invalidServerURL("path must not contain NUL byte")
        }
        if decodedBytes == [0x2E] || decodedBytes == [0x2E, 0x2E] {
            throw ACCContractError.invalidServerURL("path must not encode dot segment")
        }
        cleaned.append(goPathEscapeSegmentBytes(decodedBytes))
    }
    return cleaned.isEmpty ? "" : "/" + cleaned.joined(separator: "/")
}

private func splitRawBytes(_ bytes: ArraySlice<UInt8>, separator: UInt8) -> [ArraySlice<UInt8>] {
    var parts: [ArraySlice<UInt8>] = []
    var start = bytes.startIndex
    var idx = start
    while idx < bytes.endIndex {
        if bytes[idx] == separator {
            parts.append(bytes[start..<idx])
            start = idx + 1
        }
        idx += 1
    }
    parts.append(bytes[start..<bytes.endIndex])
    return parts
}

/// Byte-exact path unescape matching Go `url.PathUnescape` (preserves arbitrary raw bytes such as `%FF`).
private func percentUnescapePathSegmentBytes(_ segment: ArraySlice<UInt8>) throws -> [UInt8] {
    var out: [UInt8] = []
    out.reserveCapacity(segment.count)
    var i = segment.startIndex
    while i < segment.endIndex {
        if segment[i] == 0x25 { // '%'
            guard i + 2 < segment.endIndex,
                  let hi = hexNibble(segment[i + 1]),
                  let lo = hexNibble(segment[i + 2]) else {
                throw ACCContractError.invalidServerURL("invalid percent escape in path segment")
            }
            out.append((hi << 4) | lo)
            i += 3
        } else {
            out.append(segment[i])
            i += 1
        }
    }
    return out
}

private func hexNibble(_ byte: UInt8) -> UInt8? {
    switch byte {
    case 0x30...0x39: byte - 0x30
    case 0x41...0x46: byte - 0x41 + 10
    case 0x61...0x66: byte - 0x61 + 10
    default: nil
    }
}

/// Replicates Go `net/url.PathEscape` (`shouldEscape(c, encodePathSegment)`) byte-for-byte on raw bytes.
private func goPathEscapeSegmentBytes(_ bytes: [UInt8]) -> String {
    let hexTable: [UInt8] = Array("0123456789ABCDEF".utf8)
    var out: [UInt8] = []
    out.reserveCapacity(bytes.count)
    for byte in bytes {
        let isAlphaNum = (0x30...0x39).contains(byte)
            || (0x41...0x5A).contains(byte)
            || (0x61...0x7A).contains(byte)
        let isAllowedPunct = byte == 0x2D || byte == 0x5F || byte == 0x2E || byte == 0x7E // - _ . ~
            || byte == 0x24 || byte == 0x26 || byte == 0x2B || byte == 0x3D // $ & + =
            || byte == 0x3A || byte == 0x40 // : @
        if isAlphaNum || isAllowedPunct {
            out.append(byte)
        } else {
            out.append(0x25) // '%'
            out.append(hexTable[Int(byte >> 4)])
            out.append(hexTable[Int(byte & 0x0F)])
        }
    }
    return String(decoding: out, as: UTF8.self)
}

// MARK: - ServerIdentity & MeshPrincipal

/// Pins a coordination server by its public-key trust root; `serverURL` is strictly a locator (`§1.1`).
public struct ServerIdentity: Codable, Hashable, Equatable, Sendable {
    public let pinnedTrustRoot: SHA256Fingerprint
    public let serverURL: String?

    public init(pinnedTrustRoot: SHA256Fingerprint, serverURL: String? = nil) {
        self.pinnedTrustRoot = pinnedTrustRoot
        self.serverURL = serverURL
    }

    public func validate() throws {
        if let serverURL, !serverURL.isEmpty {
            _ = try normalizeServerURL(serverURL)
        }
    }

    public func sameTrustRoot(as other: ServerIdentity) -> Bool {
        pinnedTrustRoot == other.pinnedTrustRoot
    }

    private enum CodingKeys: String, CodingKey {
        case pinnedTrustRoot
        case serverURL = "serverUrl"
    }

    public init(from decoder: Decoder) throws {
        _ = try ACCStrictCoding.rejectUnknownKeys(in: decoder, allowed: ["pinnedTrustRoot", "serverUrl"])
        let container = try decoder.container(keyedBy: CodingKeys.self)
        pinnedTrustRoot = try container.decode(SHA256Fingerprint.self, forKey: .pinnedTrustRoot)
        serverURL = try container.decodeIfPresent(String.self, forKey: .serverURL)
        try validate()
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(pinnedTrustRoot, forKey: .pinnedTrustRoot)
        if let serverURL, !serverURL.isEmpty {
            try container.encode(serverURL, forKey: .serverURL)
        }
    }
}

/// Uniquely identifies an account across coordination servers without colliding on `userId` (`§1.1`).
/// Uses `ImmutableUserID` so equality and hashing are strictly UTF-8 byte-exact (preventing Unicode spoofing).
public struct MeshPrincipal: Codable, Hashable, Equatable, Sendable {
    public let serverFingerprint: SHA256Fingerprint
    public let userID: ImmutableUserID

    public init(serverFingerprint: SHA256Fingerprint, userID: ImmutableUserID) {
        self.serverFingerprint = serverFingerprint
        self.userID = userID
    }

    public func validate() throws {
        // Both `SHA256Fingerprint` and `ImmutableUserID` enforce closed validity invariants at construction/decode.
    }

    private enum CodingKeys: String, CodingKey {
        case serverFingerprint
        case userID = "userId"
    }

    public init(from decoder: Decoder) throws {
        _ = try ACCStrictCoding.rejectUnknownKeys(in: decoder, allowed: ["serverFingerprint", "userId"])
        let container = try decoder.container(keyedBy: CodingKeys.self)
        serverFingerprint = try container.decode(SHA256Fingerprint.self, forKey: .serverFingerprint)
        userID = try container.decode(ImmutableUserID.self, forKey: .userID)
    }
}
