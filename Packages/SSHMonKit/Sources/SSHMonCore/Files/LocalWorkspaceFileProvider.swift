import Darwin
import Foundation

/// Pure local `FileManager` + POSIX implementation of `WorkspaceFileProvider` with a
/// canonical symlink-aware root jail so locked worktree browsers can never read, list,
/// write, or rename outside `workspaceRoot`.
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
            if errno == ENOENT { throw WorkspaceFileProviderError.notFound(path) }
            throw WorkspaceFileProviderError.ioFailure(String(cString: strerror(errno)))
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
        let dirRes = LocalWorkspacePathJail.posixStat(dirPath, followSymlinks: true)
        guard dirRes.status == 0 else {
            if errno == ENOENT { throw WorkspaceFileProviderError.notFound(path) }
            throw WorkspaceFileProviderError.ioFailure(String(cString: strerror(errno)))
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
        let res = LocalWorkspacePathJail.posixStat(resolved, followSymlinks: true)
        guard res.status == 0 else {
            if errno == ENOENT { throw WorkspaceFileProviderError.notFound(path) }
            throw WorkspaceFileProviderError.ioFailure(String(cString: strerror(errno)))
        }
        guard (res.info.st_mode & S_IFMT) == S_IFREG else {
            throw WorkspaceFileProviderError.notARegularFile(path)
        }
        let size = UInt64(max(0, res.info.st_size))
        guard size <= maxBytes else {
            throw WorkspaceFileProviderError.fileTooLarge(limit: maxBytes)
        }
        do {
            return try Data(contentsOf: URL(fileURLWithPath: resolved))
        } catch {
            throw WorkspaceFileProviderError.ioFailure(error.localizedDescription)
        }
    }

    public func readText(_ path: String, maxBytes: UInt64) async throws -> (text: String, permissions: UInt32?) {
        let entry = try await stat(path, followSymlinks: true)
        let data = try await readData(path, maxBytes: maxBytes)
        if data.contains(0) {
            throw WorkspaceFileProviderError.binaryFileNotEditable
        }
        guard let decoded = String(data: data, encoding: .utf8) else {
            throw WorkspaceFileProviderError.binaryFileNotEditable
        }
        return (decoded, entry.permissions)
    }

    public func writeText(_ text: String, to path: String, permissions: UInt32?) async throws {
        try Task.checkCancellation()
        let target = try canonicalizePath(path, followLeafSymlink: false)
        let existing = LocalWorkspacePathJail.posixStat(target, followSymlinks: false)
        if existing.status == 0 {
            let mode = existing.info.st_mode & S_IFMT
            if mode == S_IFLNK { throw WorkspaceFileProviderError.symlinkRejected(path) }
            if mode == S_IFDIR { throw WorkspaceFileProviderError.notARegularFile(path) }
        }
        do {
            try Data(text.utf8).write(to: URL(fileURLWithPath: target), options: .atomic)
            if let permissions {
                _ = Darwin.chmod(target, mode_t(permissions & 0o7777))
            }
        } catch {
            throw WorkspaceFileProviderError.ioFailure(error.localizedDescription)
        }
    }

    public func makeDirectory(_ path: String, permissions: UInt32) async throws {
        try Task.checkCancellation()
        let resolved = try canonicalizePath(path, followLeafSymlink: false)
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
        let src = try canonicalizePath(oldPath, followLeafSymlink: false)
        let dst = try canonicalizePath(newPath, followLeafSymlink: false)
        if isLockedToRoot && src == currentCanonicalRoot() {
            throw WorkspaceFileProviderError.pathEscapesWorkspaceRoot(requested: oldPath, root: currentCanonicalRoot())
        }
        let fm = FileManager.default
        guard fm.fileExists(atPath: src) || isSymlink(atPath: src) else {
            throw WorkspaceFileProviderError.notFound(oldPath)
        }
        if fm.fileExists(atPath: dst) || isSymlink(atPath: dst) {
            guard overwrite else {
                throw WorkspaceFileProviderError.alreadyExists(newPath)
            }
            guard Darwin.rename(src, dst) == 0 else {
                throw WorkspaceFileProviderError.ioFailure(String(cString: strerror(errno)))
            }
            return
        }
        do {
            try fm.moveItem(atPath: src, toPath: dst)
        } catch {
            throw WorkspaceFileProviderError.ioFailure(error.localizedDescription)
        }
    }

    public func remove(_ path: String, recursive: Bool) async throws {
        try Task.checkCancellation()
        let target = try canonicalizePath(path, followLeafSymlink: false)
        if isLockedToRoot && target == currentCanonicalRoot() {
            throw WorkspaceFileProviderError.pathEscapesWorkspaceRoot(requested: path, root: currentCanonicalRoot())
        }
        let res = LocalWorkspacePathJail.posixStat(target, followSymlinks: false)
        guard res.status == 0 else {
            if errno == ENOENT { throw WorkspaceFileProviderError.notFound(path) }
            throw WorkspaceFileProviderError.ioFailure(String(cString: strerror(errno)))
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

    // MARK: - Helpers

    private func isSymlink(atPath path: String) -> Bool {
        let res = LocalWorkspacePathJail.posixStat(path, followSymlinks: false)
        return res.status == 0 && (res.info.st_mode & S_IFMT) == S_IFLNK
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
                let targetRes = LocalWorkspacePathJail.posixStat(realTarget, followSymlinks: true)
                if targetRes.status == 0 {
                    targetIsDir = (targetRes.info.st_mode & S_IFMT) == S_IFDIR
                    size = targetIsDir ? nil : UInt64(max(0, targetRes.info.st_size))
                }
            } else {
                // Never dereference metadata of a symlink that escapes the canonical root jail.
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
        let res = LocalWorkspacePathJail.posixStat(sourceURL.path, followSymlinks: false)
        guard res.status == 0 else {
            throw WorkspaceFileProviderError.notFound(sourceURL.path)
        }
        if (res.info.st_mode & S_IFMT) == S_IFLNK {
            throw WorkspaceFileProviderError.symlinkRejected(sourceURL.path)
        }
        guard (res.info.st_mode & S_IFMT) == S_IFREG else {
            throw WorkspaceFileProviderError.notARegularFile(sourceURL.path)
        }
        let total = UInt64(max(0, res.info.st_size))
        let parent = destinationURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let tempURL = parent.appendingPathComponent(".airtty-copy-\(UUID().uuidString.prefix(12))")
        progress?(0, total)
        do {
            let reader = try FileHandle(forReadingFrom: sourceURL)
            defer { try? reader.close() }
            FileManager.default.createFile(
                atPath: tempURL.path,
                contents: nil,
                attributes: [.posixPermissions: Int(res.info.st_mode & 0o777)]
            )
            let writer = try FileHandle(forWritingTo: tempURL)
            defer { try? writer.close() }
            var copied: UInt64 = 0
            while true {
                try Task.checkCancellation()
                guard let chunk = try reader.read(upToCount: 262_144), !chunk.isEmpty else { break }
                try writer.write(contentsOf: chunk)
                copied += UInt64(chunk.count)
                progress?(copied, max(copied, total))
            }
            try writer.close()
            guard Darwin.rename(tempURL.path, destinationURL.path) == 0 else {
                throw WorkspaceFileProviderError.ioFailure(String(cString: strerror(errno)))
            }
            progress?(total, total)
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            if let providerErr = error as? WorkspaceFileProviderError { throw providerErr }
            throw WorkspaceFileProviderError.ioFailure(error.localizedDescription)
        }
    }
}
