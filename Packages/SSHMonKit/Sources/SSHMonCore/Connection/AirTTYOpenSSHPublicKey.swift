import CryptoKit
import Foundation

/// Parsed non-secret OpenSSH public key or user certificate (`authorized_keys` single-line form).
public struct AirTTYParsedSSHKey: Sendable, Equatable {
    public let algorithm: String
    public let wireBlob: Data
    public let isCertificate: Bool
    public let fingerprintSHA256: String

    public var authorizedKeyLine: String {
        "\(algorithm) \(wireBlob.base64EncodedString())"
    }

    public init(algorithm: String, wireBlob: Data, isCertificate: Bool, fingerprintSHA256: String) {
        self.algorithm = algorithm
        self.wireBlob = wireBlob
        self.isCertificate = isCertificate
        self.fingerprintSHA256 = fingerprintSHA256
    }
}

public enum AirTTYOpenSSHPublicKeyError: Error, Equatable, Sendable {
    case invalidFormat(String)
    case certificateNotAllowed(String)
}

/// Non-secret OpenSSH wire parsing and public-key header extraction helpers (P2-11-interface B.9-2 & B.9-3).
public enum AirTTYOpenSSHPublicKey {
    private static let openSSHKeyV1Magic = Data("openssh-key-v1\0".utf8)

    public static func sha256Fingerprint(of wireBlob: Data) -> String {
        let digest = Data(SHA256.hash(data: wireBlob))
        let rawBase64 = digest.base64EncodedString().replacingOccurrences(of: "=", with: "")
        return "SHA256:\(rawBase64)"
    }

    /// Parses a single-line OpenSSH public key or certificate (`<algorithm> <base64> [comment]`).
    public static func parseAuthorizedKeyOrCertificate(_ rawLine: String) throws -> AirTTYParsedSSHKey {
        let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw AirTTYOpenSSHPublicKeyError.invalidFormat("empty OpenSSH key line")
        }
        guard !trimmed.contains("\r"), !trimmed.contains("\n"), !trimmed.contains("\0") else {
            throw AirTTYOpenSSHPublicKeyError.invalidFormat("OpenSSH key line must be single-line without NUL")
        }
        let tokens = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard tokens.count >= 2 else {
            throw AirTTYOpenSSHPublicKeyError.invalidFormat("OpenSSH key line requires algorithm and base64 blob")
        }
        let algorithm = String(tokens[0])
        let base64Token = String(tokens[1])
        guard let wireBlob = Data(base64Encoded: base64Token), !wireBlob.isEmpty else {
            throw AirTTYOpenSSHPublicKeyError.invalidFormat("invalid base64 key blob")
        }
        var cursor = wireBlob.startIndex
        guard let blobAlgoData = readSSHString(from: wireBlob, cursor: &cursor),
              let blobAlgo = String(data: blobAlgoData, encoding: .utf8),
              blobAlgo == algorithm else {
            throw AirTTYOpenSSHPublicKeyError.invalidFormat("wire blob algorithm does not match declared key type")
        }
        let isCert = algorithm.hasSuffix("-cert-v01@openssh.com")
        return AirTTYParsedSSHKey(
            algorithm: algorithm,
            wireBlob: wireBlob,
            isCertificate: isCert,
            fingerprintSHA256: sha256Fingerprint(of: wireBlob)
        )
    }

    /// Parses a single-line non-certificate OpenSSH public key.
    public static func parsePublicKey(_ rawLine: String) throws -> AirTTYParsedSSHKey {
        let parsed = try parseAuthorizedKeyOrCertificate(rawLine)
        guard !parsed.isCertificate else {
            throw AirTTYOpenSSHPublicKeyError.certificateNotAllowed(parsed.algorithm)
        }
        return parsed
    }

    /// Normalizes a candidate non-certificate OpenSSH public key line to canonical `<algorithm> <base64>`.
    public static func normalizedPublicKeyLine(from rawLine: String?) -> String? {
        guard let rawLine, let parsed = try? parsePublicKey(rawLine) else { return nil }
        return parsed.authorizedKeyLine
    }

    /// Extracts ONLY the non-secret OpenSSH public key line from a PEM private key without decrypting private scalars.
    /// Supports OpenSSH v1 (`BEGIN OPENSSH PRIVATE KEY`, encrypted or unencrypted, including `sk-*` FIDO2 keys),
    /// unencrypted PKCS#1 RSA (`BEGIN RSA PRIVATE KEY`), and unencrypted EC/PKCS#8 keys.
    public static func extractPublicKeyLine(fromPEM pem: String) -> String? {
        // Traditional `Proc-Type: 4,ENCRYPTED` bodies are ciphertext: only `extractPublicKeyLine(fromPEM:passphrase:)`
        // may decode them, during an authorized migration with the user's passphrase.
        guard !AirTTYLegacyEncryptedPEM.isEncrypted(pem) else { return nil }
        guard let (label, der) = decodePEMBlock(pem) else { return nil }
        switch label {
        case "OPENSSH PRIVATE KEY":
            return extractFromOpenSSHV1Header(der)
        case "RSA PRIVATE KEY":
            return extractFromPKCS1RSADER(der)
        case "EC PRIVATE KEY", "PRIVATE KEY":
            if let ecLine = extractFromECPEM(pem) {
                return ecLine
            }
            return extractFromPKCS8DER(der)
        default:
            return nil
        }
    }

    /// Extracts the embedded bare public key line from an OpenSSH user/host certificate line (`*-cert-v01@openssh.com`).
    public static func extractBarePublicKeyLine(fromCertificateLine certLine: String) -> String? {
        guard let parsed = try? parseAuthorizedKeyOrCertificate(certLine), parsed.isCertificate else {
            return nil
        }
        var cursor = parsed.wireBlob.startIndex
        guard let certTypeData = readSSHString(from: parsed.wireBlob, cursor: &cursor),
              let certType = String(data: certTypeData, encoding: .utf8),
              readSSHString(from: parsed.wireBlob, cursor: &cursor) != nil else { // nonce
            return nil
        }
        var bareBlob = Data()
        switch certType {
        case "ssh-ed25519-cert-v01@openssh.com":
            guard let pk = readSSHString(from: parsed.wireBlob, cursor: &cursor) else { return nil }
            appendSSHString(Data("ssh-ed25519".utf8), to: &bareBlob)
            appendSSHString(pk, to: &bareBlob)
            return "ssh-ed25519 \(bareBlob.base64EncodedString())"
        case "sk-ssh-ed25519-cert-v01@openssh.com":
            guard let pk = readSSHString(from: parsed.wireBlob, cursor: &cursor),
                  let app = readSSHString(from: parsed.wireBlob, cursor: &cursor) else { return nil }
            appendSSHString(Data("sk-ssh-ed25519@openssh.com".utf8), to: &bareBlob)
            appendSSHString(pk, to: &bareBlob)
            appendSSHString(app, to: &bareBlob)
            return "sk-ssh-ed25519@openssh.com \(bareBlob.base64EncodedString())"
        case "ecdsa-sha2-nistp256-cert-v01@openssh.com",
             "ecdsa-sha2-nistp384-cert-v01@openssh.com",
             "ecdsa-sha2-nistp521-cert-v01@openssh.com":
            let baseType = String(certType.dropLast("-cert-v01@openssh.com".count))
            guard let curve = readSSHString(from: parsed.wireBlob, cursor: &cursor),
                  let point = readSSHString(from: parsed.wireBlob, cursor: &cursor) else { return nil }
            appendSSHString(Data(baseType.utf8), to: &bareBlob)
            appendSSHString(curve, to: &bareBlob)
            appendSSHString(point, to: &bareBlob)
            return "\(baseType) \(bareBlob.base64EncodedString())"
        case "sk-ecdsa-sha2-nistp256-cert-v01@openssh.com":
            guard let curve = readSSHString(from: parsed.wireBlob, cursor: &cursor),
                  let point = readSSHString(from: parsed.wireBlob, cursor: &cursor),
                  let app = readSSHString(from: parsed.wireBlob, cursor: &cursor) else { return nil }
            appendSSHString(Data("sk-ecdsa-sha2-nistp256@openssh.com".utf8), to: &bareBlob)
            appendSSHString(curve, to: &bareBlob)
            appendSSHString(point, to: &bareBlob)
            appendSSHString(app, to: &bareBlob)
            return "sk-ecdsa-sha2-nistp256@openssh.com \(bareBlob.base64EncodedString())"
        case "ssh-rsa-cert-v01@openssh.com":
            guard let exponent = readSSHString(from: parsed.wireBlob, cursor: &cursor),
                  let modulus = readSSHString(from: parsed.wireBlob, cursor: &cursor) else { return nil }
            appendSSHString(Data("ssh-rsa".utf8), to: &bareBlob)
            appendSSHString(exponent, to: &bareBlob)
            appendSSHString(modulus, to: &bareBlob)
            return "ssh-rsa \(bareBlob.base64EncodedString())"
        default:
            return nil
        }
    }

    // MARK: - Wire Binary Helpers

    public static func appendSSHString(_ bytes: Data, to out: inout Data) {
        var len = UInt32(bytes.count).bigEndian
        withUnsafeBytes(of: &len) { out.append(contentsOf: $0) }
        out.append(bytes)
    }

    public static func appendSSHMPInt(_ rawUnsigned: Data, to out: inout Data) {
        var bytes = Array(rawUnsigned)
        while let first = bytes.first, first == 0 {
            bytes.removeFirst()
        }
        if bytes.isEmpty {
            appendSSHString(Data(), to: &out)
            return
        }
        if (bytes[0] & 0x80) != 0 {
            bytes.insert(0x00, at: 0)
        }
        appendSSHString(Data(bytes), to: &out)
    }

    static func readSSHString(from data: Data, cursor: inout Data.Index) -> Data? {
        guard data.distance(from: cursor, to: data.endIndex) >= 4 else { return nil }
        let b0 = UInt32(data[cursor])
        let b1 = UInt32(data[data.index(cursor, offsetBy: 1)])
        let b2 = UInt32(data[data.index(cursor, offsetBy: 2)])
        let b3 = UInt32(data[data.index(cursor, offsetBy: 3)])
        let length = Int((b0 << 24) | (b1 << 16) | (b2 << 8) | b3)
        let bodyStart = data.index(cursor, offsetBy: 4)
        guard length >= 0, data.distance(from: bodyStart, to: data.endIndex) >= length else { return nil }
        let bodyEnd = data.index(bodyStart, offsetBy: length)
        cursor = bodyEnd
        return Data(data[bodyStart..<bodyEnd])
    }

    private static func readUInt32(from data: Data, cursor: inout Data.Index) -> UInt32? {
        guard data.distance(from: cursor, to: data.endIndex) >= 4 else { return nil }
        let b0 = UInt32(data[cursor])
        let b1 = UInt32(data[data.index(cursor, offsetBy: 1)])
        let b2 = UInt32(data[data.index(cursor, offsetBy: 2)])
        let b3 = UInt32(data[data.index(cursor, offsetBy: 3)])
        cursor = data.index(cursor, offsetBy: 4)
        return (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
    }

    // MARK: - PEM Extractors (Non-Secret Public Header Only)

    private static func decodePEMBlock(_ pem: String) -> (label: String, der: Data)? {
        let lines = pem.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let startIdx = lines.firstIndex(where: { $0.hasPrefix("-----BEGIN ") && $0.hasSuffix("-----") }) else {
            return nil
        }
        let header = lines[startIdx]
        let label = String(header.dropFirst("-----BEGIN ".count).dropLast("-----".count))
        let footer = "-----END \(label)-----"
        guard let endIdx = lines[(startIdx + 1)...].firstIndex(of: footer) else { return nil }
        var bodyLines: [String] = []
        for line in lines[(startIdx + 1)..<endIdx] {
            if line.isEmpty || line.contains(":") { continue }
            bodyLines.append(line)
        }
        guard let der = Data(base64Encoded: bodyLines.joined()), !der.isEmpty else { return nil }
        return (label, der)
    }

    private static func extractFromOpenSSHV1Header(_ data: Data) -> String? {
        guard data.starts(with: openSSHKeyV1Magic) else { return nil }
        var cursor = data.index(data.startIndex, offsetBy: openSSHKeyV1Magic.count)
        guard readSSHString(from: data, cursor: &cursor) != nil, // ciphername
              readSSHString(from: data, cursor: &cursor) != nil, // kdfname
              readSSHString(from: data, cursor: &cursor) != nil, // kdfoptions
              let numKeys = readUInt32(from: data, cursor: &cursor),
              numKeys >= 1,
              let pubBlob = readSSHString(from: data, cursor: &cursor),
              !pubBlob.isEmpty else {
            return nil
        }
        var blobCursor = pubBlob.startIndex
        guard let algoData = readSSHString(from: pubBlob, cursor: &blobCursor),
              let algo = String(data: algoData, encoding: .utf8),
              !algo.isEmpty,
              !algo.hasSuffix("-cert-v01@openssh.com") else {
            return nil
        }
        return "\(algo) \(pubBlob.base64EncodedString())"
    }

    private static func extractFromECPEM(_ pem: String) -> String? {
        if let key = try? P256.Signing.PrivateKey(pemRepresentation: pem) {
            return formatECDSAPublicKey(algorithm: "ecdsa-sha2-nistp256", curve: "nistp256", x963: key.publicKey.x963Representation)
        }
        if let key = try? P384.Signing.PrivateKey(pemRepresentation: pem) {
            return formatECDSAPublicKey(algorithm: "ecdsa-sha2-nistp384", curve: "nistp384", x963: key.publicKey.x963Representation)
        }
        if let key = try? P521.Signing.PrivateKey(pemRepresentation: pem) {
            return formatECDSAPublicKey(algorithm: "ecdsa-sha2-nistp521", curve: "nistp521", x963: key.publicKey.x963Representation)
        }
        return nil
    }

    private static func formatECDSAPublicKey(algorithm: String, curve: String, x963: Data) -> String {
        var blob = Data()
        appendSSHString(Data(algorithm.utf8), to: &blob)
        appendSSHString(Data(curve.utf8), to: &blob)
        appendSSHString(x963, to: &blob)
        return "\(algorithm) \(blob.base64EncodedString())"
    }

    static func extractFromPKCS1RSADER(_ der: Data) -> String? {
        var cursor = der.startIndex
        guard let seq = readDERElement(tag: 0x30, from: der, cursor: &cursor) else { return nil }
        var inner = seq.startIndex
        guard readDERElement(tag: 0x02, from: seq, cursor: &inner) != nil, // version
              let modulus = readDERElement(tag: 0x02, from: seq, cursor: &inner),
              let exponent = readDERElement(tag: 0x02, from: seq, cursor: &inner),
              !modulus.isEmpty, !exponent.isEmpty else {
            return nil
        }
        var blob = Data()
        appendSSHString(Data("ssh-rsa".utf8), to: &blob)
        appendSSHMPInt(exponent, to: &blob)
        appendSSHMPInt(modulus, to: &blob)
        return "ssh-rsa \(blob.base64EncodedString())"
    }

    private static func extractFromPKCS8DER(_ der: Data) -> String? {
        var cursor = der.startIndex
        guard let seq = readDERElement(tag: 0x30, from: der, cursor: &cursor) else { return nil }
        var inner = seq.startIndex
        guard readDERElement(tag: 0x02, from: seq, cursor: &inner) != nil, // version
              let algID = readDERElement(tag: 0x30, from: seq, cursor: &inner),
              let keyOctets = readDERElement(tag: 0x04, from: seq, cursor: &inner) else {
            return nil
        }
        var algCursor = algID.startIndex
        guard let oid = readDERElement(tag: 0x06, from: algID, cursor: &algCursor) else { return nil }
        // OID 1.3.101.112 (Ed25519)
        if oid == Data([0x2B, 0x65, 0x70]) {
            var keyCursor = keyOctets.startIndex
            guard let seed = readDERElement(tag: 0x04, from: keyOctets, cursor: &keyCursor),
                  let priv = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed) else { return nil }
            var blob = Data()
            appendSSHString(Data("ssh-ed25519".utf8), to: &blob)
            appendSSHString(priv.publicKey.rawRepresentation, to: &blob)
            return "ssh-ed25519 \(blob.base64EncodedString())"
        }
        // OID 1.2.840.113549.1.1.1 (rsaEncryption)
        if oid == Data([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01]) {
            return extractFromPKCS1RSADER(keyOctets)
        }
        return nil
    }

    private static func readDERElement(tag: UInt8, from data: Data, cursor: inout Data.Index) -> Data? {
        guard cursor < data.endIndex, data[cursor] == tag else { return nil }
        cursor = data.index(after: cursor)
        guard cursor < data.endIndex else { return nil }
        let firstLen = data[cursor]
        cursor = data.index(after: cursor)
        let length: Int
        if (firstLen & 0x80) == 0 {
            length = Int(firstLen)
        } else {
            let count = Int(firstLen & 0x7F)
            guard count >= 1, count <= 4, data.distance(from: cursor, to: data.endIndex) >= count else { return nil }
            var len = 0
            for _ in 0..<count {
                len = (len << 8) | Int(data[cursor])
                cursor = data.index(after: cursor)
            }
            length = len
        }
        guard data.distance(from: cursor, to: data.endIndex) >= length else { return nil }
        let end = data.index(cursor, offsetBy: length)
        let slice = Data(data[cursor..<end])
        cursor = end
        return slice
    }
}
