import Foundation
import SSHMonCore

@MainActor
protocol SFTPExternalSyncTransport: AnyObject {
    var isConnected: Bool { get }
    func downloadExternallyEdited(remotePath: String, expectedSize: UInt64?, localURL: URL) async throws
    func uploadExternallyEdited(localURL: URL, remotePath: String) async throws
    func applyPermissions(_ permissions: UInt32, remotePath: String) async throws
    func close()
}

extension SFTPExternalSyncTransport {
    func downloadExternallyEdited(remotePath: String, expectedSize: UInt64?, localURL: URL) async throws {
        throw SFTPError.disconnected
    }
}
