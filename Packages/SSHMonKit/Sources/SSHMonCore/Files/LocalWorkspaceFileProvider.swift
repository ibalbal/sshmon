import Darwin
import Foundation

/// Pure local `FileManager` + POSIX implementation of `WorkspaceFileProvider` with a
/// canonical symlink-aware root jail and `O_NOFOLLOW`/`O_EXCL` TOCTOU protections.
public struct LocalWorkspaceFileProvider: WorkspaceFileProvider, Sendable {
    public let scope: WorkspaceFileScope
    public let workspaceRoot: String
    public let isLockedToRoot: Bool

    public init(rootPath: String, isLockedToRoot: Bool = true) {
        let canonical = LocalWorkspacePathJail.canonicalizeExistingOrLexical(rootPath)
        self.workspaceRoot = canonical
        self.isLockedToRoot = isLockedToRoot
        self.scope = .local(rootPath: canonical)
    }

    public init(rootURL: URL, isLockedToRoot: Bool = true) {
        self.init(rootPath: rootURL.path, isLockedToRoot: isLockedToRoot)
    }

    public static func isPath(_ candidate: String, insideCanonicalRoot root: String) -> Bool {
        LocalWorkspacePathJail.isPath(candidate, insideCanonicalRoot: root)
    }

    private func currentCanonicalRoot() -> String {
        LocalWorkspacePathJail.canonicalizeExistingOrLexical(workspaceRoot)
    }

    public func canonicalizePath(_ rawPath: String, followLeafSymlink: Bool = true) throws -> String {
        try LocalWorkspacePathJail.resolve(
            rawPath: rawPath,
            canonicalRoot: currentCanonicalRoot(),
            isLockedToRoot: isLockedToRoot,
            followLeafSymlink: followLeafSymlink
        )
    }

    // MARK: - WorkspaceFileProvider

    public func resolvePath(_ path: String) async throws -> String {
        try canonicalizePath(path, followLeafSymlink: true)
    }

    public func stat(_ path: String, followSymlinks: Bool) async throws -> WorkspaceFileEntry {
        let resolved = try canonicalizePath(path, followLeafSymlink: followSymlinks)
        let res = LocalWorkspacePathJail.posixStat(resolved, followSymlinks: followSymlinks)
        guard res.status == 0 else {
            if res.errNo == ENOENT { throw WorkspaceFileProviderError.notFound(path) }
            throw WorkspaceFileProviderError.ioFailure(String(cString: strerror(res.errNo)))
        }
        return makeEntry(
            name: resolved == "/" ? "/" : (resolved as NSString).lastPathComponent,
            path: resolved,
            statInfo: res.info,
            canonicalRoot: currentCanonicalRoot()
        )
    }

    public func listDirectory(_ path: String) async throws -> [WorkspaceFileEntry] {
        try Task.checkCancellation()
        let dirPath = try canonicalizePath(path, followLeafSymlink: true)
        let dirRes = LocalWorkspacePathJail.posixStat(dirPath, followSymlinks: false)
        guard dirRes.status == 0 else {
            if dirRes.errNo == ENOENT { throw WorkspaceFileProviderError.notFound(path) }
            throw WorkspaceFileProviderError.ioFailure(String(cString: strerror(dirRes.errNo)))
        }
        guard (dirRes.info.st_mode & S_IFMT) == S_IFDIR else {
            throw WorkspaceFileProviderError.notADirectory(path)
        }
        let childNames: [String]
        do {
            childNames = try FileManager.default.contentsOfDirectory(atPath: dirPath)
        } catch {
            throw WorkspaceFileProviderError.ioFailure(error.localizedDescription)
        }
        let root = currentCanonicalRoot()
        var entries: [WorkspaceFileEntry] = []
        entries.reserveCapacity(childNames.count)
        for name in childNames.sorted() {
            guard SFTPStreamClient.isSafeListingName(name) else { continue }
            let childPath = dirPath == "/" ? "/\(name)" : "\(dirPath)/\(name)"
            let childRes = LocalWorkspacePathJail.posixStat(childPath, followSymlinks: false)
            guard childRes.status == 0 else { continue }
            entries.append(makeEntry(name: name, path: childPath, statInfo: childRes.info, canonicalRoot: root))
        }
        return entries
    }

    public func readData(_ path: String, maxBytes: UInt64) async throws -> Data {
        try Task.checkCancellation()
        let resolved = try canonicalizePath(path, followLeafSymlink: true)
        return try readRegularFileBounded(atPath: resolved, requestedPath: path, maxBytes: maxBytes).data
    }

    public func readText(_ path: String, maxBytes: UInt64) async throws -> (text: String, permissions: UInt32?) {
        try Task.checkCancellation()
        let resolved = try canonicalizePath(path, followLeafSymlink: true)
        let result = try readRegularFileBounded(atPath: resolved, requestedPath: path, maxBytes: maxBytes)
        if result.data.contains(0) {
            throw WorkspaceFileProviderError.binaryFileNotEditable
        }
        guard let decoded = String(data: result.data, encoding: .utf8) else {
            throw WorkspaceFileProviderError.binaryFileNotEditable
        }
        return (decoded, result.permissions)
    }

    public func writeText(_ text: String, to path: String, permissions: UInt32?) async throws {
        try Task.checkCancellation()
        let target = try canonicalizePath(path, followLeafSymlink: false)
        let existing = LocalWorkspacePathJail.posixStat(target, followSymlinks: false)
        var resolvedMode: mode_t = mode_t((permissions ?? 0o644) & 0o7777)
        if existing.status == 0 {
            let fileType = existing.info.st_mode & S_IFMT
            if fileType == S_IFLNK { throw WorkspaceFileProviderError.symlinkRejected(path) }
            if fileType == S_IFDIR { throw WorkspaceFileProviderError.notARegularFile(path) }
            if permissions == nil {
                resolvedMode = mode_t(existing.info.st_mode & 0o777)
            }
        }
        try writeDataAtomically(Data(text.utf8), toPath: target, mode: resolvedMode)
    }

    public func makeDirectory(_ path: String, permissions: UInt32) async throws {
        try Task.checkCancellation()
        let resolved = try canonicalizePath(path, followLeafSymlink: false)
        let existing = LocalWorkspacePathJail.posixStat(resolved, followSymlinks: false)
        if existing.status == 0 {
            let fileType = existing.info.st_mode & S_IFMT
            if fileType == S_IFLNK { throw WorkspaceFileProviderError.symlinkRejected(path) }
            if fileType != S_IFDIR { throw WorkspaceFileProviderError.alreadyExists(path) }
            return
        }
        do {
            try FileManager.default.createDirectory(
                atPath: resolved,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: permissions & 0o7777)]
            )
        } catch {
            throw WorkspaceFileProviderError.ioFailure(error.localizedDescription)
        }
    }

    public func rename(from oldPath: String, to newPath: String, overwrite: Bool) async throws {
        try Task.checkCancellation()
        let root = currentCanonicalRoot()
        let src = try canonicalizePath(oldPath, followLeafSymlink: false)
        let dst = try canonicalizePath(newPath, followLeafSymlink: false)
        if isLockedToRoot && (src == root || dst == root) {
            throw WorkspaceFileProviderError.pathEscapesWorkspaceRoot(requested: src == root ? oldPath : newPath, root: root)
        }
        let srcStat = LocalWorkspacePathJail.posixStat(src, followSymlinks: false)
        guard srcStat.status == 0 else {
            if srcStat.errNo == ENOENT { throw WorkspaceFileProviderError.notFound(oldPath) }
            throw WorkspaceFileProviderError.ioFailure(String(cString: strerror(srcStat.errNo)))
        }
        let dstStat = LocalWorkspacePathJail.posixStat(dst, followSymlinks: false)
        if dstStat.status == 0 {
            guard overwrite else {
                throw WorkspaceFileProviderError.alreadyExists(newPath)
            }
            guard Darwin.rename(src, dst) == 0 else {
                throw WorkspaceFileProviderError.ioFailure(String(cString: strerror(errno)))
            }
            return
        }
        do {
            try FileManager.default.moveItem(atPath: src, toPath: dst)
        } catch {
            throw WorkspaceFileProviderError.ioFailure(error.localizedDescription)
        }
    }

    public func remove(_ path: String, recursive: Bool) async throws {
        try Task.checkCancellation()
        let root = currentCanonicalRoot()
        let target = try canonicalizePath(path, followLeafSymlink: false)
        if isLockedToRoot && target == root {
            throw WorkspaceFileProviderError.pathEscapesWorkspaceRoot(requested: path, root: root)
        }
        let res = LocalWorkspacePathJail.posixStat(target, followSymlinks: false)
        guard res.status == 0 else {
            if res.errNo == ENOENT { throw WorkspaceFileProviderError.notFound(path) }
            throw WorkspaceFileProviderError.ioFailure(String(cString: strerror(res.errNo)))
        }
        if (res.info.st_mode & S_IFMT) == S_IFDIR && !recursive {
            guard Darwin.rmdir(target) == 0 else {
                throw WorkspaceFileProviderError.ioFailure(String(cString: strerror(errno)))
            }
            return
        }
        do {
            try FileManager.default.removeItem(atPath: target)
        } catch {
            throw WorkspaceFileProviderError.ioFailure(error.localizedDescription)
        }
    }

    public func downloadFile(
        from path: String,
        to localDestination: URL,
        allowResume: Bool,
        progress: (@Sendable (UInt64, UInt64?) -> Void)?
    ) async throws {
        _ = allowResume
        let srcPath = try canonicalizePath(path, followLeafSymlink: true)
        try copyRegularFileAtomically(from: URL(fileURLWithPath: srcPath), to: localDestination) { done, total in
            progress?(done, total)
        }
    }

    public func uploadFile(
        from localSource: URL,
        to path: String,
        allowResume: Bool,
        progress: (@Sendable (UInt64, UInt64) -> Void)?
    ) async throws {
        _ = allowResume
        let dstPath = try canonicalizePath(path, followLeafSymlink: false)
        if isSymlink(atPath: dstPath) {
            throw WorkspaceFileProviderError.symlinkRejected(path)
        }
        try copyRegularFileAtomically(from: localSource, to: URL(fileURLWithPath: dstPath), progress: progress)
    }

    // MARK: - TOCTOU-Safe POSIX Helpers

    private func isSymlink(atPath path: String) -> Bool {
        let res = LocalWorkspacePathJail.posixStat(path, followSymlinks: false)
        return res.status == 0 && (res.info.st_mode & S_IFMT) == S_IFLNK
    }

    private func readRegularFileBounded(
        atPath canonicalPath: String,
        requestedPath: String,
        maxBytes: UInt64
    ) throws -> (data: Data, permissions: UInt32) {
        let fd = Darwin.open(canonicalPath, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            let err = errno
            if err == ENOENT { throw WorkspaceFileProviderError.notFound(requestedPath) }
            if err == ELOOP { throw WorkspaceFileProviderError.symlinkRejected(requestedPath) }
            throw WorkspaceFileProviderError.ioFailure(String(cString: strerror(err)))
        }
        defer { Darwin.close(fd) }

        var st = Darwin.stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            throw WorkspaceFileProviderError.ioFailure(String(cString: strerror(errno)))
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw WorkspaceFileProviderError.notARegularFile(requestedPath)
        }
        let initialSize = UInt64(max(0, st.st_size))
        guard initialSize <= maxBytes else {
            throw WorkspaceFileProviderError.fileTooLarge(limit: maxBytes)
        }

        var collected = Data()
        collected.reserveCapacity(Int(min(initialSize, 1_048_576)))
        let chunkCap = 65_536
        var scratch = [UInt8](repeating: 0, count: chunkCap)
        while true {
            try Task.checkCancellation()
            let n = scratch.withUnsafeMutableBytes { buf in
                Darwin.read(fd, buf.baseAddress, chunkCap)
            }
            if n < 0 {
                if errno == EINTR { continue }
                throw WorkspaceFileProviderError.ioFailure(String(cString: strerror(errno)))
            }
            if n == 0 { break }
            if UInt64(collected.count) + UInt64(n) > maxBytes {
                throw WorkspaceFileProviderError.fileTooLarge(limit: maxBytes)
            }
            collected.append(contentsOf: scratch.prefix(n))
        }
        return (collected, UInt32(st.st_mode))
    }

    private func writeDataAtomically(_ data: Data, toPath targetPath: String, mode: mode_t) throws {
        let parent = (targetPath as NSString).deletingLastPathComponent
        let tempPath = (parent.isEmpty ? "/" : parent)
            .appending("/.airtty-tmp-\(UUID().uuidString.prefix(12).lowercased())")
        let fd = Darwin.open(tempPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
        guard fd >= 0 else {
            throw WorkspaceFileProviderError.ioFailure(String(cString: strerror(errno)))
        }
        var fdClosed = false
        do {
            _ = Darwin.fchmod(fd, mode)
            try writeAllBytes(data, toFD: fd)
            let closeRC = Darwin.close(fd)
            fdClosed = true
            guard closeRC == 0 else {
                throw WorkspaceFileProviderError.ioFailure(String(cString: strerror(errno)))
            }
            guard Darwin.rename(tempPath, targetPath) == 0 else {
                throw WorkspaceFileProviderError.ioFailure(String(cString: strerror(errno)))
            }
        } catch {
            if !fdClosed { _ = Darwin.close(fd) }
            _ = Darwin.unlink(tempPath)
            throw error
        }
    }

    private func writeAllBytes(_ data: Data, toFD fd: Int32) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw WorkspaceFileProviderError.ioFailure(String(cString: strerror(errno)))
                }
                written += n
            }
        }
    }

    private func makeEntry(
        name: String,
        path: String,
        statInfo: Darwin.stat,
        canonicalRoot: String
    ) -> WorkspaceFileEntry {
        let mode = statInfo.st_mode
        let fileType = mode & S_IFMT
        let kind: WorkspaceFileEntry.Kind
        var targetIsDir = false
        var size: UInt64? = fileType == S_IFDIR ? nil : UInt64(max(0, statInfo.st_size))

        switch fileType {
        case S_IFDIR:
            kind = .directory
        case S_IFREG:
            kind = .regularFile
        case S_IFLNK:
            kind = .symlink
            if let realTarget = LocalWorkspacePathJail.posixRealpath(path),
               !isLockedToRoot || LocalWorkspacePathJail.isPath(realTarget, insideCanonicalRoot: canonicalRoot) {
                let targetRes = LocalWorkspacePathJail.posixStat(realTarget, followSymlinks: false)
                if targetRes.status == 0 {
                    targetIsDir = (targetRes.info.st_mode & S_IFMT) == S_IFDIR
                    size = targetIsDir ? nil : UInt64(max(0, targetRes.info.st_size))
                }
            } else {
                targetIsDir = false
                size = nil
            }
        default:
            kind = .other
        }
        let mtime = Date(
            timeIntervalSince1970: TimeInterval(statInfo.st_mtimespec.tv_sec)
                + TimeInterval(statInfo.st_mtimespec.tv_nsec) / 1_000_000_000.0
        )
        return WorkspaceFileEntry(
            name: name,
            path: path,
            kind: kind,
            targetIsDirectory: targetIsDir,
            size: size,
            permissions: UInt32(mode),
            modifiedAt: mtime
        )
    }

    private func copyRegularFileAtomically(
        from sourceURL: URL,
        to destinationURL: URL,
        progress: (@Sendable (UInt64, UInt64) -> Void)?
    ) throws {
        let srcFD = Darwin.open(sourceURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard srcFD >= 0 else {
            let err = errno
            if err == ENOENT { throw WorkspaceFileProviderError.notFound(sourceURL.path) }
            if err == ELOOP { throw WorkspaceFileProviderError.symlinkRejected(sourceURL.path) }
            throw WorkspaceFileProviderError.ioFailure(String(cString: strerror(err)))
        }
        defer { Darwin.close(srcFD) }

        var st = Darwin.stat()
        guard Darwin.fstat(srcFD, &st) == 0 else {
            throw WorkspaceFileProviderError.ioFailure(String(cString: strerror(errno)))
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw WorkspaceFileProviderError.notARegularFile(sourceURL.path)
        }
        let total = UInt64(max(0, st.st_size))
        let mode = mode_t(st.st_mode & 0o777)
        let parent = destinationURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let tempPath = parent.appendingPathComponent(".airtty-copy-\(UUID().uuidString.prefix(12).lowercased())").path
        let dstFD = Darwin.open(tempPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
        guard dstFD >= 0 else {
            throw WorkspaceFileProviderError.ioFailure(String(cString: strerror(errno)))
        }
        var dstClosed = false
        progress?(0, total)
        do {
            _ = Darwin.fchmod(dstFD, mode)
            var buf = [UInt8](repeating: 0, count: 262_144)
            var copied: UInt64 = 0
            while true {
                try Task.checkCancellation()
                let n = buf.withUnsafeMutableBytes { Darwin.read(srcFD, $0.baseAddress, 262_144) }
                if n < 0 {
                    if errno == EINTR { continue }
                    throw WorkspaceFileProviderError.ioFailure(String(cString: strerror(errno)))
                }
                if n == 0 { break }
                try writeAllBytes(Data(buf.prefix(n)), toFD: dstFD)
                copied += UInt64(n)
                progress?(copied, max(copied, total))
            }
            guard Darwin.close(dstFD) == 0 else {
                dstClosed = true
                throw WorkspaceFileProviderError.ioFailure(String(cString: strerror(errno)))
            }
            dstClosed = true
            guard Darwin.rename(tempPath, destinationURL.path) == 0 else {
                throw WorkspaceFileProviderError.ioFailure(String(cString: strerror(errno)))
            }
            progress?(total, total)
        } catch {
            if !dstClosed { _ = Darwin.close(dstFD) }
            _ = Darwin.unlink(tempPath)
            if let providerErr = error as? WorkspaceFileProviderError { throw providerErr }
            throw WorkspaceFileProviderError.ioFailure(error.localizedDescription)
        }
    }
}
