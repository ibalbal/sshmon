import Foundation

/// Adapts an `SFTPStreamClient` into a `WorkspaceFileProvider` for either standard SSH SFTP
/// (`.remoteSFTP`) or Mesh direct peer SFTP (`.meshPeerSFTP`), enforcing optional worktree root locking.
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

    private func validatedRemotePath(_ rawPath: String) throws -> String {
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

    private func verifiedExistingRemotePath(_ rawPath: String) async throws -> String {
        let candidate = try validatedRemotePath(rawPath)
        guard isLockedToRoot else { return candidate }
        let resolvedRoot = (try? await client.realPath(normalizedRoot)) ?? normalizedRoot
        if let real = try? await client.realPath(candidate),
           !LocalWorkspaceFileProvider.isPath(real, insideCanonicalRoot: resolvedRoot) {
            throw WorkspaceFileProviderError.pathEscapesWorkspaceRoot(requested: rawPath, root: resolvedRoot)
        }
        return candidate
    }

    public func resolvePath(_ path: String) async throws -> String {
        let candidate = try validatedRemotePath(path)
        let resolved = try await client.realPath(candidate)
        if isLockedToRoot {
            let resolvedRoot = (try? await client.realPath(normalizedRoot)) ?? normalizedRoot
            guard LocalWorkspaceFileProvider.isPath(resolved, insideCanonicalRoot: resolvedRoot) else {
                throw WorkspaceFileProviderError.pathEscapesWorkspaceRoot(requested: path, root: resolvedRoot)
            }
        }
        return resolved
    }

    public func listDirectory(_ path: String) async throws -> [WorkspaceFileEntry] {
        let target = try await verifiedExistingRemotePath(path)
        let items = try await client.listDirectory(target)
        return items.map(WorkspaceFileEntry.init(sftpEntry:))
    }

    public func stat(_ path: String, followSymlinks: Bool) async throws -> WorkspaceFileEntry {
        let target = followSymlinks
            ? try await verifiedExistingRemotePath(path)
            : try validatedRemotePath(path)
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
        let target = try await verifiedExistingRemotePath(path)
        let attrs = try await client.stat(target, followSymlinks: true)
        if let size = attrs.size, size > maxBytes {
            throw WorkspaceFileProviderError.fileTooLarge(limit: maxBytes)
        }
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(".airtty-read-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        try await client.downloadFile(remotePath: target, expectedSize: attrs.size, localURL: tempURL, allowResume: false)
        let data = try Data(contentsOf: tempURL)
        guard UInt64(data.count) <= maxBytes else {
            throw WorkspaceFileProviderError.fileTooLarge(limit: maxBytes)
        }
        return data
    }

    public func readText(_ path: String, maxBytes: UInt64) async throws -> (text: String, permissions: UInt32?) {
        let target = try await verifiedExistingRemotePath(path)
        do {
            return try await client.readTextFile(target, maxBytes: maxBytes)
        } catch SFTPError.fileTooLargeForEditor(let limit) {
            throw WorkspaceFileProviderError.fileTooLarge(limit: limit)
        } catch SFTPError.binaryFileNotEditable {
            throw WorkspaceFileProviderError.binaryFileNotEditable
        }
    }

    public func writeText(_ text: String, to path: String, permissions: UInt32?) async throws {
        let target = try validatedRemotePath(path)
        if isLockedToRoot {
            _ = try await verifiedExistingRemotePath(SFTPPath.parent(of: target))
        }
        try await client.writeTextFile(text, to: target, permissions: permissions)
    }

    public func makeDirectory(_ path: String, permissions: UInt32) async throws {
        let target = try validatedRemotePath(path)
        if isLockedToRoot {
            _ = try await verifiedExistingRemotePath(SFTPPath.parent(of: target))
        }
        try await client.makeDirectory(target, permissions: permissions)
    }

    public func rename(from oldPath: String, to newPath: String, overwrite: Bool) async throws {
        let src = try validatedRemotePath(oldPath)
        let dst = try validatedRemotePath(newPath)
        if isLockedToRoot && src == normalizedRoot {
            throw WorkspaceFileProviderError.pathEscapesWorkspaceRoot(requested: oldPath, root: normalizedRoot)
        }
        try await client.rename(from: src, to: dst, overwrite: overwrite)
    }

    public func remove(_ path: String, recursive: Bool) async throws {
        let target = try validatedRemotePath(path)
        if isLockedToRoot && target == normalizedRoot {
            throw WorkspaceFileProviderError.pathEscapesWorkspaceRoot(requested: path, root: normalizedRoot)
        }
        if recursive {
            try await client.removeDirectoryRecursive(target)
        } else {
            try await client.removeFile(target)
        }
    }

    public func downloadFile(
        from path: String,
        to localDestination: URL,
        allowResume: Bool,
        progress: (@Sendable (UInt64, UInt64?) -> Void)?
    ) async throws {
        let target = try await verifiedExistingRemotePath(path)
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
        let target = try validatedRemotePath(path)
        if isLockedToRoot {
            _ = try await verifiedExistingRemotePath(SFTPPath.parent(of: target))
        }
        try await client.uploadFile(
            localURL: localSource,
            remotePath: target,
            allowResume: allowResume,
            progress: progress
        )
    }
}
