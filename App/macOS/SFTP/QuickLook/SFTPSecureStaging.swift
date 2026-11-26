import CryptoKit
import Darwin
import Foundation

enum SFTPSecureStaging {
    static func ensureSecureDirectoryChain(
        root: URL,
        components: [String],
        expectedUID: uid_t = getuid()
    ) throws -> URL {
        try createOrVerifyDirectory(at: root, expectedUID: expectedUID)
        var current = root
        for component in components {
            guard !component.isEmpty,
                  component != ".",
                  component != "..",
                  !component.contains("/"),
                  !component.contains("\0") else {
                throw SFTPStagingSecurityError.insecureStagingDirectory("目录组件非法")
            }
            current = current.appendingPathComponent(component, isDirectory: true)
            try createOrVerifyDirectory(at: current, expectedUID: expectedUID)
        }
        return current
    }

    static func createOrVerifyDirectory(at url: URL, expectedUID: uid_t = getuid()) throws {
        let path = url.path
        var st = stat()
        if lstat(path, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFDIR else {
                throw SFTPStagingSecurityError.insecureStagingDirectory("路径不是普通目录或存在符号链接（\(url.lastPathComponent)）")
            }
            guard st.st_uid == expectedUID else {
                throw SFTPStagingSecurityError.insecureStagingDirectory("目录所有者与当前用户不匹配（\(url.lastPathComponent)）")
            }
            guard Darwin.chmod(path, mode_t(0o700)) == 0 else {
                throw SFTPStagingSecurityError.insecureStagingDirectory("无法设置 0700 目录权限（\(url.lastPathComponent)）")
            }
        } else {
            guard errno == ENOENT else {
                let errText = String(cString: strerror(errno))
                throw SFTPStagingSecurityError.insecureStagingDirectory("无法检查目录状态：\(errText)")
            }
            if Darwin.mkdir(path, mode_t(0o700)) != 0 && errno != EEXIST {
                let errText = String(cString: strerror(errno))
                throw SFTPStagingSecurityError.insecureStagingDirectory("无法创建安全暂存目录：\(errText)")
            }
            guard Darwin.chmod(path, mode_t(0o700)) == 0 else {
                throw SFTPStagingSecurityError.insecureStagingDirectory("无法设置 0700 目录权限（\(url.lastPathComponent)）")
            }
        }

        var verified = stat()
        guard lstat(path, &verified) == 0,
              (verified.st_mode & S_IFMT) == S_IFDIR,
              verified.st_uid == expectedUID,
              (verified.st_mode & 0o777) == 0o700 else {
            throw SFTPStagingSecurityError.insecureStagingDirectory("安全暂存目录权限或属主复核未通过（\(url.lastPathComponent)）")
        }
    }

    @discardableResult
    static func verifyRegularFile(at url: URL, expectedUID: uid_t = getuid()) throws -> stat {
        var st = stat()
        guard lstat(url.path, &st) == 0 else {
            throw SFTPStagingSecurityError.insecureStagedFile("暂存文件不存在")
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw SFTPStagingSecurityError.insecureStagedFile("暂存路径不是普通文件（拒绝符号链接）")
        }
        guard st.st_uid == expectedUID else {
            throw SFTPStagingSecurityError.insecureStagedFile("暂存文件所有者不匹配")
        }
        return st
    }

    static func sha256Hex(of data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return hexString(of: digest)
    }

    static func hexString(of digest: SHA256.Digest) -> String {
        let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)
        var hexBytes: [UInt8] = []
        hexBytes.reserveCapacity(64)
        for byte in digest {
            hexBytes.append(hexDigits[Int(byte >> 4)])
            hexBytes.append(hexDigits[Int(byte & 0x0f)])
        }
        return String(decoding: hexBytes, as: UTF8.self)
    }
}
