import Foundation

/// Composite identity for macOS/iOS SFTP file drawer sessions so multiple worktrees or
/// terminal tabs targeting the same host each retain independent navigation, history,
/// selection, and root-lock state while preserving legacy host-default lookups (`workspaceID == nil, sessionID == nil`).
public struct SFTPSessionKey: Hashable, Codable, Sendable {
    public let hostID: UUID
    public let workspaceID: UUID?
    /// The terminal tab an SFTP view follows.
    public let sessionID: TerminalTabID?

    public init(hostID: UUID, workspaceID: UUID? = nil, sessionID: TerminalTabID? = nil) {
        self.hostID = hostID
        self.workspaceID = workspaceID
        self.sessionID = sessionID
    }

    public static func host(_ hostID: UUID) -> SFTPSessionKey {
        SFTPSessionKey(hostID: hostID, workspaceID: nil, sessionID: nil)
    }

    public static func workspace(
        hostID: UUID,
        workspaceID: UUID,
        sessionID: TerminalTabID? = nil
    ) -> SFTPSessionKey {
        SFTPSessionKey(hostID: hostID, workspaceID: workspaceID, sessionID: sessionID)
    }

    public static func session(hostID: UUID, sessionID: TerminalTabID) -> SFTPSessionKey {
        SFTPSessionKey(hostID: hostID, workspaceID: nil, sessionID: sessionID)
    }

    public var isHostDefault: Bool {
        workspaceID == nil && sessionID == nil
    }
}

/// Identifies the backing transport and root anchor for a `WorkspaceFileProvider`.
public enum WorkspaceFileScope: Hashable, Codable, Sendable {
    case local(rootPath: String)
    case remoteSFTP(hostID: UUID, workspaceID: UUID?, rootPath: String)
    case meshPeerSFTP(nodeID: String, workspaceID: UUID?, rootPath: String)

    public var rootPath: String {
        switch self {
        case .local(let rootPath),
             .remoteSFTP(_, _, let rootPath),
             .meshPeerSFTP(_, _, let rootPath):
            return rootPath
        }
    }

    public var workspaceID: UUID? {
        switch self {
        case .local:
            return nil
        case .remoteSFTP(_, let workspaceID, _),
             .meshPeerSFTP(_, let workspaceID, _):
            return workspaceID
        }
    }

    public var isLocal: Bool {
        if case .local = self { return true }
        return false
    }

    public var isRemote: Bool { !isLocal }
}

/// Unified directory entry emitted by local FS, SSH SFTP, and Mesh `PEER_SFTP` providers.
public struct WorkspaceFileEntry: Identifiable, Hashable, Codable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable {
        case directory
        case regularFile
        case symlink
        case other
    }

    public var id: String { path }
    public let name: String
    public let path: String
    public let kind: Kind
    public let targetIsDirectory: Bool
    public let size: UInt64?
    public let permissions: UInt32?
    public let modifiedAt: Date?

    public init(
        name: String,
        path: String,
        kind: Kind,
        targetIsDirectory: Bool = false,
        size: UInt64? = nil,
        permissions: UInt32? = nil,
        modifiedAt: Date? = nil
    ) {
        self.name = name
        self.path = path
        self.kind = kind
        self.targetIsDirectory = targetIsDirectory
        self.size = size
        self.permissions = permissions
        self.modifiedAt = modifiedAt
    }

    public init(sftpEntry: SFTPDirectoryEntry) {
        let mappedKind: Kind
        switch sftpEntry.kind {
        case .directory: mappedKind = .directory
        case .regularFile: mappedKind = .regularFile
        case .symlink: mappedKind = .symlink
        case .other: mappedKind = .other
        }
        self.init(
            name: sftpEntry.name,
            path: sftpEntry.path,
            kind: mappedKind,
            targetIsDirectory: sftpEntry.targetIsDirectory,
            size: sftpEntry.size,
            permissions: sftpEntry.permissions,
            modifiedAt: sftpEntry.modifiedAt
        )
    }

    public var sftpEntry: SFTPDirectoryEntry {
        let mappedKind: SFTPDirectoryEntry.Kind
        switch kind {
        case .directory: mappedKind = .directory
        case .regularFile: mappedKind = .regularFile
        case .symlink: mappedKind = .symlink
        case .other: mappedKind = .other
        }
        return SFTPDirectoryEntry(
            name: name,
            path: path,
            kind: mappedKind,
            targetIsDirectory: targetIsDirectory,
            size: size,
            permissions: permissions,
            modifiedAt: modifiedAt
        )
    }

    public var isHidden: Bool { name.hasPrefix(".") }
    public var isSymlink: Bool { kind == .symlink }
    public var navigatesAsDirectory: Bool { kind == .directory || targetIsDirectory }
}

public enum WorkspaceFileProviderError: Error, LocalizedError, Equatable, Sendable {
    case pathEscapesWorkspaceRoot(requested: String, root: String)
    case invalidPath(String)
    case notFound(String)
    case notADirectory(String)
    case notARegularFile(String)
    case symlinkRejected(String)
    case fileTooLarge(limit: UInt64)
    case binaryFileNotEditable
    case alreadyExists(String)
    case ioFailure(String)

    public var errorDescription: String? {
        switch self {
        case .pathEscapesWorkspaceRoot(let requested, let root):
            return "路径「\(requested)」超出当前工作区根目录「\(root)」范围，已拦截。"
        case .invalidPath(let detail):
            return "路径无效：\(detail)"
        case .notFound(let path):
            return "路径不存在：\(path)"
        case .notADirectory(let path):
            return "路径不是目录：\(path)"
        case .notARegularFile(let path):
            return "路径不是普通文件：\(path)"
        case .symlinkRejected(let path):
            return "拒绝操作符号链接目标：\(path)"
        case .fileTooLarge(let limit):
            return "文件超过读写上限（\(limit / 1024) KiB）。"
        case .binaryFileNotEditable:
            return "该文件为二进制或非 UTF-8 文本格式，暂不支持文本编辑。"
        case .alreadyExists(let path):
            return "目标路径已存在：\(path)"
        case .ioFailure(let detail):
            return "文件操作失败：\(detail)"
        }
    }
}

/// Transport-agnostic workspace file operations shared across local Mac worktrees,
/// standard SSH SFTP sessions, and Mesh direct `PEER_SFTP` streams.
public protocol WorkspaceFileProvider: Sendable {
    var scope: WorkspaceFileScope { get }
    var isLockedToRoot: Bool { get }

    func resolvePath(_ path: String) async throws -> String
    func listDirectory(_ path: String) async throws -> [WorkspaceFileEntry]
    func stat(_ path: String, followSymlinks: Bool) async throws -> WorkspaceFileEntry
    func readData(_ path: String, maxBytes: UInt64) async throws -> Data
    func readText(_ path: String, maxBytes: UInt64) async throws -> (text: String, permissions: UInt32?)
    func writeText(_ text: String, to path: String, permissions: UInt32?) async throws
    func makeDirectory(_ path: String, permissions: UInt32) async throws
    func rename(from oldPath: String, to newPath: String, overwrite: Bool) async throws
    func remove(_ path: String, recursive: Bool) async throws
    func downloadFile(
        from path: String,
        to localDestination: URL,
        allowResume: Bool,
        progress: (@Sendable (UInt64, UInt64?) -> Void)?
    ) async throws
    func uploadFile(
        from localSource: URL,
        to path: String,
        allowResume: Bool,
        progress: (@Sendable (UInt64, UInt64) -> Void)?
    ) async throws
}

public extension WorkspaceFileProvider {
    func stat(_ path: String) async throws -> WorkspaceFileEntry {
        try await stat(path, followSymlinks: true)
    }

    func readData(_ path: String) async throws -> Data {
        try await readData(path, maxBytes: SFTPStreamClient.maxEditableTextBytes)
    }

    func readText(_ path: String) async throws -> (text: String, permissions: UInt32?) {
        try await readText(path, maxBytes: SFTPStreamClient.maxEditableTextBytes)
    }

    func writeText(_ text: String, to path: String) async throws {
        try await writeText(text, to: path, permissions: nil)
    }

    func makeDirectory(_ path: String) async throws {
        try await makeDirectory(path, permissions: 0o755)
    }

    func rename(from oldPath: String, to newPath: String) async throws {
        try await rename(from: oldPath, to: newPath, overwrite: false)
    }

    func remove(_ path: String) async throws {
        try await remove(path, recursive: false)
    }

    func downloadFile(
        from path: String,
        to localDestination: URL,
        progress: (@Sendable (UInt64, UInt64?) -> Void)? = nil
    ) async throws {
        try await downloadFile(from: path, to: localDestination, allowResume: true, progress: progress)
    }

    func uploadFile(
        from localSource: URL,
        to path: String,
        progress: (@Sendable (UInt64, UInt64) -> Void)? = nil
    ) async throws {
        try await uploadFile(from: localSource, to: path, allowResume: true, progress: progress)
    }
}
