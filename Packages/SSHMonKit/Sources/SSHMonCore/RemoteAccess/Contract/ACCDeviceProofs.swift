import CryptoKit
import Foundation

// MARK: - Device Proof & Coordinator Constants (`ACC-00-interface.md §1.4, §1.5, §3.1`)

public enum ACCProofConstants {
    /// Maximum allowed Ed25519 device/recovery proof clock skew (±2 minutes).
    public static let maxDeviceProofSkewSeconds: Int64 = 120
    /// Coordinator protocol header carried on every coordination server request.
    public static let coordinatorProtocolHeader = "AirTTY-Coordinator-Protocol"
    /// Side-effect-free coordination server version negotiation path.
    public static let coordinatorHelloPath = "/api/v1/hello"
}

// MARK: - DeviceProof (register / resume Ed25519 Possession Proof)

/// Proves possession of a device's Ed25519 private key during `register` / `resume` (`§1.4`).
public struct DeviceProof: Codable, Hashable, Equatable, Sendable {
    public var serverFingerprint: SHA256Fingerprint
    public var userID: ImmutableUserID
    public var nodeID: NodeID
    public var candidateOnlineSessionID: OnlineSessionID
    public var operationID: OperationID
    public var signedAtUnix: Int64
    public var signature: String

    public init(
        serverFingerprint: SHA256Fingerprint,
        userID: ImmutableUserID,
        nodeID: NodeID,
        candidateOnlineSessionID: OnlineSessionID,
        operationID: OperationID,
        signedAtUnix: Int64,
        signature: String = ""
    ) {
        self.serverFingerprint = serverFingerprint
        self.userID = userID
        self.nodeID = nodeID
        self.candidateOnlineSessionID = candidateOnlineSessionID
        self.operationID = operationID
        self.signedAtUnix = signedAtUnix
        self.signature = signature
    }

    public func canonicalSignBytes() throws -> Data {
        guard signedAtUnix > 0 else {
            throw ACCContractError.invalidValue(field: "deviceProof", reason: "incomplete or invalid payload")
        }
        let json = "{"
            + "\"serverFingerprint\":\(ACCCanonicalEncoding.encodeGoJSONString(serverFingerprint.rawValue)),"
            + "\"userId\":\(ACCCanonicalEncoding.encodeGoJSONString(userID.rawValue)),"
            + "\"nodeId\":\(ACCCanonicalEncoding.encodeGoJSONString(nodeID.rawValue)),"
            + "\"candidateOnlineSessionId\":\(ACCCanonicalEncoding.encodeGoJSONString(candidateOnlineSessionID.rawValue)),"
            + "\"operationId\":\(ACCCanonicalEncoding.encodeGoJSONString(operationID.rawValue)),"
            + "\"signedAtUnix\":\(signedAtUnix)}"
        return Data("airtty-device-proof-v1:\(json)".utf8)
    }

    public func signed(with privateKey: Curve25519.Signing.PrivateKey) throws -> DeviceProof {
        let message = try canonicalSignBytes()
        let sig = try privateKey.signature(for: message)
        var copy = self
        copy.signature = ACCCanonicalEncoding.encodeRawBase64URL(sig)
        return copy
    }

    public func verify(
        publicKey: Curve25519.Signing.PublicKey,
        expectedServerFingerprint: SHA256Fingerprint,
        expectedUserID: ImmutableUserID,
        now: Date
    ) throws {
        guard serverFingerprint == expectedServerFingerprint else {
            throw ACCContractError.invalidValue(field: "deviceProof.serverFingerprint", reason: "mismatch")
        }
        guard userID == expectedUserID else {
            throw ACCContractError.invalidValue(field: "deviceProof.userId", reason: "mismatch")
        }
        try checkProofClockSkew(signedAtUnix: signedAtUnix, now: now)
        let message = try canonicalSignBytes()
        try verifyEd25519RawURLSignature(publicKey: publicKey, message: message, signatureBase64URL: signature)
    }

    private enum CodingKeys: String, CodingKey {
        case serverFingerprint
        case userID = "userId"
        case nodeID = "nodeId"
        case candidateOnlineSessionID = "candidateOnlineSessionId"
        case operationID = "operationId"
        case signedAtUnix
        case signature
    }

    private static let allowedKeys: Set<String> = [
        "serverFingerprint", "userId", "nodeId", "candidateOnlineSessionId",
        "operationId", "signedAtUnix", "signature",
    ]

    public init(from decoder: Decoder) throws {
        _ = try ACCStrictCoding.rejectUnknownKeys(in: decoder, allowed: Self.allowedKeys)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        serverFingerprint = try container.decode(SHA256Fingerprint.self, forKey: .serverFingerprint)
        userID = try container.decode(ImmutableUserID.self, forKey: .userID)
        nodeID = try container.decode(NodeID.self, forKey: .nodeID)
        candidateOnlineSessionID = try container.decode(OnlineSessionID.self, forKey: .candidateOnlineSessionID)
        operationID = try container.decode(OperationID.self, forKey: .operationID)
        signedAtUnix = try container.decode(Int64.self, forKey: .signedAtUnix)
        signature = try container.decode(String.self, forKey: .signature)
        guard signedAtUnix > 0, !signature.isEmpty else {
            throw ACCContractError.invalidValue(field: "deviceProof", reason: "invalid signedAtUnix or signature")
        }
    }
}

// MARK: - RecoveryDeviceProof (approve-by-recovery before userId is known, §1.5)

/// Proves Ed25519 key possession for `POST /api/v1/nodes/{nodeId}/approve-by-recovery` (`§1.5`).
public struct RecoveryDeviceProof: Codable, Hashable, Equatable, Sendable {
    public var serverFingerprint: SHA256Fingerprint
    public var normalizedLowercaseUsername: String
    public var nodeID: NodeID
    public var publicKeyFingerprint: SHA256Fingerprint
    public var candidateOnlineSessionID: OnlineSessionID
    public var operationID: OperationID
    public var signedAtUnix: Int64
    public var signature: String

    public init(
        serverFingerprint: SHA256Fingerprint,
        normalizedLowercaseUsername: String,
        nodeID: NodeID,
        publicKeyFingerprint: SHA256Fingerprint,
        candidateOnlineSessionID: OnlineSessionID,
        operationID: OperationID,
        signedAtUnix: Int64,
        signature: String = ""
    ) {
        self.serverFingerprint = serverFingerprint
        self.normalizedLowercaseUsername = normalizedLowercaseUsername
        self.nodeID = nodeID
        self.publicKeyFingerprint = publicKeyFingerprint
        self.candidateOnlineSessionID = candidateOnlineSessionID
        self.operationID = operationID
        self.signedAtUnix = signedAtUnix
        self.signature = signature
    }

    public func canonicalSignBytes() throws -> Data {
        let norm = normalizeUsername(normalizedLowercaseUsername)
        guard !norm.isEmpty,
              norm.utf8.elementsEqual(normalizedLowercaseUsername.utf8),
              isValidImmutableUserID(norm) else {
            throw ACCContractError.invalidValue(
                field: "recoveryDeviceProof.normalizedLowercaseUsername",
                reason: "requires normalized lowercase username without whitespace or control chars"
            )
        }
        guard signedAtUnix > 0 else {
            throw ACCContractError.invalidValue(field: "recoveryDeviceProof.signedAtUnix", reason: "must be > 0")
        }
        let json = "{"
            + "\"serverFingerprint\":\(ACCCanonicalEncoding.encodeGoJSONString(serverFingerprint.rawValue)),"
            + "\"normalizedLowercaseUsername\":\(ACCCanonicalEncoding.encodeGoJSONString(normalizedLowercaseUsername)),"
            + "\"nodeId\":\(ACCCanonicalEncoding.encodeGoJSONString(nodeID.rawValue)),"
            + "\"publicKeyFingerprint\":\(ACCCanonicalEncoding.encodeGoJSONString(publicKeyFingerprint.rawValue)),"
            + "\"candidateOnlineSessionId\":\(ACCCanonicalEncoding.encodeGoJSONString(candidateOnlineSessionID.rawValue)),"
            + "\"operationId\":\(ACCCanonicalEncoding.encodeGoJSONString(operationID.rawValue)),"
            + "\"signedAtUnix\":\(signedAtUnix)}"
        return Data("airtty-recovery-device-proof-v1:\(json)".utf8)
    }

    public static func sign(
        serverFingerprint: SHA256Fingerprint,
        rawUsername: String,
        nodeID: NodeID,
        candidateOnlineSessionID: OnlineSessionID,
        operationID: OperationID,
        signedAtUnix: Int64,
        privateKey: Curve25519.Signing.PrivateKey
    ) throws -> RecoveryDeviceProof {
        let pubFP = SHA256Fingerprint.ed25519PublicKey(privateKey.publicKey)
        var proof = RecoveryDeviceProof(
            serverFingerprint: serverFingerprint,
            normalizedLowercaseUsername: normalizeUsername(rawUsername),
            nodeID: nodeID,
            publicKeyFingerprint: pubFP,
            candidateOnlineSessionID: candidateOnlineSessionID,
            operationID: operationID,
            signedAtUnix: signedAtUnix
        )
        let message = try proof.canonicalSignBytes()
        let sig = try privateKey.signature(for: message)
        proof.signature = ACCCanonicalEncoding.encodeRawBase64URL(sig)
        return proof
    }

    public func verify(
        publicKey: Curve25519.Signing.PublicKey,
        expectedServerFingerprint: SHA256Fingerprint,
        rawUsername: String,
        now: Date
    ) throws {
        let pubFP = SHA256Fingerprint.ed25519PublicKey(publicKey)
        guard publicKeyFingerprint == pubFP else {
            throw ACCContractError.invalidValue(field: "recoveryDeviceProof.publicKeyFingerprint", reason: "mismatch")
        }
        guard serverFingerprint == expectedServerFingerprint else {
            throw ACCContractError.invalidValue(field: "recoveryDeviceProof.serverFingerprint", reason: "mismatch")
        }
        let wantUser = normalizeUsername(rawUsername)
        guard !wantUser.isEmpty, normalizedLowercaseUsername.utf8.elementsEqual(wantUser.utf8) else {
            throw ACCContractError.invalidValue(field: "recoveryDeviceProof.normalizedLowercaseUsername", reason: "mismatch")
        }
        try checkProofClockSkew(signedAtUnix: signedAtUnix, now: now)
        let message = try canonicalSignBytes()
        try verifyEd25519RawURLSignature(publicKey: publicKey, message: message, signatureBase64URL: signature)
    }

    private enum CodingKeys: String, CodingKey {
        case serverFingerprint
        case normalizedLowercaseUsername
        case nodeID = "nodeId"
        case publicKeyFingerprint
        case candidateOnlineSessionID = "candidateOnlineSessionId"
        case operationID = "operationId"
        case signedAtUnix
        case signature
    }

    private static let allowedKeys: Set<String> = [
        "serverFingerprint", "normalizedLowercaseUsername", "nodeId", "publicKeyFingerprint",
        "candidateOnlineSessionId", "operationId", "signedAtUnix", "signature",
    ]

    public init(from decoder: Decoder) throws {
        _ = try ACCStrictCoding.rejectUnknownKeys(in: decoder, allowed: Self.allowedKeys)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        serverFingerprint = try container.decode(SHA256Fingerprint.self, forKey: .serverFingerprint)
        normalizedLowercaseUsername = try container.decode(String.self, forKey: .normalizedLowercaseUsername)
        nodeID = try container.decode(NodeID.self, forKey: .nodeID)
        publicKeyFingerprint = try container.decode(SHA256Fingerprint.self, forKey: .publicKeyFingerprint)
        candidateOnlineSessionID = try container.decode(OnlineSessionID.self, forKey: .candidateOnlineSessionID)
        operationID = try container.decode(OperationID.self, forKey: .operationID)
        signedAtUnix = try container.decode(Int64.self, forKey: .signedAtUnix)
        signature = try container.decode(String.self, forKey: .signature)
        _ = try canonicalSignBytes()
        guard !ACCGoString.isBlank(signature) else {
            throw ACCContractError.invalidSignature("signature is required")
        }
    }
}

private func checkProofClockSkew(signedAtUnix: Int64, now: Date) throws {
    guard signedAtUnix > 0 else {
        throw ACCContractError.invalidValue(field: "signedAtUnix", reason: "must be > 0")
    }
    let nowUnix = Int64(now.timeIntervalSince1970.rounded(.down))
    let diff: UInt64 = nowUnix >= signedAtUnix
        ? UInt64(bitPattern: nowUnix &- signedAtUnix)
        : UInt64(bitPattern: signedAtUnix &- nowUnix)
    guard diff <= UInt64(ACCProofConstants.maxDeviceProofSkewSeconds) else {
        throw ACCContractError.timestampOutOfWindow
    }
}

private func verifyEd25519RawURLSignature(
    publicKey: Curve25519.Signing.PublicKey,
    message: Data,
    signatureBase64URL: String
) throws {
    let sigBytes = try ACCCanonicalEncoding.decodeRawBase64URL(signatureBase64URL)
    guard sigBytes.count == 64 else {
        throw ACCContractError.invalidSignature("expected 64-byte Ed25519 signature")
    }
    guard publicKey.isValidSignature(sigBytes, for: message) else {
        throw ACCContractError.invalidSignature("Ed25519 verification failed")
    }
}
