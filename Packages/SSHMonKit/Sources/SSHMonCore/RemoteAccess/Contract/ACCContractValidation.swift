import Foundation

// MARK: - ACC Contract Errors

/// Structured validation and strict wire-decoding errors for ACC contracts (`ACC-00-interface.md`).
public enum ACCContractError: Error, LocalizedError, Equatable, Sendable {
    case invalidIdentifier(field: String, value: String)
    case invalidServerURL(String)
    case invalidValue(field: String, reason: String)
    case invalidSignature(String)
    case timestampOutOfWindow
    case removalImpactChanged
    case unknownRealtimeUnacknowledged
    case unknownJSONField(String)
    case duplicateJSONKey(String)
    case forbiddenField(field: String, context: String)
    case missingRequiredField(field: String, context: String)
    case nullField(field: String, context: String)
    case invalidJSONStructure(String)
    case trailingJSONToken

    public var errorDescription: String? {
        switch self {
        case let .invalidIdentifier(field, value):
            "Invalid \(field): \(value)"
        case let .invalidServerURL(reason):
            "Invalid serverUrl: \(reason)"
        case let .invalidValue(field, reason):
            "Invalid \(field): \(reason)"
        case let .invalidSignature(reason):
            "Invalid device proof signature: \(reason)"
        case .timestampOutOfWindow:
            "Device proof timestamp is outside the ±2 minute window"
        case .removalImpactChanged:
            "Removal planVersion mismatch (impactChanged)"
        case .unknownRealtimeUnacknowledged:
            "Removal plan with unknownRealtimeFlag requires acknowledgeUnknownRealtime=true"
        case let .unknownJSONField(field):
            "json: unknown field \"\(field)\""
        case let .duplicateJSONKey(key):
            "duplicate JSON key \"\(key)\""
        case let .forbiddenField(field, context):
            "forbidden field \"\(field)\" for \(context)"
        case let .missingRequiredField(field, context):
            "missing required field \"\(field)\" for \(context)"
        case let .nullField(field, context):
            "field \"\(field)\" must not be null in \(context)"
        case let .invalidJSONStructure(reason):
            "Invalid JSON structure: \(reason)"
        case .trailingJSONToken:
            "Unexpected trailing JSON token"
        }
    }
}

// MARK: - Go Whitespace & Exact UTF-8 String Helpers

/// Matches Go `strings.TrimSpace` / `unicode.IsSpace` semantics across all ACC contract validators.
/// Unlike Darwin `CharacterSet.whitespacesAndNewlines`, `U+200B` (ZERO WIDTH SPACE) is NOT whitespace.
enum ACCGoString {
    static func trimSpace(_ raw: String) -> String {
        let scalars = raw.unicodeScalars
        var start = scalars.startIndex
        var end = scalars.endIndex
        while start < end, scalars[start].properties.isWhitespace {
            start = scalars.index(after: start)
        }
        while end > start {
            let prev = scalars.index(before: end)
            if scalars[prev].properties.isWhitespace {
                end = prev
            } else {
                break
            }
        }
        return String(scalars[start..<end])
    }

    static func isBlank(_ raw: String) -> Bool {
        trimSpace(raw).isEmpty
    }
}

// MARK: - Strict Codable Helpers

struct ACCAnyCodingKey: CodingKey, Hashable {
    let stringValue: String
    let intValue: Int?

    init?(stringValue: String) {
        self.stringValue = stringValue
        self.intValue = nil
    }

    init?(intValue: Int) {
        self.stringValue = String(intValue)
        self.intValue = intValue
    }

    init(_ name: String) {
        self.stringValue = name
        self.intValue = nil
    }
}

enum ACCStrictCoding {
    static func rejectUnknownKeys(
        in decoder: Decoder,
        allowed: Set<String>
    ) throws -> KeyedDecodingContainer<ACCAnyCodingKey> {
        let raw = try decoder.container(keyedBy: ACCAnyCodingKey.self)
        for key in raw.allKeys where !allowed.contains(key.stringValue) {
            throw DecodingError.dataCorruptedError(
                forKey: key,
                in: raw,
                debugDescription: "json: unknown field \"\(key.stringValue)\""
            )
        }
        return raw
    }

    static func rejectNullKeys(
        in raw: KeyedDecodingContainer<ACCAnyCodingKey>,
        except nullableKeys: Set<String> = []
    ) throws {
        for key in raw.allKeys where !nullableKeys.contains(key.stringValue) {
            if try raw.decodeNil(forKey: key) {
                throw DecodingError.valueNotFound(
                    Any.self,
                    DecodingError.Context(
                        codingPath: raw.codingPath + [key],
                        debugDescription: "field \"\(key.stringValue)\" must not be null"
                    )
                )
            }
        }
    }

    static func decodeStrictString(from decoder: Decoder, field: String) throws -> String {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            throw DecodingError.valueNotFound(
                String.self,
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "\(field) must be a JSON string, got null"
                )
            )
        }
        return try container.decode(String.self)
    }

    static func isNullJSON(_ data: Data) -> Bool {
        let trimmed = data.drop(while: isJSONWhitespace).reversed().drop(while: isJSONWhitespace).reversed()
        return trimmed.elementsEqual([0x6E, 0x75, 0x6C, 0x6C]) // "null"
    }

    private static func isJSONWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }
}

// MARK: - Strict RFC 8259 JSON Object Scanner (Detects Duplicates, Nulls, Trailing Tokens)

/// Byte-keyed top-level JSON object returned by `ACCStrictJSONScanner`.
/// Preserves distinct UTF-8 byte keys without Swift `String` Unicode canonical-equivalence merging.
struct ACCStrictJSONObject: Sendable {
    let fieldsByUTF8: [[UInt8]: Data]

    subscript(_ key: String) -> Data? {
        fieldsByUTF8[Array(key.utf8)]
    }

    var count: Int { fieldsByUTF8.count }
}

/// Parses raw JSON bytes without collapsing duplicate keys or ignoring trailing tokens.
struct ACCStrictJSONScanner {
    private static let maxNestingDepth = 64

    private let bytes: [UInt8]
    private var index: Int = 0
    private var depth: Int = 0

    init(_ data: Data) {
        self.bytes = Array(data)
    }

    static func parseTopLevelObject(_ data: Data) throws -> ACCStrictJSONObject {
        var scanner = ACCStrictJSONScanner(data)
        scanner.skipWhitespace()
        guard scanner.index < scanner.bytes.count, scanner.bytes[scanner.index] == 0x7B else {
            throw ACCContractError.invalidJSONStructure("expected JSON object")
        }
        let fields = try scanner.scanObject(captureTopLevelFields: true)
        scanner.skipWhitespace()
        guard scanner.index == scanner.bytes.count else {
            throw ACCContractError.trailingJSONToken
        }
        return ACCStrictJSONObject(fieldsByUTF8: fields)
    }

    private mutating func scanObject(captureTopLevelFields: Bool) throws -> [[UInt8]: Data] {
        guard depth < Self.maxNestingDepth else {
            throw ACCContractError.invalidJSONStructure("JSON nesting depth exceeds \(Self.maxNestingDepth)")
        }
        depth += 1
        defer { depth -= 1 }
        guard consumeByte(0x7B) else {
            throw ACCContractError.invalidJSONStructure("expected '{'")
        }
        var fields: [[UInt8]: Data] = [:]
        var seen: Set<[UInt8]> = []
        skipWhitespace()
        if peekByte() == 0x7D {
            index += 1
            return fields
        }
        while true {
            skipWhitespace()
            guard peekByte() == 0x22 else {
                throw ACCContractError.invalidJSONStructure("expected JSON object key string")
            }
            let key = try scanStringValue()
            let keyBytes = Array(key.utf8)
            if !seen.insert(keyBytes).inserted {
                throw ACCContractError.duplicateJSONKey(key)
            }
            skipWhitespace()
            guard consumeByte(0x3A) else {
                throw ACCContractError.invalidJSONStructure("expected ':' after key \"\(key)\"")
            }
            skipWhitespace()
            let valueStart = index
            try scanValue()
            let valueEnd = index
            if captureTopLevelFields {
                fields[keyBytes] = Data(bytes[valueStart..<valueEnd])
            }
            skipWhitespace()
            if consumeByte(0x2C) {
                continue
            }
            if consumeByte(0x7D) {
                return fields
            }
            throw ACCContractError.invalidJSONStructure("expected ',' or '}' in JSON object")
        }
    }

    private mutating func scanValue() throws {
        skipWhitespace()
        guard let byte = peekByte() else {
            throw ACCContractError.invalidJSONStructure("unexpected end of JSON input")
        }
        switch byte {
        case 0x7B:
            _ = try scanObject(captureTopLevelFields: false)
        case 0x5B:
            try scanArray()
        case 0x22:
            _ = try scanStringValue()
        case 0x74:
            try expectLiteral([0x74, 0x72, 0x75, 0x65]) // true
        case 0x66:
            try expectLiteral([0x66, 0x61, 0x6C, 0x73, 0x65]) // false
        case 0x6E:
            try expectLiteral([0x6E, 0x75, 0x6C, 0x6C]) // null
        case 0x2D, 0x30...0x39:
            try scanNumber()
        default:
            throw ACCContractError.invalidJSONStructure("unexpected byte 0x\(String(byte, radix: 16))")
        }
    }

    private mutating func scanArray() throws {
        guard depth < Self.maxNestingDepth else {
            throw ACCContractError.invalidJSONStructure("JSON nesting depth exceeds \(Self.maxNestingDepth)")
        }
        depth += 1
        defer { depth -= 1 }
        guard consumeByte(0x5B) else {
            throw ACCContractError.invalidJSONStructure("expected '['")
        }
        skipWhitespace()
        if consumeByte(0x5D) {
            return
        }
        while true {
            try scanValue()
            skipWhitespace()
            if consumeByte(0x2C) {
                continue
            }
            if consumeByte(0x5D) {
                return
            }
            throw ACCContractError.invalidJSONStructure("expected ',' or ']' in JSON array")
        }
    }

    private mutating func scanStringValue() throws -> String {
        let start = index
        guard consumeByte(0x22) else {
            throw ACCContractError.invalidJSONStructure("expected '\"'")
        }
        while index < bytes.count {
            let byte = bytes[index]
            if byte == 0x22 {
                index += 1
                let slice = Data(bytes[start..<index])
                return try JSONDecoder().decode(String.self, from: slice)
            }
            if byte == 0x5C {
                index += 1
                guard index < bytes.count else {
                    throw ACCContractError.invalidJSONStructure("unterminated escape sequence")
                }
                if bytes[index] == 0x75 {
                    guard index + 4 < bytes.count else {
                        throw ACCContractError.invalidJSONStructure("short \\u escape")
                    }
                    index += 5
                } else {
                    index += 1
                }
                continue
            }
            if byte < 0x20 {
                throw ACCContractError.invalidJSONStructure("unescaped control character in JSON string")
            }
            index += 1
        }
        throw ACCContractError.invalidJSONStructure("unterminated JSON string")
    }

    private mutating func scanNumber() throws {
        if peekByte() == 0x2D { index += 1 }
        guard let first = peekByte(), (0x30...0x39).contains(first) else {
            throw ACCContractError.invalidJSONStructure("invalid JSON number")
        }
        if first == 0x30 {
            index += 1
        } else {
            while let b = peekByte(), (0x30...0x39).contains(b) { index += 1 }
        }
        if peekByte() == 0x2E {
            index += 1
            guard let frac = peekByte(), (0x30...0x39).contains(frac) else {
                throw ACCContractError.invalidJSONStructure("invalid JSON fraction")
            }
            while let b = peekByte(), (0x30...0x39).contains(b) { index += 1 }
        }
        if let exp = peekByte(), exp == 0x65 || exp == 0x45 {
            index += 1
            if let sign = peekByte(), sign == 0x2B || sign == 0x2D { index += 1 }
            guard let digit = peekByte(), (0x30...0x39).contains(digit) else {
                throw ACCContractError.invalidJSONStructure("invalid JSON exponent")
            }
            while let b = peekByte(), (0x30...0x39).contains(b) { index += 1 }
        }
    }

    private mutating func expectLiteral(_ literal: [UInt8]) throws {
        guard index + literal.count <= bytes.count else {
            throw ACCContractError.invalidJSONStructure("truncated JSON literal")
        }
        for offset in 0..<literal.count where bytes[index + offset] != literal[offset] {
            throw ACCContractError.invalidJSONStructure("invalid JSON literal")
        }
        index += literal.count
    }

    private mutating func skipWhitespace() {
        while index < bytes.count {
            let b = bytes[index]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                index += 1
            } else {
                break
            }
        }
    }

    private func peekByte() -> UInt8? {
        index < bytes.count ? bytes[index] : nil
    }

    private mutating func consumeByte(_ target: UInt8) -> Bool {
        guard peekByte() == target else { return false }
        index += 1
        return true
    }
}

// MARK: - Protocol Version Validation Helper

enum ACCProtocolVersion {
    static func validate(current: String, minimum: String, field: String) throws {
        guard let cur = parse(current), let minV = parse(minimum), minV <= cur else {
            throw ACCContractError.invalidValue(
                field: field,
                reason: "invalid or inverted protocolVersion \"\(current)\" / minProtocolVersion \"\(minimum)\""
            )
        }
    }

    static func parse(_ raw: String) -> (Int, Int, Int)? {
        let trimmed = ACCGoString.trimSpace(raw)
        let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count),
              parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy({ (0x30...0x39).contains($0) }) }),
              let major = Int(parts[0]),
              let minor = Int(parts[1]),
              let patch = Int(parts.count == 3 ? parts[2] : "0") else {
            return nil
        }
        return (major, minor, patch)
    }
}
