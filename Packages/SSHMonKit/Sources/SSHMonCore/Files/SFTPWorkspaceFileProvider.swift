import Foundation

/// Adapts an `SFTPStreamClient` into a `WorkspaceFileProvider` for either standard SSH SFTP
/// (`.remoteSFTP`) or Mesh direct peer SFTP (`.meshPeerSFTP`), enforcing a **fail-closed**
/// canonical remote root jail via `SSH_FXP_REALPATH` + `SSH_FXP_LSTAT` when `isLockedToRoot` is true.
public struct SFTPWorkspaceFileProvider: WorkspaceFileProvider, Sendable {
    public let scope: WorkspaceFileScope
    public let isLockedToRoot: Bool
    private let client: SFTPStreamClient
    private let normalizedRoot: String

    public init(
        scope: WorkspaceFileScope,
        client: SFTPStreamClient,
        isLockedToRoot: Bool = false
    ) {
        let root = SFTPPath.normalize(scope.rootPath)
        self.normalizedRoot = root
        switch scope {
        case .local:
            self.scope = .local(rootPath: root)
        case .remoteSFTP(let hostID, let workspaceID, _):
            self.scope = .remoteSFTP(hostID: hostID, workspaceID: workspaceID, rootPath: root)
        case .meshPeerSFTP(let nodeID, let workspaceID, _):
            self.scope = .meshPeerSFTP(nodeID: nodeID, workspaceID: workspaceID, rootPath: root)
        }
        self.client = client
        self.isLockedToRoot = isLockedToRoot
    }

    public static func remoteSFTP(
        hostID: UUID,
        workspaceID: UUID? = nil,
        rootPath: String,
        client: SFTPStreamClient,
        isLockedToRoot: Bool = false
    ) -> SFTPWorkspaceFileProvider {
        SFTPWorkspaceFileProvider(
            scope: .remoteSFTP(hostID: hostID, workspaceID: workspaceID, rootPath: rootPath),
            client: client,
            isLockedToRoot: isLockedToRoot
        )
    }

    public static func meshPeerSFTP(
        nodeID: String,
        workspaceID: UUID? = nil,
        rootPath: String,
        client: SFTPStreamClient,
        isLockedToRoot: Bool = false
    ) -> SFTPWorkspaceFileProvider {
        SFTPWorkspaceFileProvider(
            scope: .meshPeerSFTP(nodeID: nodeID, workspaceID: workspaceID, rootPath: rootPath),
            client: client,
            isLockedToRoot: isLockedToRoot
        )
    }

    // MARK: - Fail-Closed Remote Root Jail

    private func validatedLexicalPath(_ rawPath: String) throws -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.contains("\0") else {
            throw WorkspaceFileProviderError.invalidPath("远端路径包含空字符。")
        }
        let candidate: String
        if trimmed.isEmpty || trimmed == "." {
            candidate = normalizedRoot
        } else if trimmed.hasPrefix("/") {
            candidate = SFTPPath.normalize(trimmed)
        } else {
            candidate = SFTPPath.normalize(SFTPPath.join(normalizedRoot, trimmed))
        }
        if isLockedToRoot && !LocalWorkspaceFileProvider.isPath(candidate, insideCanonicalRoot: normalizedRoot) {
            throw WorkspaceFileProviderError.pathEscapesWorkspaceRoot(requested: rawPath, root: normalizedRoot)
        }
        return candidate
    }

    private func resolveCanonicalRoot() async throws -> String {
        try await client.realPath(normalizedRoot)
    }

    private func lstatIfExists(_ path: String) async throws -> SFTPFileAttributes? {
        do {
            return try await client.stat(path, followSymlinks: false)
        } catch SFTPError.remoteStatus(code: SFTPError.statusNoSuchFile, _) {
            return nil
        }
    }

    private func resolveRemotePath(
        _ rawPath: String,
        followLeafSymlink: Bool,
        allowMissingLeaf: Bool = false
    ) async throws -> (resolvedPath: String, canonicalRoot: String) {
        let candidate = try validatedLexicalPath(rawPath)
        guard isLockedToRoot else {
            return (candidate, normalizedRoot)
        }
        let canonicalRoot = try await resolveCanonicalRoot()
        if followLeafSymlink {
            let resolved = try await resolveFollowingCanonical(
                candidate: candidate,
                requested: rawPath,
                canonicalRoot: canonicalRoot,
                allowMissing: allowMissingLeaf
            )
            return (resolved, canonicalRoot)
        }
        if candidate == normalizedRoot {
            return (canonicalRoot, canonicalRoot)
        }
        let parent = SFTPPath.parent(of: candidate)
        let leaf = try SFTPPath.validateSingleName((candidate as NSString).lastPathComponent)
        let resolvedParent = try await resolveFollowingCanonical(
            candidate: parent,
            requested: rawPath,
            canonicalRoot: canonicalRoot,
            allowMissing: allowMissingLeaf
        )
        let joined = SFTPPath.join(resolvedParent, leaf)
        guard LocalWorkspaceFileProvider.isPath(joined, insideCanonicalRoot: canonicalRoot) else {
            throw WorkspaceFileProviderError.pathEscapesWorkspaceRoot(requested: rawPath, root: canonicalRoot)
        }
        return (joined, canonicalRoot)
    }

    private func resolveFollowingCanonical(
        candidate: String,
        requested: String,
        canonicalRoot: String,
        allowMissing: Bool
    ) async throws -> String {
        do {
            let real = try await client.realPath(candidate)
            guard LocalWorkspaceFileProvider.isPath(real, insideCanonicalRoot: canonicalRoot) else {
                throw WorkspaceFileProviderError.pathEscapesWorkspaceRoot(requested: requested, root: canonicalRoot)
            }
            return real
        } catch let err as WorkspaceFileProviderError {
            throw err
        } catch SFTPError.remoteStatus(code: SFTPError.statusNoSuchFile, _) {
            if let lstatAttrs = try await lstatIfExists(candidate), lstatAttrs.isSymlink {
                throw WorkspaceFileProviderError.symlinkRejected(requested)
            }
            guard allowMissing else {
                throw WorkspaceFileProviderError.notFound(requested)
            }
            return try await resolveDeepestExistingAncestor(
                candidate: candidate,
                requested: requested,
                canonicalRoot: canonicalRoot
            )
        }
    }

    private func resolveDeepestExistingAncestor(
        candidate: String,
        requested: String,
        canonicalRoot: String
    ) async throws -> String {
        var current = candidate
        var tail: [String] = []
        while current != "/" {
            let leaf = (current as NSString).lastPathComponent
            let parent = SFTPPath.parent(of: current)
            tail.append(leaf)
            if let parentLstat = try await lstatIfExists(parent), parentLstat.isSymlink {
                // Dangling or active symlink ancestor: must resolve cleanly via realPath inside jail.
                let realParent = try await client.realPath(parent)
                guard LocalWorkspaceFileProvider.isPath(realParent, insideCanonicalRoot: canonicalRoot) else {
                    throw WorkspaceFileProviderError.pathEscapesWorkspaceRoot(requested: requested, root: canonicalRoot)
                }
                let joined = tail.reversed().reduce(realParent) { SFTPPath.join($0, $1) }
                guard LocalWorkspaceFileProvider.isPath(joined, insideCanonicalRoot: canonicalRoot) else {
                    throw WorkspaceFileProviderError.pathEscapesWorkspaceRoot(requested: requested, root: canonicalRoot)
                }
                return joined
            }
            do {
                let realParent = try await client.realPath(parent)
                guard LocalWorkspaceFileProvider.isPath(realParent, insideCanonicalRoot: canonicalRoot) else {
                    throw WorkspaceFileProviderError.pathEscapesWorkspaceRoot(requested: requested, root: canonicalRoot)
                }
                let joined = tail.reversed().reduce(realParent) { SFTPPath.join($0, $1) }
                guard LocalWorkspaceFileProvider.isPath(joined, insideCanonicalRoot: canonicalRoot) else {
                    throw WorkspaceFileProviderError.pathEscapesWorkspaceRoot(requested: requested, root: canonicalRoot)
                }
                return joined
            } catch SFTPError.remoteStatus(code: SFTPError.statusNoSuchFile, _) {
                if parent == current { break }
                current = parent
            }
        }
        throw WorkspaceFileProviderError.notFound(requested)
    }

    // MARK: - WorkspaceFileProvider

    public func resolvePath(_ path: String) async throws -> String {
        if isLockedToRoot {
            return try await resolveRemotePath(path, followLeafSymlink: true).resolvedPath
        }
        let candidate = try validatedLexicalPath(path)
        return try await client.realPath(candidate)
    }

    public func listDirectory(_ path: String) async throws -> [WorkspaceFileEntry] {
        let target = try await resolveRemotePath(path, followLeafSymlink: true).resolvedPath
        let items = try await client.listDirectory(target)
        return items.map(WorkspaceFileEntry.init(sftpEntry:))
    }

    public func stat(_ path: String, followSymlinks: Bool) async throws -> WorkspaceFileEntry {
        let target = try await resolveRemotePath(path, followLeafSymlink: followSymlinks).resolvedPath
        let attrs = try await client.stat(target, followSymlinks: followSymlinks)
        let kind: WorkspaceFileEntry.Kind
        if attrs.isDirectory {
            kind = .directory
        } else if attrs.isSymlink {
            kind = .symlink
        } else if attrs.isRegularFile || attrs.permissions == nil {
            kind = .regularFile
        } else {
            kind = .other
        }
        return WorkspaceFileEntry(
            name: target == "/" ? "/" : (target as NSString).lastPathComponent,
            path: target,
            kind: kind,
            targetIsDirectory: kind == .directory,
            size: attrs.size,
            permissions: attrs.permissions,
            modifiedAt: attrs.modificationTime
        )
    }

    public func readData(_ path: String, maxBytes: UInt64) async throws -> Data {
        let target = try await resolveRemotePath(path, followLeafSymlink: true).resolvedPath
        do {
            return try await client.readFileData(target, maxBytes: maxBytes).data
        } catch SFTPError.fileTooLargeForEditor(let limit) {
            throw WorkspaceFileProviderError.fileTooLarge(limit: limit)
        }
    }

    public func readText(_ path: String, maxBytes: UInt64) async throws -> (text: String, permissions: UInt32?) {
        let target = try await resolveRemotePath(path, followLeafSymlink: true).resolvedPath
        do {
            return try await client.readTextFile(target, maxBytes: maxBytes)
        } catch SFTPError.fileTooLargeForEditor(let limit) {
            throw WorkspaceFileProviderError.fileTooLarge(limit: limit)
        } catch SFTPError.binaryFileNotEditable {
            throw WorkspaceFileProviderError.binaryFileNotEditable
        }
    }

    public func writeText(_ text: String, to path: String, permissions: UInt32?) async throws {
        let target = try await resolveRemotePath(path, followLeafSymlink: false).resolvedPath
        if let existing = try await lstatIfExists(target) {
            if existing.isSymlink {
                throw WorkspaceFileProviderError.symlinkRejected(path)
            }
            if existing.isDirectory {
                throw WorkspaceFileProviderError.notARegularFile(path)
            }
        }
        try await client.writeTextFile(text, to: target, permissions: permissions)
    }

    public func makeDirectory(_ path: String, permissions: UInt32) async throws {
        let target = try await resolveRemotePath(path, followLeafSymlink: false).resolvedPath
        if let existing = try await lstatIfExists(target), existing.isSymlink {
            throw WorkspaceFileProviderError.symlinkRejected(path)
        }
        try await client.makeDirectory(target, permissions: permissions)
    }

    public func rename(from oldPath: String, to newPath: String, overwrite: Bool) async throws {
        if isLockedToRoot {
            if try validatedLexicalPath(oldPath) == normalizedRoot {
                throw WorkspaceFileProviderError.pathEscapesWorkspaceRoot(requested: oldPath, root: normalizedRoot)
            }
            if try validatedLexicalPath(newPath) == normalizedRoot {
                throw WorkspaceFileProviderError.pathEscapesWorkspaceRoot(requested: newPath, root: normalizedRoot)
            }
        }
        let src = try await resolveRemotePath(oldPath, followLeafSymlink: false)
        let dst = try await resolveRemotePath(newPath, followLeafSymlink: false)
        if isLockedToRoot {
            if src.resolvedPath == src.canonicalRoot {
                throw WorkspaceFileProviderError.pathEscapesWorkspaceRoot(requested: oldPath, root: src.canonicalRoot)
            }
            if dst.resolvedPath == dst.canonicalRoot {
                throw WorkspaceFileProviderError.pathEscapesWorkspaceRoot(requested: newPath, root: dst.canonicalRoot)
            }
        }
        try await client.rename(from: src.resolvedPath, to: dst.resolvedPath, overwrite: overwrite)
    }

    public func remove(_ path: String, recursive: Bool) async throws {
        if isLockedToRoot, try validatedLexicalPath(path) == normalizedRoot {
            throw WorkspaceFileProviderError.pathEscapesWorkspaceRoot(requested: path, root: normalizedRoot)
        }
        let resolved = try await resolveRemotePath(path, followLeafSymlink: false)
        if isLockedToRoot && resolved.resolvedPath == resolved.canonicalRoot {
            throw WorkspaceFileProviderError.pathEscapesWorkspaceRoot(requested: path, root: resolved.canonicalRoot)
        }
        if recursive {
            let attrs = try await client.stat(resolved.resolvedPath, followSymlinks: false)
            if attrs.isSymlink || !attrs.isDirectory {
                // Never follow a symlink into `OPENDIR` during recursive deletion.
                try await client.removeFile(resolved.resolvedPath)
            } else {
                try await client.removeDirectoryRecursive(resolved.resolvedPath)
            }
        } else {
            try await client.removeFile(resolved.resolvedPath)
        }
    }

    public func downloadFile(
        from path: String,
        to localDestination: URL,
        allowResume: Bool,
        progress: (@Sendable (UInt64, UInt64?) -> Void)?
    ) async throws {
        let target = try await resolveRemotePath(path, followLeafSymlink: true).resolvedPath
        try await client.downloadFile(
            remotePath: target,
            localURL: localDestination,
            allowResume: allowResume,
            progress: progress
        )
    }

    public func uploadFile(
        from localSource: URL,
        to path: String,
        allowResume: Bool,
        progress: (@Sendable (UInt64, UInt64) -> Void)?
    ) async throws {
        let target = try await resolveRemotePath(path, followLeafSymlink: false).resolvedPath
        try await client.uploadFile(
            localURL: localSource,
            remotePath: target,
            allowResume: allowResume,
            progress: progress
        )
    }
}
