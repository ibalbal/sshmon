import CryptoKit
import Foundation

// MARK: - Strong ACC Identity Format Helpers (`ACC-00-interface.md §1.1`)

enum ACCIdentifierFormat {
    static func isLowerHexByte(_ byte: UInt8) -> Bool {
        (0x30...0x39).contains(byte) || (0x61...0x66).contains(byte)
    }

    static func isLowerHex(_ value: Substring, count: Int) -> Bool {
        let utf8 = value.utf8
        guard utf8.count == count else { return false }
        return utf8.allSatisfy(isLowerHexByte)
    }

    static func isLowerUUIDv4(_ value: Substring) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.count == 36 else { return false }
        for index in 0..<36 {
            let b = bytes[index]
            switch index {
            case 8, 13, 18, 23:
                if b != 0x2D { return false } // '-'
            case 14:
                if b != 0x34 { return false } // '4'
            case 19:
                if b != 0x38 && b != 0x39 && b != 0x61 && b != 0x62 { return false } // 8,9,a,b
            default:
                if !isLowerHexByte(b) { return false }
            }
        }
        return true
    }

    static func isPrefixedUUIDv4OrHex32(_ value: String, prefix: String) -> Bool {
        guard value.hasPrefix(prefix) else { return false }
        let body = value.dropFirst(prefix.count)
        return isLowerUUIDv4(body) || isLowerHex(body, count: 32)
    }

    static func decodeValidatedID<T: ACCValidatedStringID>(
        _ type: T.Type,
        from decoder: Decoder
    ) throws -> T {
        let raw = try ACCStrictCoding.decodeStrictString(from: decoder, field: T.fieldName)
        guard let value = T(rawValue: raw) else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "invalid \(T.fieldName) \"\(raw)\""
                )
            )
        }
        return value
    }
}

public protocol ACCValidatedStringID: RawRepresentable, Codable, Hashable, Comparable, Sendable, CustomStringConvertible
where RawValue == String {
    static var fieldName: String { get }
    static func isValid(_ rawValue: String) -> Bool
    init(validating rawValue: String) throws
}

public extension ACCValidatedStringID {
    var description: String { rawValue }
    var isValid: Bool { Self.isValid(rawValue) }

    init(validating rawValue: String) throws {
        guard let value = Self(rawValue: rawValue) else {
            throw ACCContractError.invalidIdentifier(field: Self.fieldName, value: rawValue)
        }
        self = value
    }

    init(from decoder: Decoder) throws {
        self = try ACCIdentifierFormat.decodeValidatedID(Self.self, from: decoder)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue.utf8.elementsEqual(rhs.rawValue.utf8)
    }

    func hash(into hasher: inout Hasher) {
        var copy = rawValue
        copy.withUTF8 { buffer in
            hasher.combine(bytes: UnsafeRawBufferPointer(buffer))
        }
        hasher.combine(rawValue.utf8.count)
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue.utf8.lexicographicallyPrecedes(rhs.rawValue.utf8)
    }
}

// MARK: - 14 Strong ACC Identity Value Types (Closed Validity Invariant, Byte-Exact Equality/Hash)

/// Opaque immutable user identifier (1...128 UTF-8 bytes, no whitespace or control scalars, `§1.1`).
/// Equality, hashing, and ordering compare exact UTF-8 bytes to match Go `string` semantics
/// and prevent Unicode canonical-equivalence spoofing across accounts.
public struct ImmutableUserID: ACCValidatedStringID {
    public static let fieldName = "userId"
    public let rawValue: String

    public init?(rawValue: String) {
        guard Self.isValid(rawValue) else { return nil }
        self.rawValue = rawValue
    }

    public static func isValid(_ rawValue: String) -> Bool {
        isValidImmutableUserID(rawValue)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue.utf8.elementsEqual(rhs.rawValue.utf8)
    }

    public func hash(into hasher: inout Hasher) {
        var copy = rawValue
        copy.withUTF8 { buffer in
            hasher.combine(bytes: UnsafeRawBufferPointer(buffer))
        }
        hasher.combine(rawValue.utf8.count)
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue.utf8.lexicographicallyPrecedes(rhs.rawValue.utf8)
    }
}

/// Uniquely identifies one local host data root (`lh-<lowercase RFC 4122 UUIDv4>`).
public struct LocalHostID: ACCValidatedStringID {
    public static let fieldName = "localHostId"
    public let rawValue: String

    public init?(rawValue: String) {
        guard Self.isValid(rawValue) else { return nil }
        self.rawValue = rawValue
    }

    public static func isValid(_ rawValue: String) -> Bool {
        rawValue.hasPrefix("lh-") && ACCIdentifierFormat.isLowerUUIDv4(rawValue.dropFirst(3))
    }
}

/// Canonical lowercase SHA-256 digest (`sha256:<64 lowercase hex>`).
public struct SHA256Fingerprint: ACCValidatedStringID {
    public static let fieldName = "sha256 fingerprint"
    public let rawValue: String

    public init?(rawValue: String) {
        guard Self.isValid(rawValue) else { return nil }
        self.rawValue = rawValue
    }

    private init(validatedDigest digest: SHA256.Digest) {
        self.rawValue = "sha256:" + ACCCanonicalEncoding.lowerHex(digest)
    }

    static func fromDigest(_ digest: SHA256.Digest) -> SHA256Fingerprint {
        SHA256Fingerprint(validatedDigest: digest)
    }

    public static func isValid(_ rawValue: String) -> Bool {
        rawValue.hasPrefix("sha256:") && ACCIdentifierFormat.isLowerHex(rawValue.dropFirst(7), count: 64)
    }

    public static func ed25519PublicKey(_ publicKey: Curve25519.Signing.PublicKey) -> SHA256Fingerprint {
        fromDigest(SHA256.hash(data: publicKey.rawRepresentation))
    }

    public static func ed25519PublicKeyData(_ rawPublicKey: Data) throws -> SHA256Fingerprint {
        guard rawPublicKey.count == 32 else {
            throw ACCContractError.invalidValue(
                field: "publicKey",
                reason: "invalid ed25519 public key length \(rawPublicKey.count)"
            )
        }
        return fromDigest(SHA256.hash(data: rawPublicKey))
    }
}

/// Uniquely identifies one `DeviceIdentity` per `MeshPrincipal` (`nd-<32 lowercase hex>`).
public struct NodeID: ACCValidatedStringID {
    public static let fieldName = "nodeId"
    public let rawValue: String

    public init?(rawValue: String) {
        guard Self.isValid(rawValue) else { return nil }
        self.rawValue = rawValue
    }

    public static func isValid(_ rawValue: String) -> Bool {
        rawValue.hasPrefix("nd-") && ACCIdentifierFormat.isLowerHex(rawValue.dropFirst(3), count: 32)
    }
}

/// Uniquely identifies one volatile in-memory online session (`os-<32 lowercase hex>`).
public struct OnlineSessionID: ACCValidatedStringID {
    public static let fieldName = "onlineSessionId"
    public let rawValue: String

    public init?(rawValue: String) {
        guard Self.isValid(rawValue) else { return nil }
        self.rawValue = rawValue
    }

    public static func isValid(_ rawValue: String) -> Bool {
        rawValue.hasPrefix("os-") && ACCIdentifierFormat.isLowerHex(rawValue.dropFirst(3), count: 32)
    }
}

/// Uniquely identifies one logical peer remote-access session (`ax-<32 lowercase hex>`).
public struct AccessID: ACCValidatedStringID {
    public static let fieldName = "accessId"
    public let rawValue: String

    public init?(rawValue: String) {
        guard Self.isValid(rawValue) else { return nil }
        self.rawValue = rawValue
    }

    public static func isValid(_ rawValue: String) -> Bool {
        rawValue.hasPrefix("ax-") && ACCIdentifierFormat.isLowerHex(rawValue.dropFirst(3), count: 32)
    }
}

/// Uniquely identifies one `ACCESS_REQUEST` confirmation lifecycle (`ar-<uuidv4|hex32>`).
public struct RequestID: ACCValidatedStringID {
    public static let fieldName = "requestId"
    public let rawValue: String

    public init?(rawValue: String) {
        guard Self.isValid(rawValue) else { return nil }
        self.rawValue = rawValue
    }

    public static func isValid(_ rawValue: String) -> Bool {
        ACCIdentifierFormat.isPrefixedUUIDv4OrHex32(rawValue, prefix: "ar-")
    }
}

/// Uniquely identifies one resumable peer backend handle (`bk-<uuidv4|hex32>`).
public struct BackendID: ACCValidatedStringID {
    public static let fieldName = "backendId"
    public let rawValue: String

    public init?(rawValue: String) {
        guard Self.isValid(rawValue) else { return nil }
        self.rawValue = rawValue
    }

    public static func isValid(_ rawValue: String) -> Bool {
        ACCIdentifierFormat.isPrefixedUUIDv4OrHex32(rawValue, prefix: "bk-")
    }
}

/// Uniquely identifies one share code record (`sh-<uuidv4|hex32>`).
public struct ShareID: ACCValidatedStringID {
    public static let fieldName = "shareId"
    public let rawValue: String

    public init?(rawValue: String) {
        guard Self.isValid(rawValue) else { return nil }
        self.rawValue = rawValue
    }

    public static func isValid(_ rawValue: String) -> Bool {
        ACCIdentifierFormat.isPrefixedUUIDv4OrHex32(rawValue, prefix: "sh-")
    }
}

/// Uniquely identifies one grantee authorization grant (`gr-<uuidv4|hex32>`).
public struct GrantID: ACCValidatedStringID {
    public static let fieldName = "grantId"
    public let rawValue: String

    public init?(rawValue: String) {
        guard Self.isValid(rawValue) else { return nil }
        self.rawValue = rawValue
    }

    public static func isValid(_ rawValue: String) -> Bool {
        ACCIdentifierFormat.isPrefixedUUIDv4OrHex32(rawValue, prefix: "gr-")
    }
}

/// Uniquely identifies one idempotent membership operation (`op-<uuidv4|hex32>`).
public struct OperationID: ACCValidatedStringID {
    public static let fieldName = "operationId"
    public let rawValue: String

    public init?(rawValue: String) {
        guard Self.isValid(rawValue) else { return nil }
        self.rawValue = rawValue
    }

    public static func isValid(_ rawValue: String) -> Bool {
        ACCIdentifierFormat.isPrefixedUUIDv4OrHex32(rawValue, prefix: "op-")
    }
}

/// References a credential entry in platform secure storage (`cred-<uuidv4|hex32>`).
public struct CredRef: ACCValidatedStringID {
    public static let fieldName = "credRef"
    public let rawValue: String

    public init?(rawValue: String) {
        guard Self.isValid(rawValue) else { return nil }
        self.rawValue = rawValue
    }

    public static func isValid(_ rawValue: String) -> Bool {
        ACCIdentifierFormat.isPrefixedUUIDv4OrHex32(rawValue, prefix: "cred-")
    }
}

/// Identifies one refresh token family for targeted revocation (`rf-<uuidv4|hex32>`).
public struct RefreshFamilyID: ACCValidatedStringID {
    public static let fieldName = "refreshFamilyId"
    public let rawValue: String

    public init?(rawValue: String) {
        guard Self.isValid(rawValue) else { return nil }
        self.rawValue = rawValue
    }

    public static func isValid(_ rawValue: String) -> Bool {
        ACCIdentifierFormat.isPrefixedUUIDv4OrHex32(rawValue, prefix: "rf-")
    }
}

/// Identifies one P3-04 remote approval delivery (`dlv-<uuidv4|hex32>`).
public struct DeliveryID: ACCValidatedStringID {
    public static let fieldName = "deliveryId"
    public let rawValue: String

    public init?(rawValue: String) {
        guard Self.isValid(rawValue) else { return nil }
        self.rawValue = rawValue
    }

    public static func isValid(_ rawValue: String) -> Bool {
        ACCIdentifierFormat.isPrefixedUUIDv4OrHex32(rawValue, prefix: "dlv-")
    }
}
