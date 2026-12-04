#if os(macOS)
import CryptoKit
import Foundation
@preconcurrency import Security
import SSHMonCore

extension SSHEphemeralAgentServer {
    // MARK: - In-Memory OpenSSH Private Key Parser (`openssh-key-v1`: Ed25519, ECDSA P-256/384/521, RSA)

    static func parseInMemoryOpenSSHKey(pem: String) throws -> AgentIdentityEntry {
        guard let body = extractPEMBody(pem: pem, header: "OPENSSH PRIVATE KEY") else {
            throw SSHError.localPreparationFailed("系统 OpenSSH 内存代理当前需要标准 OpenSSH 格式未加密私钥，或请切换为内建 Native 引擎。")
        }
        let magic = Data("openssh-key-v1\0".utf8)
        guard body.starts(with: magic) else {
            throw SSHError.localPreparationFailed("OpenSSH 私钥头部格式无效。")
        }
        var cursor = magic.count
        guard let cipherNameData = readSSHBytes(from: body, cursor: &cursor),
              let kdfNameData = readSSHBytes(from: body, cursor: &cursor),
              let _ = readSSHBytes(from: body, cursor: &cursor),
              let numKeys = readUInt32(from: body, cursor: &cursor),
              numKeys >= 1,
              let pubKeyBlob = readSSHBytes(from: body, cursor: &cursor),
              let privSection = readSSHBytes(from: body, cursor: &cursor) else {
            throw SSHError.localPreparationFailed("无法解析 OpenSSH 私钥结构。")
        }

        let cipherName = String(decoding: cipherNameData, as: UTF8.self)
        let kdfName = String(decoding: kdfNameData, as: UTF8.self)
        guard cipherName == "none", kdfName == "none" else {
            throw SSHError.localPreparationFailed("钥匙串中的加密私钥请使用内建 Native SSH 引擎（零磁盘解密与口令托管）。")
        }

        var privCursor = 0
        guard let check1 = readUInt32(from: privSection, cursor: &privCursor),
              let check2 = readUInt32(from: privSection, cursor: &privCursor),
              check1 == check2,
              let keyTypeData = readSSHBytes(from: privSection, cursor: &privCursor) else {
            throw SSHError.localPreparationFailed("OpenSSH 私钥校验值不匹配。")
        }
        let keyType = String(decoding: keyTypeData, as: UTF8.self)

        switch keyType {
        case "ssh-ed25519":
            guard let _ = readSSHBytes(from: privSection, cursor: &privCursor),
                  let privPub64 = readSSHBytes(from: privSection, cursor: &privCursor),
                  privPub64.count == 64,
                  let commentData = readSSHBytes(from: privSection, cursor: &privCursor) else {
                throw SSHError.localPreparationFailed("Ed25519 私钥字段损坏。")
            }
            let seed32 = Data(privPub64.prefix(32))
            let privKey = try Curve25519.Signing.PrivateKey(rawRepresentation: seed32)
            let comment = String(decoding: commentData, as: UTF8.self)
            return AgentIdentityEntry(
                advertisedKeyBlob: pubKeyBlob,
                rawPublicKeyBlob: pubKeyBlob,
                comment: comment,
                sign: { data, _ in
                    let rawSig = try privKey.signature(for: data)
                    var out = Data()
                    SecureEnclaveKeyManager.appendSSHString(Data("ssh-ed25519".utf8), to: &out)
                    SecureEnclaveKeyManager.appendSSHString(rawSig, to: &out)
                    return out
                }
            )

        case "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521":
            guard let _ = readSSHBytes(from: privSection, cursor: &privCursor),
                  let _ = readSSHBytes(from: privSection, cursor: &privCursor),
                  let scalarMPInt = readSSHBytes(from: privSection, cursor: &privCursor),
                  let commentData = readSSHBytes(from: privSection, cursor: &privCursor) else {
                throw SSHError.localPreparationFailed("ECDSA 私钥字段损坏。")
            }
            let comment = String(decoding: commentData, as: UTF8.self)
            let scalarSize = keyType.hasSuffix("256") ? 32 : (keyType.hasSuffix("384") ? 48 : 66)
            let scalarFixed = try fixedWidthScalar(fromMPInt: scalarMPInt, byteCount: scalarSize)

            if scalarSize == 32 {
                let pk = try P256.Signing.PrivateKey(rawRepresentation: scalarFixed)
                return AgentIdentityEntry(
                    advertisedKeyBlob: pubKeyBlob,
                    rawPublicKeyBlob: pubKeyBlob,
                    comment: comment,
                    sign: { data, _ in
                        let raw = try pk.signature(for: data).rawRepresentation
                        return try SecureEnclaveKeyManager.encodeOpenSSHECDSAP256Signature(rawP1363: raw)
                    }
                )
            } else if scalarSize == 48 {
                let pk = try P384.Signing.PrivateKey(rawRepresentation: scalarFixed)
                return AgentIdentityEntry(
                    advertisedKeyBlob: pubKeyBlob,
                    rawPublicKeyBlob: pubKeyBlob,
                    comment: comment,
                    sign: { data, _ in
                        let raw = try pk.signature(for: data).rawRepresentation
                        return encodeECDSAWireSignature(format: "ecdsa-sha2-nistp384", rawP1363: raw, halfLen: 48)
                    }
                )
            } else {
                let pk = try P521.Signing.PrivateKey(rawRepresentation: scalarFixed)
                return AgentIdentityEntry(
                    advertisedKeyBlob: pubKeyBlob,
                    rawPublicKeyBlob: pubKeyBlob,
                    comment: comment,
                    sign: { data, _ in
                        let raw = try pk.signature(for: data).rawRepresentation
                        return encodeECDSAWireSignature(format: "ecdsa-sha2-nistp521", rawP1363: raw, halfLen: 66)
                    }
                )
            }

        case "ssh-rsa":
            guard let n = readSSHBytes(from: privSection, cursor: &privCursor),
                  let e = readSSHBytes(from: privSection, cursor: &privCursor),
                  let d = readSSHBytes(from: privSection, cursor: &privCursor),
                  let iqmp = readSSHBytes(from: privSection, cursor: &privCursor),
                  let p = readSSHBytes(from: privSection, cursor: &privCursor),
                  let q = readSSHBytes(from: privSection, cursor: &privCursor),
                  let commentData = readSSHBytes(from: privSection, cursor: &privCursor) else {
                throw SSHError.localPreparationFailed("RSA 私钥字段损坏。")
            }
            let pkcs1DER = encodeRSAPKCS1PrivateKeyDER(n: n, e: e, d: d, p: p, q: q, iqmp: iqmp)
            let attrs: [String: Any] = [
                kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
                kSecAttrKeyClass as String: kSecAttrKeyClassPrivate
            ]
            var secErr: Unmanaged<CFError>?
            guard let secKey = SecKeyCreateWithData(pkcs1DER as CFData, attrs as CFDictionary, &secErr) else {
                throw SSHError.localPreparationFailed("无法加载内存 RSA 私钥。")
            }
            let comment = String(decoding: commentData, as: UTF8.self)
            return AgentIdentityEntry(
                advertisedKeyBlob: pubKeyBlob,
                rawPublicKeyBlob: pubKeyBlob,
                comment: comment,
                sign: { data, flags in
                    let (algo, wireFormat): (SecKeyAlgorithm, String)
                    if (flags & rsaSha2512Flag) != 0 {
                        algo = .rsaSignatureMessagePKCS1v15SHA512
                        wireFormat = "rsa-sha2-512"
                    } else if (flags & rsaSha2256Flag) != 0 {
                        algo = .rsaSignatureMessagePKCS1v15SHA256
                        wireFormat = "rsa-sha2-256"
                    } else {
                        algo = .rsaSignatureMessagePKCS1v15SHA1
                        wireFormat = "ssh-rsa"
                    }
                    var signErr: Unmanaged<CFError>?
                    guard let sig = SecKeyCreateSignature(secKey, algo, data as CFData, &signErr) as Data? else {
                        throw SSHError.authenticationFailed
                    }
                    var out = Data()
                    SecureEnclaveKeyManager.appendSSHString(Data(wireFormat.utf8), to: &out)
                    SecureEnclaveKeyManager.appendSSHString(sig, to: &out)
                    return out
                }
            )

        default:
            throw SSHError.localPreparationFailed("不支持的内存私钥算法：\(keyType)")
        }
    }

    // MARK: - Wire & ASN.1 Helpers

    static func resolveEffectiveConfiguration(_ cfg: SSHConnectionConfiguration) -> SSHConnectionConfiguration {
        guard let identity = cfg.identityProfile ?? cfg.identityID.flatMap({ SSHIdentityRegistry.shared.profile(for: $0) }) else {
            return cfg
        }
        var copy = cfg
        copy.identityProfile = identity
        if (copy.identityFile?.isEmpty ?? true) && !identity.privateKeyPath.isEmpty {
            copy.identityFile = identity.privateKeyPath
        }
        if copy.privateKeyBookmarkBase64 == nil { copy.privateKeyBookmarkBase64 = identity.privateKeyBookmarkBase64 }
        if copy.certificatePath == nil { copy.certificatePath = identity.certificatePath }
        if copy.certificateBookmarkBase64 == nil { copy.certificateBookmarkBase64 = identity.certificateBookmarkBase64 }
        return copy
    }

    static func decodeAuthorizedKeyBlob(_ line: String) -> Data? {
        let parts = line.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard parts.count >= 2 else { return nil }
        return Data(base64Encoded: String(parts[1]))
    }

    private static func extractPEMBody(pem: String, header: String) -> Data? {
        let beginMarker = "-----BEGIN \(header)-----"
        let endMarker = "-----END \(header)-----"
        guard let beginRange = pem.range(of: beginMarker),
              let endRange = pem.range(of: endMarker, range: beginRange.upperBound..<pem.endIndex) else {
            return nil
        }
        let b64 = pem[beginRange.upperBound..<endRange.lowerBound]
            .components(separatedBy: .whitespacesAndNewlines)
            .joined()
        return Data(base64Encoded: b64)
    }

    private static func fixedWidthScalar(fromMPInt raw: Data, byteCount: Int) throws -> Data {
        var trimmed = Array(raw)
        while trimmed.count > byteCount && trimmed.first == 0 { trimmed.removeFirst() }
        guard trimmed.count <= byteCount else {
            throw SSHError.localPreparationFailed("ECDSA 标量长度无效。")
        }
        if trimmed.count < byteCount {
            trimmed = Array(repeating: 0, count: byteCount - trimmed.count) + trimmed
        }
        return Data(trimmed)
    }

    private static func encodeECDSAWireSignature(format: String, rawP1363: Data, halfLen: Int) -> Data {
        var inner = Data()
        SecureEnclaveKeyManager.appendSSHMPInt(rawP1363.prefix(halfLen), to: &inner)
        SecureEnclaveKeyManager.appendSSHMPInt(rawP1363.suffix(halfLen), to: &inner)
        var outer = Data()
        SecureEnclaveKeyManager.appendSSHString(Data(format.utf8), to: &outer)
        SecureEnclaveKeyManager.appendSSHString(inner, to: &outer)
        return outer
    }

    private static func encodeRSAPKCS1PrivateKeyDER(n: Data, e: Data, d: Data, p: Data, q: Data, iqmp: Data) -> Data {
        let dmp1 = bigUIntMod(d, subOne(p))
        let dmq1 = bigUIntMod(d, subOne(q))
        var seq = Data()
        for item in [Data([0]), n, e, d, p, q, dmp1, dmq1, iqmp] {
            seq.append(derInteger(item))
        }
        return derTag(0x30, content: seq)
    }

    private static func derInteger(_ rawMPInt: Data) -> Data {
        var bytes = Array(rawMPInt)
        while bytes.count > 1 && bytes[0] == 0 && (bytes[1] & 0x80) == 0 { bytes.removeFirst() }
        if bytes.isEmpty { bytes = [0] }
        if (bytes[0] & 0x80) != 0 { bytes.insert(0, at: 0) }
        return derTag(0x02, content: Data(bytes))
    }

    private static func derTag(_ tag: UInt8, content: Data) -> Data {
        var out = Data([tag])
        let len = content.count
        if len < 0x80 {
            out.append(UInt8(len))
        } else {
            var lenBytes: [UInt8] = [], rem = len
            while rem > 0 { lenBytes.insert(UInt8(rem & 0xFF), at: 0); rem >>= 8 }
            out.append(0x80 | UInt8(lenBytes.count))
            out.append(contentsOf: lenBytes)
        }
        out.append(content)
        return out
    }

    private static func subOne(_ raw: Data) -> [UInt8] {
        var b = Array(raw)
        while b.count > 1 && b.first == 0 { b.removeFirst() }
        for i in stride(from: b.count - 1, through: 0, by: -1) {
            if b[i] > 0 { b[i] -= 1; break }
            b[i] = 0xFF
        }
        return b
    }

    private static func bigUIntMod(_ dividendRaw: Data, _ divisorRaw: [UInt8]) -> Data {
        var divisor = divisorRaw
        while divisor.count > 1 && divisor.first == 0 { divisor.removeFirst() }
        guard !divisor.isEmpty, divisor != [0] else { return Data([0]) }
        var rem: [UInt8] = []
        for byte in dividendRaw {
            for bit in stride(from: 7, through: 0, by: -1) {
                var carry = UInt16((byte >> bit) & 1)
                for i in stride(from: rem.count - 1, through: 0, by: -1) {
                    let v = (UInt16(rem[i]) << 1) | carry
                    rem[i] = UInt8(v & 0xFF); carry = v >> 8
                }
                if carry > 0 { rem.insert(UInt8(carry), at: 0) }
                while rem.count > 1 && rem.first == 0 { rem.removeFirst() }
                if compareBigUInt(rem, divisor) >= 0 { rem = subtractBigUInt(rem, divisor) }
            }
        }
        return Data(rem.isEmpty ? [0] : rem)
    }

    private static func compareBigUInt(_ a: [UInt8], _ b: [UInt8]) -> Int {
        if a.count != b.count { return a.count < b.count ? -1 : 1 }
        for (x, y) in zip(a, b) where x != y { return x < y ? -1 : 1 }
        return 0
    }

    private static func subtractBigUInt(_ a: [UInt8], _ b: [UInt8]) -> [UInt8] {
        var out = a, borrow = 0
        let diff = a.count - b.count
        for i in stride(from: a.count - 1, through: 0, by: -1) {
            let bv = i >= diff ? Int(b[i - diff]) : 0
            var v = Int(out[i]) - bv - borrow
            if v < 0 { v += 256; borrow = 1 } else { borrow = 0 }
            out[i] = UInt8(v)
        }
        while out.count > 1 && out.first == 0 { out.removeFirst() }
        return out
    }

    static func appendUInt32(_ value: UInt32, to out: inout Data) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { out.append(contentsOf: $0) }
    }

    static func readUInt32(from data: Data, cursor: inout Int) -> UInt32? {
        guard cursor + 4 <= data.count else { return nil }
        let b0 = UInt32(data[data.startIndex + cursor])
        let b1 = UInt32(data[data.startIndex + cursor + 1])
        let b2 = UInt32(data[data.startIndex + cursor + 2])
        let b3 = UInt32(data[data.startIndex + cursor + 3])
        cursor += 4
        return (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
    }

    static func readSSHBytes(from data: Data, cursor: inout Int) -> Data? {
        guard let len = readUInt32(from: data, cursor: &cursor),
              len <= 256 * 1024,
              cursor + Int(len) <= data.count else {
            return nil
        }
        let slice = data.subdata(in: (data.startIndex + cursor)..<(data.startIndex + cursor + Int(len)))
        cursor += Int(len)
        return slice
    }
}
#endif
