import Foundation
import SSHMonCore

@MainActor
final class LiveSFTPExternalSyncTransport: SFTPExternalSyncTransport {
    let client: SFTPStreamClient

    init(client: SFTPStreamClient) {
        self.client = client
    }

    var isConnected: Bool {
        client.isConnected
    }

    func downloadExternallyEdited(remotePath: String, expectedSize: UInt64?, localURL: URL) async throws {
        try await client.downloadFile(remotePath: remotePath, expectedSize: expectedSize, localURL: localURL)
    }

    func uploadExternallyEdited(localURL: URL, remotePath: String) async throws {
        try await client.uploadFile(localURL: localURL, remotePath: remotePath)
    }

    func applyPermissions(_ permissions: UInt32, remotePath: String) async throws {
        try await client.setPermissions(remotePath, permissions: permissions)
    }

    func close() {
        client.close()
    }
}
