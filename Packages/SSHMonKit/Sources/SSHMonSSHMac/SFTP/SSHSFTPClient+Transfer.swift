#if os(macOS)
import Foundation
import SSHMonCore

extension SSHSFTPClient {
    public func uploadFile(
        localURL: URL,
        remotePath: String,
        progress: (@Sendable (UInt64, UInt64) -> Void)? = nil
    ) async throws {
        try await coreClient.uploadFile(localURL: localURL, remotePath: remotePath, progress: progress)
    }

    public func uploadItem(
        localURL: URL,
        remoteParentDirectory: String,
        overrideName: String? = nil,
        progress: (@Sendable (UInt64, UInt64) -> Void)? = nil
    ) async throws {
        try await coreClient.uploadItem(
            localURL: localURL,
            remoteParentDirectory: remoteParentDirectory,
            overrideName: overrideName,
            progress: progress
        )
    }

    public func downloadFile(
        remotePath: String,
        expectedSize: UInt64? = nil,
        localURL: URL,
        allowResume: Bool = true,
        progress: (@Sendable (UInt64, UInt64?) -> Void)? = nil
    ) async throws {
        try await coreClient.downloadFile(
            remotePath: remotePath,
            expectedSize: expectedSize,
            localURL: localURL,
            allowResume: allowResume,
            progress: progress
        )
    }

    public func downloadDirectory(
        remotePath: String,
        localDirectoryURL: URL,
        progress: (@Sendable (UInt64, UInt64?) -> Void)? = nil,
        depth: Int = 0
    ) async throws {
        try await coreClient.downloadDirectory(
            remotePath: remotePath,
            localDirectoryURL: localDirectoryURL,
            progress: progress,
            depth: depth
        )
    }
}
#endif
