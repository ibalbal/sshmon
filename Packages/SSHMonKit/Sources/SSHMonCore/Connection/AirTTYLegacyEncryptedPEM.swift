import CommonCrypto
import CryptoKit
import Foundation

/// Traditional OpenSSL-encrypted PEM (`Proc-Type: 4,ENCRYPTED` + `DEK-Info`) support for the authorized legacy
/// key migration (R2 §5.5). Decryption happens only in memory, only with the user's passphrase, and only to derive
/// the non-secret public key line; the decrypted DER never leaves this function.
public enum AirTTYLegacyEncryptedPEM {
    public enum Failure: Error, Equatable, Sendable {
        /// The PEM is encrypted and no passphrase was supplied.
        case passphraseRequired
        /// Wrong passphrase or malformed ciphertext. Never persisted as a permanent marker.
        case undecryptable
        case unsupportedCipher(String)
    }

    private struct Cipher {
        let algorithm: CCAlgorithm
        let keyLength: Int
        let blockSize: Int
    }

    private static let ciphers: [String: Cipher] = [
        "AES-128-CBC": Cipher(algorithm: CCAlgorithm(kCCAlgorithmAES), keyLength: kCCKeySizeAES128, blockSize: kCCBlockSizeAES128),
        "AES-192-CBC": Cipher(algorithm: CCAlgorithm(kCCAlgorithmAES), keyLength: kCCKeySizeAES192, blockSize: kCCBlockSizeAES128),
        "AES-256-CBC": Cipher(algorithm: CCAlgorithm(kCCAlgorithmAES), keyLength: kCCKeySizeAES256, blockSize: kCCBlockSizeAES128),
        "DES-EDE3-CBC": Cipher(algorithm: CCAlgorithm(kCCAlgorithm3DES), keyLength: kCCKeySize3DES, blockSize: kCCBlockSize3DES),
    ]

    public static func isEncrypted(_ pem: String) -> Bool {
        pem.components(separatedBy: .newlines).contains {
            let line = $0.trimmingCharacters(in: .whitespaces)
            return line.hasPrefix("Proc-Type:") && line.contains("ENCRYPTED")
        }
    }

    /// Derives the OpenSSH public key line of a traditional (possibly encrypted) RSA PEM.
    public static func publicKeyLine(fromPEM pem: String, passphrase: String?) throws(Failure) -> String {
        guard isEncrypted(pem) else {
            guard let line = AirTTYOpenSSHPublicKey.extractPublicKeyLine(fromPEM: pem) else { throw .undecryptable }
            return line
        }
        guard let passphrase, !passphrase.isEmpty else { throw .passphraseRequired }
        let lines = pem.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        guard lines.contains("-----BEGIN RSA PRIVATE KEY-----"),
              let dekInfo = lines.first(where: { $0.hasPrefix("DEK-Info:") }) else { throw .undecryptable }
        let parts = dekInfo.dropFirst("DEK-Info:".count).split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        guard parts.count == 2 else { throw .undecryptable }
        guard let cipher = ciphers[parts[0].uppercased()] else { throw .unsupportedCipher(parts[0]) }
        guard let iv = hexData(parts[1]), iv.count == cipher.blockSize else { throw .undecryptable }
        let body = lines.drop { $0 != "-----BEGIN RSA PRIVATE KEY-----" }.dropFirst()
            .prefix { $0 != "-----END RSA PRIVATE KEY-----" }
            .filter { !$0.isEmpty && !$0.contains(":") }
            .joined()
        guard let ciphertext = Data(base64Encoded: body), !ciphertext.isEmpty else { throw .undecryptable }
        let key = bytesToKey(passphrase: Data(passphrase.utf8), salt: iv.prefix(8), length: cipher.keyLength)
        guard let der = decrypt(ciphertext, key: key, iv: iv, cipher: cipher),
              let line = AirTTYOpenSSHPublicKey.extractFromPKCS1RSADER(der) else { throw .undecryptable }
        return line
    }

    /// OpenSSL `EVP_BytesToKey(MD5, count = 1)` as used by traditional PEM encryption.
    private static func bytesToKey(passphrase: Data, salt: Data, length: Int) -> Data {
        var key = Data()
        var previous = Data()
        while key.count < length {
            previous = Data(Insecure.MD5.hash(data: previous + passphrase + salt))
            key.append(previous)
        }
        return key.prefix(length)
    }

    private static func decrypt(_ ciphertext: Data, key: Data, iv: Data, cipher: Cipher) -> Data? {
        var output = Data(count: ciphertext.count + cipher.blockSize)
        let capacity = output.count
        var produced = 0
        let status = output.withUnsafeMutableBytes { out in
            ciphertext.withUnsafeBytes { input in
                key.withUnsafeBytes { keyBytes in
                    iv.withUnsafeBytes { ivBytes in
                        CCCrypt(
                            CCOperation(kCCDecrypt), cipher.algorithm, CCOptions(kCCOptionPKCS7Padding),
                            keyBytes.baseAddress, key.count, ivBytes.baseAddress,
                            input.baseAddress, ciphertext.count, out.baseAddress, capacity, &produced
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        return output.prefix(produced)
    }

    private static func hexData(_ hex: String) -> Data? {
        guard hex.count.isMultiple(of: 2) else { return nil }
        var data = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        return data
    }
}
