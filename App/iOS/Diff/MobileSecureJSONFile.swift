import CryptoKit
import Darwin
import Foundation

/// Minimal owner-only (`0o600`) atomic file IO shared by diff review comments and snippet sync state:
/// `O_CREAT | O_EXCL | O_NOFOLLOW` temp file, `fsync`, then `rename(2)` inside a `0o700` parent directory.
enum MobileSecureJSONFile {
    enum IOError: Error, Equatable {
        case unsafeParentDirectory
        case payloadTooLarge
        case openFailed(Int32)
        case writeFailed(Int32)
        case syncFailed(Int32)
        case renameFailed(Int32)
    }

    static let defaultMaxBytes = 4 * 1024 * 1024

    /// Application Support sub-directory (created lazily with `0o700`).
    static func applicationSupportDirectory(named component: String) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent(component, isDirectory: true)
    }

    static func write(_ data: Data, to fileURL: URL, maxBytes: Int = defaultMaxBytes) throws {
        guard data.count <= maxBytes else { throw IOError.payloadTooLarge }
        let parent = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: parent,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: 0o700)]
        )
        var parentStat = stat()
        guard Darwin.lstat(parent.path, &parentStat) == 0, (parentStat.st_mode & S_IFMT) == S_IFDIR else {
            throw IOError.unsafeParentDirectory
        }

        let tmpPath = parent.appendingPathComponent(".\(fileURL.lastPathComponent).tmp.\(UUID().uuidString)").path
        let fd = Darwin.open(tmpPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw IOError.openFailed(errno) }
        var fdOpen = true
        var renamed = false
        defer {
            if fdOpen { _ = Darwin.close(fd) }
            if !renamed { _ = Darwin.unlink(tmpPath) }
        }
        guard Darwin.fchmod(fd, 0o600) == 0 else { throw IOError.writeFailed(errno) }
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if n > 0 {
                    written += n
                } else if errno != EINTR {
                    throw IOError.writeFailed(errno)
                }
            }
        }
        guard Darwin.fsync(fd) == 0 else { throw IOError.syncFailed(errno) }
        _ = Darwin.close(fd)
        fdOpen = false
        try FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: tmpPath
        )
        guard Darwin.rename(tmpPath, fileURL.path) == 0 else { throw IOError.renameFailed(errno) }
        renamed = true
    }

    /// Reads a regular file without following symlinks; returns `nil` when missing, unsafe, or oversized.
    static func read(_ fileURL: URL, maxBytes: Int = defaultMaxBytes) -> Data? {
        var parentStat = stat()
        guard Darwin.lstat(fileURL.deletingLastPathComponent().path, &parentStat) == 0,
              (parentStat.st_mode & S_IFMT) == S_IFDIR else { return nil }
        let fd = Darwin.open(fileURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { _ = Darwin.close(fd) }
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size <= off_t(maxBytes) else {
            return nil
        }
        var out = Data(count: Int(st.st_size))
        let ok: Bool = out.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return raw.count == 0 }
            var readTotal = 0
            while readTotal < raw.count {
                let n = Darwin.read(fd, base.advanced(by: readTotal), raw.count - readTotal)
                if n > 0 {
                    readTotal += n
                } else if n == 0 {
                    break
                } else if errno != EINTR {
                    return false
                }
            }
            return readTotal == raw.count
        }
        return ok ? out : nil
    }

    /// Hex SHA-256 prefix used to derive non-identifying per-account / per-workspace file names.
    static func stableFileStem(_ raw: String) -> String {
        SHA256.hash(data: Data(raw.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }
}
