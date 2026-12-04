#if os(macOS)
import Foundation
import SSHMonCore

extension SSHSFTPClient {
    public static func isSafeListingName(_ name: String) -> Bool {
        SFTPStreamClient.isSafeListingName(name)
    }

    public func realPath(_ path: String) async throws -> String {
        try await coreClient.realPath(path)
    }

    public func stat(_ path: String, followSymlinks: Bool = true) async throws -> SFTPFileAttributes {
        try await coreClient.stat(path, followSymlinks: followSymlinks)
    }

    public func listDirectory(_ directoryPath: String) async throws -> [SFTPDirectoryEntry] {
        try await coreClient.listDirectory(directoryPath)
    }

    public func makeDirectory(_ path: String, permissions: UInt32 = 0o755) async throws {
        try await coreClient.makeDirectory(path, permissions: permissions)
    }

    public func rename(from oldPath: String, to newPath: String, overwrite: Bool = false) async throws {
        try await coreClient.rename(from: oldPath, to: newPath, overwrite: overwrite)
    }

    public func removeFile(_ path: String) async throws {
        try await coreClient.removeFile(path)
    }

    public func removeDirectoryRecursive(_ path: String, maxDepth: Int = 32) async throws {
        try await coreClient.removeDirectoryRecursive(path, maxDepth: maxDepth)
    }

    public func setPermissions(_ path: String, permissions: UInt32) async throws {
        try await coreClient.setPermissions(path, permissions: permissions)
    }

    public func readTextFile(
        _ remotePath: String,
        maxBytes: UInt64 = maxEditableTextBytes
    ) async throws -> (text: String, permissions: UInt32?) {
        try await coreClient.readTextFile(remotePath, maxBytes: maxBytes)
    }

    public func writeTextFile(
        _ text: String,
        to remotePath: String,
        permissions: UInt32? = nil
    ) async throws {
        try await coreClient.writeTextFile(text, to: remotePath, permissions: permissions)
    }
}
#endif
