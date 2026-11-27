import Foundation

public struct GeneratedSSHKeyInfo: Codable, Hashable, Sendable {
    public var publicKey: String
    public var privateKeyPEM: String
    public var privateKeyPath: String
    public var publicKeyPath: String
    public var fingerprint: String
    public var comment: String

    public init(
        publicKey: String = "",
        privateKeyPEM: String = "",
        privateKeyPath: String = "",
        publicKeyPath: String = "",
        fingerprint: String = "",
        comment: String = ""
    ) {
        self.publicKey = publicKey
        self.privateKeyPEM = privateKeyPEM
        self.privateKeyPath = privateKeyPath
        self.publicKeyPath = publicKeyPath
        self.fingerprint = fingerprint
        self.comment = comment
    }

    enum CodingKeys: String, CodingKey {
        case publicKey, privateKeyPEM, privateKeyPath, publicKeyPath, fingerprint, comment
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        publicKey = try c.decodeIfPresent(String.self, forKey: .publicKey) ?? ""
        privateKeyPEM = try c.decodeIfPresent(String.self, forKey: .privateKeyPEM) ?? ""
        privateKeyPath = try c.decodeIfPresent(String.self, forKey: .privateKeyPath) ?? ""
        publicKeyPath = try c.decodeIfPresent(String.self, forKey: .publicKeyPath) ?? ""
        fingerprint = try c.decodeIfPresent(String.self, forKey: .fingerprint) ?? ""
        comment = try c.decodeIfPresent(String.self, forKey: .comment) ?? ""
    }
}

public struct SSHPublicKeyDeployResult: Codable, Hashable, Sendable {
    public var ok: Bool
    public var alreadyInstalled: Bool
    public var fingerprint: String
    public var message: String

    public init(
        ok: Bool = false,
        alreadyInstalled: Bool = false,
        fingerprint: String = "",
        message: String = ""
    ) {
        self.ok = ok
        self.alreadyInstalled = alreadyInstalled
        self.fingerprint = fingerprint
        self.message = message
    }

    enum CodingKeys: String, CodingKey {
        case ok, alreadyInstalled, fingerprint, message
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        alreadyInstalled = try c.decodeIfPresent(Bool.self, forKey: .alreadyInstalled) ?? false
        fingerprint = try c.decodeIfPresent(String.self, forKey: .fingerprint) ?? ""
        message = try c.decodeIfPresent(String.self, forKey: .message) ?? ""
    }
}
