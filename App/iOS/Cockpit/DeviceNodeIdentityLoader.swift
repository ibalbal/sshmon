import CryptoKit
import Darwin
import Foundation

/// Registered Go `airtty-netd` Ed25519 node identity loaded from `<stateDir>/identity.json`.
public struct RegisteredNodeIdentity: Sendable {
    public let nodeID: String
    public let privateKey: Curve25519.Signing.PrivateKey

    public var publicKey: Curve25519.Signing.PublicKey {
        privateKey.publicKey
    }
}

public enum DeviceIdentityLoadError: Error, LocalizedError, Equatable, Sendable {
    case fileMissing
    case unsafeFileType
    case fileTooLarge
    case unreadable(Int32)
    case malformedJSON
    case missingPrivateKey
    case invalidPrivateKeyEncoding
    case invalidPrivateKeyLength(Int)
    case publicKeyMismatch

    public var errorDescription: String? {
        switch self {
        case .fileMissing:
            return "未找到已注册的本机 Ed25519 节点身份（identity.json），请重新登录或唤醒组网引擎后再审批。"
        case .unsafeFileType:
            return "节点身份文件类型不安全（拒绝符号链接或非常规文件）。"
        case .fileTooLarge:
            return "节点身份文件体积超出安全上限（64 KiB）。"
        case .unreadable(let code):
            return "读取节点身份文件失败（errno \(code)）。"
        case .malformedJSON:
            return "节点身份文件 JSON 格式无效。"
        case .missingPrivateKey:
            return "节点身份文件缺少 Ed25519 私钥字段。"
        case .invalidPrivateKeyEncoding:
            return "节点身份 Ed25519 私钥 Base64 编码无效。"
        case .invalidPrivateKeyLength(let len):
            return "节点身份 Ed25519 私钥长度无效（期望 32 或 64 字节，实际 \(len) 字节）。"
        case .publicKeyMismatch:
            return "节点身份 Ed25519 公私钥校验不一致，已拒绝签名。"
        }
    }
}

/// Safely reads Go `netd`'s `<stateDir>/identity.json` via `O_NOFOLLOW` + regular-file `fstat`
/// + bounded read (`<= 64 KiB`) so iOS approval signatures match the node's registered server public key.
public enum DeviceNodeIdentityLoader {
    public static let fileName = "identity.json"
    public static let maxIdentityFileBytes = 64 * 1024

    private struct PersistedIdentityJSON: Decodable {
        var nodeId: String?
        var privateKey: String?
        var publicKey: String?
    }

    public static func loadRegisteredIdentity(
        from stateDirectory: URL = MobileBridgeClient.defaultStateDirectoryURL()
    ) throws -> RegisteredNodeIdentity {
        let path = stateDirectory.appendingPathComponent(fileName).path
        let rawData = try readRegularFileNoFollow(path: path, maxBytes: maxIdentityFileBytes)

        let decoded: PersistedIdentityJSON
        do {
            decoded = try JSONDecoder().decode(PersistedIdentityJSON.self, from: rawData)
        } catch {
            throw DeviceIdentityLoadError.malformedJSON
        }

        let privB64 = (decoded.privateKey ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !privB64.isEmpty else {
            throw DeviceIdentityLoadError.missingPrivateKey
        }
        guard let privRaw = ApprovalDecisionSigner.decodeFlexibleBase64(privB64) else {
            throw DeviceIdentityLoadError.invalidPrivateKeyEncoding
        }

        let signingKey: Curve25519.Signing.PrivateKey
        switch privRaw.count {
        case 64:
            let seed = Data(privRaw.prefix(32))
            let embeddedPub = Data(privRaw.suffix(32))
            let candidate = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
            guard candidate.publicKey.rawRepresentation == embeddedPub else {
                throw DeviceIdentityLoadError.publicKeyMismatch
            }
            signingKey = candidate
        case 32:
            signingKey = try Curve25519.Signing.PrivateKey(rawRepresentation: privRaw)
        default:
            throw DeviceIdentityLoadError.invalidPrivateKeyLength(privRaw.count)
        }

        if let pubB64 = decoded.publicKey?.trimmingCharacters(in: .whitespacesAndNewlines), !pubB64.isEmpty {
            guard let expectedPub = ApprovalDecisionSigner.decodeFlexibleBase64(pubB64),
                  expectedPub.count == 32,
                  expectedPub == signingKey.publicKey.rawRepresentation else {
                throw DeviceIdentityLoadError.publicKeyMismatch
            }
        }

        let trimmedNodeID = (decoded.nodeId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return RegisteredNodeIdentity(nodeID: trimmedNodeID, privateKey: signingKey)
    }

    /// Reads a regular file atomically without following symlinks (`O_RDONLY | O_NOFOLLOW` + `fstat`).
    static func readRegularFileNoFollow(path: String, maxBytes: Int) throws -> Data {
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            let err = errno
            if err == ENOENT { throw DeviceIdentityLoadError.fileMissing }
            if err == ELOOP { throw DeviceIdentityLoadError.unsafeFileType }
            throw DeviceIdentityLoadError.unreadable(err)
        }
        defer { _ = Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            throw DeviceIdentityLoadError.unreadable(errno)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw DeviceIdentityLoadError.unsafeFileType
        }
        guard st.st_size >= 0 && st.st_size <= Int64(maxBytes) else {
            throw DeviceIdentityLoadError.fileTooLarge
        }

        var output = Data()
        output.reserveCapacity(min(Int(st.st_size), maxBytes))
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n > 0 {
                if output.count + n > maxBytes {
                    throw DeviceIdentityLoadError.fileTooLarge
                }
                output.append(contentsOf: buf[0..<n])
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                throw DeviceIdentityLoadError.unreadable(errno)
            }
        }
        return output
    }
}
