import Foundation
import SSHMonSSHMac

@MainActor
final class LiveSFTPExternalSyncTransport: SFTPExternalSyncTransport {
    let client: SSHSFTPClient

    init(client: SSHSFTPClient) {
        self.client = client
    }

    var isConnected: Bool {
        client.isConnected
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
