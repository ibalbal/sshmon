import CryptoKit
import Foundation
import SSHMonCore

/// Wire body for `POST /api/v1/approvals/{id}/decide` signed by the device's Ed25519 identity key.
public struct SignedApprovalDecisionPayload: Codable, Equatable, Sendable {
    public var approvalId: String
    public var allow: Bool
    public var scope: String
    public var nonce: String
    public var decidedAtUnixMs: Int64
    public var actorDeviceId: String
    public var signature: String
    public var source: String
    public var reason: String?

    public init(
        approvalId: String,
        allow: Bool,
        scope: String,
        nonce: String,
        decidedAtUnixMs: Int64,
        actorDeviceId: String,
        signature: String,
        source: String = CanonicalDecisionSource.userMobile.rawValue,
        reason: String? = nil
    ) {
        self.approvalId = approvalId
        self.allow = allow
        self.scope = scope
        self.nonce = nonce
        self.decidedAtUnixMs = decidedAtUnixMs
        self.actorDeviceId = actorDeviceId
        self.signature = signature
        self.source = source
        self.reason = reason
    }
}

public enum ApprovalSigningError: Error, LocalizedError, Equatable, Sendable {
    case invalidField(String)
    case missingActorDeviceID

    public var errorDescription: String? {
        switch self {
        case .invalidField(let name):
            return "审批签名参数无效（\(name) 包含非法控制字符或为空）。"
        case .missingActorDeviceID:
            return "未获取到已注册的本机节点 ID，请重新登录或唤醒组网引擎后再审批。"
        }
    }
}

/// Signs and verifies Agent approval decisions with `Curve25519.Signing` (Ed25519) using the exact
/// canonical payload format shared with `mesh/server`:
/// `"airtty-approval-v1:\n<id>\n<true|false>\n<scope>\n<nonce>\n<tsMs>"`.
public enum ApprovalDecisionSigner {
    public static let domainPrefix = "airtty-approval-v1:"
    public static let keychainAccount = "airtty.device.approval-signing-key.v1"

    /// Enforces Tier C & high/critical risk rule: `workspace` scope is always downgraded to `once`.
    public static func effectiveScope(
        requested: CanonicalApprovalScope,
        policyTier: CanonicalPolicyTier,
        riskLevel: CanonicalRiskLevel
    ) -> CanonicalApprovalScope {
        if policyTier == .tierCEscalate || riskLevel == .high || riskLevel == .critical {
            return .once
        }
        return requested
    }

    /// Builds the exact domain-separated canonical signing string matching `mesh/server` byte-for-byte.
    public static func canonicalPayload(
        approvalID: String,
        allow: Bool,
        scope: CanonicalApprovalScope,
        nonce: String,
        timestampMs: Int64
    ) -> String {
        let allowStr = allow ? "true" : "false"
        return "\(domainPrefix)\n\(approvalID)\n\(allowStr)\n\(scope.rawValue)\n\(nonce)\n\(timestampMs)"
    }

    /// Loads or creates a local Keychain Ed25519 key strictly for unauthenticated/demo mode.
    public static func loadOrCreatePrivateKey(
        in keychain: MobileKeychainStore = .shared,
        account: String = keychainAccount
    ) throws -> Curve25519.Signing.PrivateKey {
        if let raw = keychain.readData(account: account),
           raw.count == 32,
           let existing = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw) {
            return existing
        }
        let fresh = Curve25519.Signing.PrivateKey()
        try keychain.saveData(fresh.rawRepresentation, account: account)
        return fresh
    }

    /// Resolves the signing key for approval decisions:
    /// - Authenticated mode (`requireRegisteredIdentity == true`): strictly loads Go `netd`'s
    ///   `<stateDir>/identity.json` matching the node's registered server public key (fails closed if missing).
    /// - Demo/unauthenticated mode: prefers `identity.json` if present, otherwise uses the Keychain demo key.
    public static func resolveSigningIdentity(
        requireRegisteredIdentity: Bool,
        stateDirectory: URL = MobileBridgeClient.defaultStateDirectoryURL(),
        keychain: MobileKeychainStore = .shared
    ) throws -> (privateKey: Curve25519.Signing.PrivateKey, nodeID: String?) {
        if requireRegisteredIdentity {
            let registered = try DeviceNodeIdentityLoader.loadRegisteredIdentity(from: stateDirectory)
            return (registered.privateKey, registered.nodeID.isEmpty ? nil : registered.nodeID)
        }
        if let registered = try? DeviceNodeIdentityLoader.loadRegisteredIdentity(from: stateDirectory) {
            return (registered.privateKey, registered.nodeID.isEmpty ? nil : registered.nodeID)
        }
        let demoKey = try loadOrCreatePrivateKey(in: keychain)
        return (demoKey, nil)
    }

    /// Returns a compact `SHA256:<16>` fingerprint matching `mesh/proto/models.go`, without exposing private bytes.
    public static func publicKeyFingerprint(for publicKey: Curve25519.Signing.PublicKey) -> String {
        let digest = SHA256.hash(data: publicKey.rawRepresentation)
        let rawStd = Data(digest).base64EncodedString().replacingOccurrences(of: "=", with: "")
        return "SHA256:\(rawStd.prefix(16))"
    }

    /// Reads the registered Go `netd` node key fingerprint first (matching server `NodeModel.PublicKey`),
    /// falling back to the local demo Keychain key only when unauthenticated (`allowDemoFallback == true`).
    public static func currentDeviceKeyFingerprint(
        allowDemoFallback: Bool = true,
        stateDirectory: URL = MobileBridgeClient.defaultStateDirectoryURL(),
        keychain: MobileKeychainStore = .shared,
        account: String = keychainAccount
    ) -> String? {
        if let registered = try? DeviceNodeIdentityLoader.loadRegisteredIdentity(from: stateDirectory) {
            return publicKeyFingerprint(for: registered.publicKey)
        }
        guard allowDemoFallback,
              let raw = keychain.readData(account: account),
              raw.count == 32,
              let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw) else {
            return nil
        }
        return publicKeyFingerprint(for: key.publicKey)
    }

    /// Signs an approval decision using unpadded base64url (matching `mesh/proto/models.go`).
    public static func signDecision(
        approvalID: String,
        allow: Bool,
        requestedScope: CanonicalApprovalScope = .once,
        policyTier: CanonicalPolicyTier,
        riskLevel: CanonicalRiskLevel,
        nonce: String,
        actorDeviceID: String,
        reason: String? = nil,
        timestampMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        privateKey: Curve25519.Signing.PrivateKey? = nil,
        requireRegisteredIdentity: Bool = false,
        stateDirectory: URL = MobileBridgeClient.defaultStateDirectoryURL(),
        keychain: MobileKeychainStore = .shared
    ) throws -> SignedApprovalDecisionPayload {
        let cleanID = approvalID.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanNonce = nonce.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanID.isEmpty, !containsControlChars(cleanID) else {
            throw ApprovalSigningError.invalidField("approvalID")
        }
        guard !containsControlChars(cleanNonce) else {
            throw ApprovalSigningError.invalidField("nonce")
        }

        let key: Curve25519.Signing.PrivateKey
        let identityNodeID: String?
        if let privateKey {
            key = privateKey
            identityNodeID = nil
        } else {
            let resolved = try resolveSigningIdentity(
                requireRegisteredIdentity: requireRegisteredIdentity,
                stateDirectory: stateDirectory,
                keychain: keychain
            )
            key = resolved.privateKey
            identityNodeID = resolved.nodeID
        }

        let trimmedActor = actorDeviceID.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveActor = !trimmedActor.isEmpty ? trimmedActor : (identityNodeID ?? "")
        guard !effectiveActor.isEmpty else {
            throw ApprovalSigningError.missingActorDeviceID
        }
        guard !containsControlChars(effectiveActor) else {
            throw ApprovalSigningError.invalidField("actorDeviceID")
        }

        let resolvedScope = effectiveScope(
            requested: requestedScope,
            policyTier: policyTier,
            riskLevel: riskLevel
        )
        let message = canonicalPayload(
            approvalID: cleanID,
            allow: allow,
            scope: resolvedScope,
            nonce: cleanNonce,
            timestampMs: timestampMs
        )
        let signatureBytes = try key.signature(for: Data(message.utf8))
        let trimmedReason = reason?.trimmingCharacters(in: .whitespacesAndNewlines)
        return SignedApprovalDecisionPayload(
            approvalId: cleanID,
            allow: allow,
            scope: resolvedScope.rawValue,
            nonce: cleanNonce,
            decidedAtUnixMs: timestampMs,
            actorDeviceId: effectiveActor,
            signature: encodeBase64RawURL(signatureBytes),
            source: CanonicalDecisionSource.userMobile.rawValue,
            reason: (trimmedReason?.isEmpty == false) ? trimmedReason : nil
        )
    }

    /// Verifies a signed approval decision against an Ed25519 public key (accepts base64url or standard base64).
    public static func verifyDecision(
        _ payload: SignedApprovalDecisionPayload,
        publicKey: Curve25519.Signing.PublicKey
    ) -> Bool {
        guard let scope = CanonicalApprovalScope(rawValue: payload.scope),
              let sigBytes = decodeFlexibleBase64(payload.signature),
              sigBytes.count == 64 else {
            return false
        }
        let message = canonicalPayload(
            approvalID: payload.approvalId,
            allow: payload.allow,
            scope: scope,
            nonce: payload.nonce,
            timestampMs: payload.decidedAtUnixMs
        )
        return publicKey.isValidSignature(sigBytes, for: Data(message.utf8))
    }

    public static func encodeBase64RawURL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func decodeFlexibleBase64(_ raw: String) -> Data? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var normalized = trimmed
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = normalized.count % 4
        if remainder == 1 { return nil }
        if remainder > 0 {
            normalized.append(String(repeating: "=", count: 4 - remainder))
        }
        return Data(base64Encoded: normalized)
    }

    private static func containsControlChars(_ s: String) -> Bool {
        s.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }
}
