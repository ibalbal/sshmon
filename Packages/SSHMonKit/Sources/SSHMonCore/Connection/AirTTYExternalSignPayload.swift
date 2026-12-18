import Foundation

/// `externalSign` 提示的结构化 RFC 4252 §7 签名请求（对应 Go `sshcore.ExternalSignRequest`，P2-11-interface B.9-2）。
/// 不携带任何证书二进制；平台根据 `keyRef` + `fingerprint` 定位本地公钥/证书重建待签数据并签名。
public struct AirTTYExternalSignRequest: Codable, Hashable, Sendable, Equatable {
    public var sessionIdentifier: String
    public var user: String
    public var service: String
    public var algorithm: String
    public var keyRef: String
    public var fingerprint: String

    public init(
        sessionIdentifier: String,
        user: String,
        service: String,
        algorithm: String,
        keyRef: String,
        fingerprint: String
    ) {
        self.sessionIdentifier = sessionIdentifier
        self.user = user
        self.service = service
        self.algorithm = algorithm
        self.keyRef = keyRef
        self.fingerprint = fingerprint
    }

    public var decodedSessionIdentifier: Data? {
        guard !sessionIdentifier.isEmpty,
              !sessionIdentifier.contains(where: { $0.isWhitespace || $0.isNewline }),
              let data = Data(base64Encoded: sessionIdentifier),
              !data.isEmpty else {
            return nil
        }
        return data
    }

    public var isValid: Bool {
        func nonEmpty(_ s: String) -> Bool {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return !trimmed.isEmpty && !s.contains("\0") && !s.contains("\r") && !s.contains("\n")
        }
        return decodedSessionIdentifier != nil
            && nonEmpty(user)
            && nonEmpty(service)
            && nonEmpty(algorithm)
            && nonEmpty(keyRef)
            && nonEmpty(fingerprint)
    }
}

public enum AirTTYExternalSignError: Error, Equatable, Sendable {
    case invalidSignRequest(String)
    case invalidKeyMaterial(String)
    case keyRefMismatch(expected: String, actual: String)
    case fingerprintMismatch(expected: String, actual: String)
    case algorithmMismatch(requested: String, keyType: String)
    case noMatchingLocalKey(keyRef: String, fingerprint: String)
}

/// Rebuilds the RFC 4252 §7 SSH publickey authentication payload locally from a structured
/// `AirTTYExternalSignRequest` and a locally stored OpenSSH public key or certificate line
/// (P2-11-interface B.9-2). Raw certificate bytes never travel over SSE.
public enum AirTTYExternalSignPayload {
    private static let sshMsgUserauthRequest: UInt8 = 50
    private static let publicKeyMethodBytes = Data("publickey".utf8)

    public static func build(
        signRequest: AirTTYExternalSignRequest,
        authorizedKeyOrCertLine: String
    ) throws -> Data {
        guard signRequest.isValid, let sessionID = signRequest.decodedSessionIdentifier else {
            throw AirTTYExternalSignError.invalidSignRequest("externalSign signRequest contains empty or invalid fields")
        }
        let parsed: AirTTYParsedSSHKey
        do {
            parsed = try AirTTYOpenSSHPublicKey.parseAuthorizedKeyOrCertificate(authorizedKeyOrCertLine)
        } catch {
            throw AirTTYExternalSignError.invalidKeyMaterial(String(describing: error))
        }
        guard parsed.fingerprintSHA256 == signRequest.fingerprint else {
            throw AirTTYExternalSignError.fingerprintMismatch(
                expected: signRequest.fingerprint,
                actual: parsed.fingerprintSHA256
            )
        }
        guard isAlgorithmCompatible(signRequest.algorithm, withKeyType: parsed.algorithm) else {
            throw AirTTYExternalSignError.algorithmMismatch(
                requested: signRequest.algorithm,
                keyType: parsed.algorithm
            )
        }

        var payload = Data()
        AirTTYOpenSSHPublicKey.appendSSHString(sessionID, to: &payload)
        payload.append(sshMsgUserauthRequest)
        AirTTYOpenSSHPublicKey.appendSSHString(Data(signRequest.user.utf8), to: &payload)
        AirTTYOpenSSHPublicKey.appendSSHString(Data(signRequest.service.utf8), to: &payload)
        AirTTYOpenSSHPublicKey.appendSSHString(publicKeyMethodBytes, to: &payload)
        payload.append(1)
        AirTTYOpenSSHPublicKey.appendSSHString(Data(signRequest.algorithm.utf8), to: &payload)
        AirTTYOpenSSHPublicKey.appendSSHString(parsed.wireBlob, to: &payload)
        return payload
    }

    public static func isAlgorithmCompatible(_ requested: String, withKeyType keyType: String) -> Bool {
        if requested == keyType { return true }
        if keyType == "ssh-rsa" {
            return requested == "rsa-sha2-256" || requested == "rsa-sha2-512"
        }
        if keyType == "ssh-rsa-cert-v01@openssh.com" {
            return requested == "rsa-sha2-256-cert-v01@openssh.com"
                || requested == "rsa-sha2-512-cert-v01@openssh.com"
        }
        return false
    }
}
