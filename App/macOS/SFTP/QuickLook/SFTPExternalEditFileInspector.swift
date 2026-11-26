import CryptoKit
import Darwin
import Foundation
import SSHMonCore

enum SFTPExternalEditFileInspector {
    static let streamChunkBytes = 256 * 1_024

    static func inspectFile(
        at path: String,
        maxBytes: UInt64,
        expectedUID: uid_t = getuid()
    ) throws -> (byteCount: UInt64, sha256Hex: String) {
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else {
            let err = errno
            if err == ELOOP {
                throw SFTPStagingSecurityError.insecureStagedFile("暂存路径不是普通文件（拒绝符号链接）")
            }
            if err == ENOENT {
                throw POSIXError(.ENOENT)
            }
            throw SFTPStagingSecurityError.insecureStagedFile("无法打开暂存文件：\(String(cString: strerror(err)))")
        }
        defer { Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            throw SFTPStagingSecurityError.insecureStagedFile("无法读取暂存文件状态")
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw SFTPStagingSecurityError.insecureStagedFile("暂存路径不是普通文件（拒绝符号链接）")
        }
        guard st.st_uid == expectedUID else {
            throw SFTPStagingSecurityError.insecureStagedFile("暂存文件所有者不匹配")
        }
        let statBytes = UInt64(max(0, st.st_size))
        if statBytes > maxBytes {
            throw SFTPError.fileTooLargeForEditor(maxBytes)
        }

        let buffer = UnsafeMutableRawPointer.allocate(byteCount: streamChunkBytes, alignment: 16)
        defer { buffer.deallocate() }

        var hasher = SHA256()
        var totalBytes: UInt64 = 0
        while true {
            try Task.checkCancellation()
            var bytesRead = 0
            while true {
                bytesRead = Darwin.read(fd, buffer, streamChunkBytes)
                if bytesRead < 0 && errno == EINTR {
                    continue
                }
                break
            }
            if bytesRead < 0 {
                throw SFTPStagingSecurityError.insecureStagedFile("读取暂存文件失败：\(String(cString: strerror(errno)))")
            }
            if bytesRead == 0 {
                break
            }
            totalBytes += UInt64(bytesRead)
            if totalBytes > maxBytes {
                throw SFTPError.fileTooLargeForEditor(maxBytes)
            }
            hasher.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: bytesRead))
        }

        let sha256Hex = SFTPSecureStaging.hexString(of: hasher.finalize())
        return (byteCount: totalBytes, sha256Hex: sha256Hex)
    }

    static func readVerifiedData(
        at path: String,
        maxBytes: UInt64,
        expectedUID: uid_t = getuid()
    ) throws -> Data {
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else {
            let err = errno
            if err == ELOOP {
                throw SFTPStagingSecurityError.insecureStagedFile("暂存路径不是普通文件（拒绝符号链接）")
            }
            if err == ENOENT {
                throw POSIXError(.ENOENT)
            }
            throw SFTPStagingSecurityError.insecureStagedFile("无法打开暂存文件：\(String(cString: strerror(err)))")
        }
        defer { Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            throw SFTPStagingSecurityError.insecureStagedFile("无法读取暂存文件状态")
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw SFTPStagingSecurityError.insecureStagedFile("暂存路径不是普通文件（拒绝符号链接）")
        }
        guard st.st_uid == expectedUID else {
            throw SFTPStagingSecurityError.insecureStagedFile("暂存文件所有者不匹配")
        }
        let statBytes = UInt64(max(0, st.st_size))
        if statBytes > maxBytes {
            throw SFTPError.fileTooLargeForEditor(maxBytes)
        }

        var result = Data()
        result.reserveCapacity(Int(min(statBytes, maxBytes)))
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: streamChunkBytes, alignment: 16)
        defer { buffer.deallocate() }

        var totalBytes: UInt64 = 0
        while true {
            try Task.checkCancellation()
            var bytesRead = 0
            while true {
                bytesRead = Darwin.read(fd, buffer, streamChunkBytes)
                if bytesRead < 0 && errno == EINTR {
                    continue
                }
                break
            }
            if bytesRead < 0 {
                throw SFTPStagingSecurityError.insecureStagedFile("读取暂存文件失败：\(String(cString: strerror(errno)))")
            }
            if bytesRead == 0 {
                break
            }
            totalBytes += UInt64(bytesRead)
            if totalBytes > maxBytes {
                throw SFTPError.fileTooLargeForEditor(maxBytes)
            }
            result.append(buffer.assumingMemoryBound(to: UInt8.self), count: bytesRead)
        }

        return result
    }
}
