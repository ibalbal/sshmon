#if os(macOS)
import CryptoKit
import Foundation
import LocalAuthentication
import Security
import SSHMonCore

public struct SecureEnclaveSSHKeyMaterial: Codable, Equatable, Sendable {
    public var keyRef: String
    public var publicKey: String
    public var fingerprint: String
    public var comment: String

    public init(keyRef: String, publicKey: String, fingerprint: String, comment: String) {
        self.keyRef = keyRef
        self.publicKey = publicKey
        self.fingerprint = fingerprint
        self.comment = comment
    }

    public var generatedKeyInfo: GeneratedSSHKeyInfo {
        GeneratedSSHKeyInfo(
            publicKey: publicKey,
            privateKeyPEM: "",
            privateKeyPath: keyRef,
            publicKeyPath: "",
            fingerprint: fingerprint,
            comment: comment
        )
    }
}

public enum SecureEnclaveKeyError: Error, LocalizedError, Sendable {
    case unavailable
    case keyNotFound(String)
    case invalidChallenge
    case interactionDisallowed
    case cryptoFailure(String)

    public var errorDescription: String? {
        switch self {
        case .unavailable:
            return "当前设备不支持或未启用安全隔区（Secure Enclave）。"
        case .keyNotFound(let ref):
            return "找不到安全隔区硬件密钥（\(ref)），请重新生成并部署公钥。"
        case .invalidChallenge:
            return "SSH 硬件签名质询数据格式无效。"
        case .interactionDisallowed:
            return "当前后台会话不允许弹出 Touch ID 生物识别验证。"
        case .cryptoFailure(let detail):
            return "安全隔区硬件密钥操作失败：\(detail)"
        }
    }
}

/// Pluggable hardware crypto provider so unit tests can exercise the full Secure Enclave pipeline
/// deterministically on headless CI runners without code-signed Secure Enclave entitlements.
public protocol SecureEnclaveCryptoProviding: Sendable {
    var isHardwareAvailable: Bool { get }
    func generateP256Key(requireBiometry: Bool) throws -> (tokenData: Data, x963PublicKey: Data)
    func publicKeyX963(fromToken tokenData: Data) throws -> Data
    func signP256(tokenData: Data, data: Data, allowUserInteraction: Bool) throws -> Data
}

public struct AppleSecureEnclaveCryptoProvider: SecureEnclaveCryptoProviding {
    public init() {}

    public var isHardwareAvailable: Bool {
        SecureEnclave.isAvailable
    }

    public func generateP256Key(requireBiometry: Bool) throws -> (tokenData: Data, x963PublicKey: Data) {
        guard SecureEnclave.isAvailable else {
            throw SecureEnclaveKeyError.unavailable
        }
        let flags: SecAccessControlCreateFlags = requireBiometry
            ? [.privateKeyUsage, .userPresence]
            : [.privateKeyUsage]
        var acError: Unmanaged<CFError>?
        guard let accessControl = SecAccessControlCreateWithFlags(
            nil,
            kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            flags,
            &acError
        ) else {
            let msg = acError?.takeRetainedValue().localizedDescription ?? "SecAccessControlCreateWithFlags failed"
            throw SecureEnclaveKeyError.cryptoFailure(msg)
        }

        do {
            let privateKey = try SecureEnclave.P256.Signing.PrivateKey(accessControl: accessControl)
            return (privateKey.dataRepresentation, privateKey.publicKey.x963Representation)
        } catch {
            if requireBiometry {
                // Graceful fallback on desktop Macs without Touch ID hardware (e.g. Mac mini / Mac Pro)
                return try generateP256Key(requireBiometry: false)
            }
            throw SecureEnclaveKeyError.cryptoFailure(error.localizedDescription)
        }
    }

    public func publicKeyX963(fromToken tokenData: Data) throws -> Data {
        let context = LAContext()
        context.interactionNotAllowed = true
        let key = try SecureEnclave.P256.Signing.PrivateKey(
            dataRepresentation: tokenData,
            authenticationContext: context
        )
        return key.publicKey.x963Representation
    }

    public func signP256(tokenData: Data, data: Data, allowUserInteraction: Bool) throws -> Data {
        let context = LAContext()
        context.localizedReason = "使用 Touch ID 或系统密码验证 SSH 安全隔区密钥签名"
        if !allowUserInteraction {
            context.interactionNotAllowed = true
        }
        do {
            let key = try SecureEnclave.P256.Signing.PrivateKey(
                dataRepresentation: tokenData,
                authenticationContext: context
            )
            let sig = try key.signature(for: data)
            return sig.rawRepresentation
        } catch let laErr as LAError where laErr.code == .notInteractive {
            throw SecureEnclaveKeyError.interactionDisallowed
        } catch let nsErr as NSError where nsErr.code == Int(errSecInteractionNotAllowed) {
            throw SecureEnclaveKeyError.interactionDisallowed
        } catch {
            throw SecureEnclaveKeyError.cryptoFailure(error.localizedDescription)
        }
    }
}

/// Deterministic software P-256 provider strictly for unit/integration tests on unsigned CI binaries.
public struct SoftwareP256EnclaveTestProvider: SecureEnclaveCryptoProviding {
    public init() {}
    public var isHardwareAvailable: Bool { true }

    public func generateP256Key(requireBiometry: Bool) throws -> (tokenData: Data, x963PublicKey: Data) {
        let key = P256.Signing.PrivateKey()
        return (key.rawRepresentation, key.publicKey.x963Representation)
    }

    public func publicKeyX963(fromToken tokenData: Data) throws -> Data {
        let key = try P256.Signing.PrivateKey(rawRepresentation: tokenData)
        return key.publicKey.x963Representation
    }

    public func signP256(tokenData: Data, data: Data, allowUserInteraction: Bool) throws -> Data {
        guard allowUserInteraction else {
            throw SecureEnclaveKeyError.interactionDisallowed
        }
        let key = try P256.Signing.PrivateKey(rawRepresentation: tokenData)
        return try key.signature(for: data).rawRepresentation
    }
}

public final class SecureEnclaveKeyManager: @unchecked Sendable {
    public static let shared = SecureEnclaveKeyManager()

    private let lock = NSLock()
    private var provider: any SecureEnclaveCryptoProviding

    public init(provider: any SecureEnclaveCryptoProviding = AppleSecureEnclaveCryptoProvider()) {
        self.provider = provider
    }

    public func setCryptoProviderForTesting(_ next: any SecureEnclaveCryptoProviding) {
        lock.withLock { provider = next }
    }

    public var isAvailable: Bool {
        lock.withLock { provider.isHardwareAvailable }
    }

    public var isHardwareAvailable: Bool {
        isAvailable
    }

    public static func isSecureEnclaveURI(_ path: String) -> Bool {
        path.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("se://")
    }

    public static func tokenReference(forKeyURI keyURI: String) -> String {
        let normalized = keyURI.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return "sekey:" + normalized
    }

    public static func publicKeyReference(forKeyURI keyURI: String) -> String {
        let normalized = keyURI.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return "sepub:" + normalized
    }

    public func generateKey(
        keyURI: String,
        comment: String,
        requireBiometry: Bool = true,
        credentialStore: any CredentialsStoring = CredentialsStore()
    ) throws -> SecureEnclaveSSHKeyMaterial {
        let cleanURI = keyURI.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let activeProvider = lock.withLock { provider }
        let (tokenData, x963) = try activeProvider.generateP256Key(requireBiometry: requireBiometry)
        let cleanComment = Self.sanitizeComment(comment)
        let (pubLine, fingerprint) = try Self.formatOpenSSHECDSAP256PublicKey(x963: x963, comment: cleanComment)

        try credentialStore.save(tokenData.base64EncodedString(), reference: Self.tokenReference(forKeyURI: cleanURI))
        try credentialStore.save(pubLine, reference: Self.publicKeyReference(forKeyURI: cleanURI))

        return SecureEnclaveSSHKeyMaterial(
            keyRef: cleanURI,
            publicKey: pubLine,
            fingerprint: fingerprint,
            comment: cleanComment
        )
    }

    public func deleteKey(keyURI: String, credentialStore: any CredentialsStoring = CredentialsStore()) throws {
        let cleanURI = keyURI.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        try credentialStore.delete(reference: Self.tokenReference(forKeyURI: cleanURI))
        try credentialStore.delete(reference: Self.publicKeyReference(forKeyURI: cleanURI))
    }

    public func resolvePublicKeyLine(
        keyURI: String,
        fallbackPublicKey: String? = nil,
        credentialStore: (any CredentialsStoring)?
    ) -> String? {
        if let fallback = fallbackPublicKey?.trimmingCharacters(in: .whitespacesAndNewlines),
           !fallback.isEmpty {
            return fallback
        }
        let cleanURI = keyURI.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let store = credentialStore else { return nil }
        if let savedPub = try? store.read(reference: Self.publicKeyReference(forKeyURI: cleanURI)),
           !savedPub.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return savedPub.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let tokenBase64 = try? store.read(reference: Self.tokenReference(forKeyURI: cleanURI)),
           let tokenData = Data(base64Encoded: tokenBase64) {
            let activeProvider = lock.withLock { provider }
            if let x963 = try? activeProvider.publicKeyX963(fromToken: tokenData),
               let (pubLine, _) = try? Self.formatOpenSSHECDSAP256PublicKey(x963: x963, comment: "secure-enclave") {
                return pubLine
            }
        }
        return nil
    }

    /// Signs a base64 SSH userauth challenge and returns a base64-encoded OpenSSH `ecdsa-sha2-nistp256` wire signature.
    public func signSSHChallenge(
        keyURI: String,
        challengeBase64: String,
        allowUserInteraction: Bool = true,
        credentialStore: (any CredentialsStoring)?
    ) throws -> String {
        guard let challengeData = Data(base64Encoded: challengeBase64.trimmingCharacters(in: .whitespacesAndNewlines)),
              !challengeData.isEmpty else {
            throw SecureEnclaveKeyError.invalidChallenge
        }
        let wireSig = try signRawSSHData(
            keyURI: keyURI,
            data: challengeData,
            allowUserInteraction: allowUserInteraction,
            credentialStore: credentialStore
        )
        return wireSig.base64EncodedString()
    }

    /// Signs raw SSH userauth bytes and returns the OpenSSH `string "ecdsa-sha2-nistp256" || string(mpint r || mpint s)` wire blob.
    public func signRawSSHData(
        keyURI: String,
        data: Data,
        allowUserInteraction: Bool = true,
        credentialStore: (any CredentialsStoring)?
    ) throws -> Data {
        let cleanURI = keyURI.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let store = credentialStore ?? CredentialsStore(allowInteraction: allowUserInteraction)
        guard let tokenBase64 = try store.read(reference: Self.tokenReference(forKeyURI: cleanURI)),
              let tokenData = Data(base64Encoded: tokenBase64.trimmingCharacters(in: .whitespacesAndNewlines)),
              !tokenData.isEmpty else {
            throw SecureEnclaveKeyError.keyNotFound(cleanURI)
        }
        let activeProvider = lock.withLock { provider }
        let rawP1363 = try activeProvider.signP256(
            tokenData: tokenData,
            data: data,
            allowUserInteraction: allowUserInteraction
        )
        return try Self.encodeOpenSSHECDSAP256Signature(rawP1363: rawP1363)
    }

    // MARK: - RFC 5656 OpenSSH Wire Encoding

    public static func formatOpenSSHECDSAP256PublicKey(
        x963: Data,
        comment: String
    ) throws -> (authorizedKeyLine: String, fingerprint: String) {
        guard x963.count == 65, x963.first == 0x04 else {
            throw SecureEnclaveKeyError.cryptoFailure("Invalid P-256 uncompressed point length (\(x963.count))")
        }
        var blob = Data()
        appendSSHString(Data("ecdsa-sha2-nistp256".utf8), to: &blob)
        appendSSHString(Data("nistp256".utf8), to: &blob)
        appendSSHString(x963, to: &blob)

        let digest = Data(SHA256.hash(data: blob))
        let b64Digest = digest.base64EncodedString().replacingOccurrences(of: "=", with: "")
        let fp = "SHA256:" + b64Digest
        let line = comment.isEmpty
            ? "ecdsa-sha2-nistp256 \(blob.base64EncodedString())"
            : "ecdsa-sha2-nistp256 \(blob.base64EncodedString()) \(comment)"
        return (line, fp)
    }

    public static func encodeOpenSSHECDSAP256Signature(rawP1363: Data) throws -> Data {
        guard rawP1363.count == 64 else {
            throw SecureEnclaveKeyError.cryptoFailure("Unexpected P-256 P1363 signature length (\(rawP1363.count))")
        }
        let rBytes = rawP1363.prefix(32)
        let sBytes = rawP1363.suffix(32)
        var inner = Data()
        appendSSHMPInt(rBytes, to: &inner)
        appendSSHMPInt(sBytes, to: &inner)

        var outer = Data()
        appendSSHString(Data("ecdsa-sha2-nistp256".utf8), to: &outer)
        appendSSHString(inner, to: &outer)
        return outer
    }

    static func appendSSHString(_ bytes: Data, to out: inout Data) {
        var len = UInt32(bytes.count).bigEndian
        withUnsafeBytes(of: &len) { out.append(contentsOf: $0) }
        out.append(bytes)
    }

    static func appendSSHMPInt<D: DataProtocol>(_ rawUnsigned: D, to out: inout Data) {
        var slice = Array(rawUnsigned)
        while let first = slice.first, first == 0 {
            slice.removeFirst()
        }
        if slice.isEmpty {
            appendSSHString(Data(), to: &out)
            return
        }
        if (slice[0] & 0x80) != 0 {
            slice.insert(0x00, at: 0)
        }
        appendSSHString(Data(slice), to: &out)
    }

    private static func sanitizeComment(_ raw: String) -> String {
        let filtered = raw.unicodeScalars.filter { !CharacterSet.newlines.contains($0) && $0 != "\0" && $0 != "\t" }
        let trimmed = String(String.UnicodeScalarView(filtered)).trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        let host = Host.current().localizedName ?? "mac"
        return "secure-enclave@\(host)"
    }
}
#endif
