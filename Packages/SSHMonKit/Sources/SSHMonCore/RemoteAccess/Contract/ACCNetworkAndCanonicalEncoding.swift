import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - Network Address & Path Validation

enum ACCNetworkValidation {
    /// Pure-Swift IPv4 validator matching Go `netip.parseIPv4` (no leading zeros, no C-string NUL risk).
    static func isValidIPv4(_ s: String) -> Bool {
        let bytes = Array(s.utf8)
        guard !bytes.isEmpty else { return false }
        var octets = 0
        var i = 0
        while i < bytes.count {
            guard octets < 4 else { return false }
            let start = i
            var value = 0
            while i < bytes.count, bytes[i] != 0x2E {
                let b = bytes[i]
                guard (0x30...0x39).contains(b) else { return false }
                value = value * 10 + Int(b - 0x30)
                if value > 255 { return false }
                i += 1
            }
            let len = i - start
            guard len >= 1, len <= 3 else { return false }
            if len > 1, bytes[start] == 0x30 { return false }
            octets += 1
            if i < bytes.count {
                // Consume '.' and ensure it is not a trailing dot.
                i += 1
                if i == bytes.count { return false }
            }
        }
        return octets == 4
    }

    /// Strict IPv6 validator matching Go `netip.parseIPv6` (rejects embedded NULs before any C call).
    static func isValidIPv6(_ s: String, allowZone: Bool = false) -> Bool {
        let rawBytes = Array(s.utf8)
        guard !rawBytes.isEmpty, !rawBytes.contains(0) else { return false }

        let addrPart: String
        if let pct = rawBytes.firstIndex(of: 0x25) { // '%'
            guard allowZone else { return false }
            let zoneLen = rawBytes.count - pct - 1
            guard zoneLen > 0 else { return false }
            addrPart = String(decoding: rawBytes[..<pct], as: UTF8.self)
        } else {
            addrPart = s
        }

        let bytes = Array(addrPart.utf8)
        guard !bytes.isEmpty, bytes.allSatisfy(isIPv6AddressByte) else { return false }
        if addrPart.contains(":::") { return false }

        // Enforce Go `netip` strictness on group length (<= 4 hex digits) and dotted IPv4 tail.
        let colonParts = addrPart.split(separator: ":", omittingEmptySubsequences: false)
        for (idx, part) in colonParts.enumerated() {
            if part.contains(".") {
                guard idx == colonParts.count - 1, isValidIPv4(String(part)) else { return false }
            } else if part.count > 4 {
                return false
            }
        }

        var addr = in6_addr()
        return addrPart.withCString { inet_pton(AF_INET6, $0, &addr) == 1 }
    }

    private static func isIPv6AddressByte(_ b: UInt8) -> Bool {
        (0x30...0x39).contains(b)
            || (0x41...0x46).contains(b)
            || (0x61...0x66).contains(b)
            || b == 0x3A // ':'
            || b == 0x2E // '.'
    }

    /// Matches Go `netip.ParsePrefix` (rejects IPv6 zones and leading-zero prefix lengths).
    static func isValidCIDR(_ raw: String) -> Bool {
        guard !raw.utf8.contains(0) else { return false }
        let parts = raw.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        let ipStr = String(parts[0])
        let prefixStr = String(parts[1])
        guard !prefixStr.isEmpty,
              !(prefixStr.count > 1 && prefixStr.first == "0"),
              prefixStr.utf8.allSatisfy({ (0x30...0x39).contains($0) }),
              let bits = Int(prefixStr) else {
            return false
        }
        if isValidIPv4(ipStr) {
            return (0...32).contains(bits)
        }
        if isValidIPv6(ipStr, allowZone: false) {
            return (0...128).contains(bits)
        }
        return false
    }

    /// Matches Go `netip.ParseAddrPort(ep)` with `ap.Addr().IsValid() && ap.Port() != 0` (`acc_snapshot.go:88`).
    static func isValidAddrPort(_ raw: String) -> Bool {
        let bytes = Array(raw.utf8)
        guard !bytes.isEmpty, !bytes.contains(0),
              let lastColon = bytes.lastIndex(of: 0x3A) else { return false }
        let ipBytes = bytes[..<lastColon]
        let portBytes = bytes[(lastColon + 1)...]
        guard !ipBytes.isEmpty, !portBytes.isEmpty else { return false }
        guard parseGoUint16Port(portBytes) != nil else { return false }

        if ipBytes.first == 0x5B { // '['
            guard ipBytes.count >= 2, ipBytes.last == 0x5D else { return false }
            let inner = String(decoding: ipBytes.dropFirst().dropLast(), as: UTF8.self)
            return isValidIPv6(inner, allowZone: true)
        }
        let ipStr = String(decoding: ipBytes, as: UTF8.self)
        return isValidIPv4(ipStr)
    }

    /// Matches Go `net.SplitHostPort(target)` + non-empty trimmed host + `strconv.Atoi(port)` in `1...65535` (`acc_stream_open.go:399`).
    static func isValidHostPort(_ raw: String) -> Bool {
        let bytes = Array(raw.utf8)
        guard !bytes.isEmpty, !bytes.contains(0),
              let lastColon = bytes.lastIndex(of: 0x3A) else { return false }

        let hostBytes: ArraySlice<UInt8>
        let checkOpenFrom: Int
        let checkCloseFrom: Int

        if bytes[0] == 0x5B { // '['
            guard let firstClose = bytes.firstIndex(of: 0x5D),
                  firstClose + 1 == lastColon else {
                return false
            }
            hostBytes = bytes[1..<firstClose]
            checkOpenFrom = 1
            checkCloseFrom = firstClose + 1
        } else {
            hostBytes = bytes[..<lastColon]
            if hostBytes.contains(0x3A) { return false }
            checkOpenFrom = 0
            checkCloseFrom = 0
        }

        if bytes[checkOpenFrom...].contains(0x5B) || bytes[checkCloseFrom...].contains(0x5D) {
            return false
        }
        let host = String(decoding: hostBytes, as: UTF8.self)
        guard !ACCGoString.isBlank(host) else { return false }
        return parseGoAtoiPort(bytes[(lastColon + 1)...]) != nil
    }

    /// Matches Go `strconv.ParseUint(port, 10, 16)` with non-zero check (digits only, leading zeros allowed).
    static func parseGoUint16Port(_ bytes: ArraySlice<UInt8>) -> UInt16? {
        guard !bytes.isEmpty, bytes.allSatisfy({ (0x30...0x39).contains($0) }) else { return nil }
        var value = 0
        for b in bytes {
            value = value * 10 + Int(b - 0x30)
            if value > 65_535 { return nil }
        }
        guard value >= 1 else { return nil }
        return UInt16(value)
    }

    /// Matches Go `strconv.Atoi(port)` with `1...65535` check (optional leading `+`, leading zeros allowed).
    static func parseGoAtoiPort(_ bytes: ArraySlice<UInt8>) -> UInt16? {
        guard !bytes.isEmpty else { return nil }
        var slice = bytes
        if slice.first == 0x2B { // '+'
            slice = slice.dropFirst()
        }
        return parseGoUint16Port(slice)
    }

    static func isValidNormalizedAbsoluteCwd(_ cwd: String) -> Bool {
        guard !cwd.unicodeScalars.contains(where: { $0.value == 0 }) else { return false }
        if cwd.hasPrefix("/") {
            return cleanPOSIXPath(cwd) == cwd
        }
        let utf8 = Array(cwd.utf8)
        if utf8.count >= 3,
           ((0x41...0x5A).contains(utf8[0]) || (0x61...0x7A).contains(utf8[0])),
           utf8[1] == 0x3A, utf8[2] == 0x5C {
            let rest = String(cwd.dropFirst(3))
            if rest.isEmpty { return true }
            if rest.hasSuffix("\\") || rest.contains("/") || rest.contains("\\\\") { return false }
            return !rest.split(separator: "\\", omittingEmptySubsequences: false)
                .contains { $0.isEmpty || $0 == "." || $0 == ".." }
        }
        return false
    }

    private static func cleanPOSIXPath(_ path: String) -> String {
        var stack: [Substring] = []
        for segment in path.split(separator: "/", omittingEmptySubsequences: false) {
            switch segment {
            case "", ".":
                continue
            case "..":
                if !stack.isEmpty { stack.removeLast() }
            default:
                stack.append(segment)
            }
        }
        return stack.isEmpty ? "/" : "/" + stack.joined(separator: "/")
    }
}

// MARK: - Raw Base64URL & Go-Canonical JSON Encoding

enum ACCCanonicalEncoding {
    static func encodeRawBase64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func decodeRawBase64URL(_ raw: String) throws -> Data {
        let trimmed = ACCGoString.trimSpace(raw)
        guard !trimmed.isEmpty, !trimmed.contains("="),
              !trimmed.contains("+"), !trimmed.contains("/") else {
            throw ACCContractError.invalidSignature("malformed base64url signature")
        }
        var standard = trimmed
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let rem = standard.count % 4
        if rem == 1 {
            throw ACCContractError.invalidSignature("invalid base64url length")
        }
        if rem > 0 {
            standard.append(String(repeating: "=", count: 4 - rem))
        }
        guard let decoded = Data(base64Encoded: standard) else {
            throw ACCContractError.invalidSignature("invalid base64url payload")
        }
        return decoded
    }

    /// Encodes a JSON string matching Go `encoding/json.Marshal` escaping rules byte-for-byte.
    static func encodeGoJSONString(_ string: String) -> String {
        var out = "\""
        out.reserveCapacity(string.utf8.count + 2)
        for scalar in string.unicodeScalars {
            switch scalar.value {
            case 0x22: out.append("\\\"")
            case 0x5C: out.append("\\\\")
            case 0x08: out.append("\\b")
            case 0x0C: out.append("\\f")
            case 0x0A: out.append("\\n")
            case 0x0D: out.append("\\r")
            case 0x09: out.append("\\t")
            case 0x3C: out.append("\\u003c")
            case 0x3E: out.append("\\u003e")
            case 0x26: out.append("\\u0026")
            case 0x2028: out.append("\\u2028")
            case 0x2029: out.append("\\u2029")
            case 0x00..<0x20:
                let hex = String(scalar.value, radix: 16, uppercase: false)
                out.append("\\u00\(hex.count == 1 ? "0" + hex : hex)")
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        out.append("\"")
        return out
    }

    static func encodeGoJSONStringArray(_ values: [String]) -> String {
        "[" + values.map(encodeGoJSONString).joined(separator: ",") + "]"
    }

    static func lowerHex(_ digest: some Sequence<UInt8>) -> String {
        let table: [UInt8] = Array("0123456789abcdef".utf8)
        var out: [UInt8] = []
        for byte in digest {
            out.append(table[Int(byte >> 4)])
            out.append(table[Int(byte & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }
}
