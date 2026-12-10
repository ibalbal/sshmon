import Foundation
import SSHMonCore
import SSHMonSSHMac

extension SSHSFTPSession {
    // MARK: - Staging Download & External Sync Transport

    func downloadFileForStaging(
        _ entry: SFTPDirectoryEntry,
        to destinationURL: URL,
        maxBytes: UInt64,
        oversizeError: Error
    ) async throws {
        if isDemo {
            let payload = demoData(for: entry)
            if UInt64(payload.count) > maxBytes {
                throw oversizeError
            }
            try FileManager.default.createDirectory(
                at: destinationURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try payload.write(to: destinationURL, options: .atomic)
            return
        }

        if let testTransport = activeTestingExternalSyncTransport {
            guard status == .connected, testTransport.isConnected else {
                throw SFTPError.disconnected
            }
            if let knownSize = entry.size, knownSize > maxBytes {
                throw oversizeError
            }
            activeExternalUploadCount += 1
            syncSystemSleepAssertion()
            defer {
                activeExternalUploadCount = max(0, activeExternalUploadCount - 1)
                syncSystemSleepAssertion()
            }
            try await testTransport.downloadExternallyEdited(
                remotePath: entry.path,
                expectedSize: entry.size,
                localURL: destinationURL
            )
            return
        }

        guard status == .connected, let activeClient = client else {
            throw connectionFailure ?? SFTPError.disconnected
        }

        let resolvedExpectedSize: UInt64?
        if let size = entry.size {
            resolvedExpectedSize = size
        } else {
            resolvedExpectedSize = try await activeClient.stat(entry.path, followSymlinks: true).size
        }
        if let resolvedExpectedSize, resolvedExpectedSize > maxBytes {
            throw oversizeError
        }

        activeExternalUploadCount += 1
        syncSystemSleepAssertion()
        defer {
            activeExternalUploadCount = max(0, activeExternalUploadCount - 1)
            syncSystemSleepAssertion()
        }

        let downloadTask = Task {
            try await activeClient.downloadFile(
                remotePath: entry.path,
                expectedSize: resolvedExpectedSize,
                localURL: destinationURL
            ) { transferred, total in
                if transferred > maxBytes || (total ?? 0) > maxBytes {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
        }
        do {
            try await downloadTask.value
        } catch SFTPError.cancelled where !Task.isCancelled {
            throw oversizeError
        }
    }

    func externalSyncTransport() throws -> any SFTPExternalSyncTransport {
        if let testTransport = activeTestingExternalSyncTransport, testTransport.isConnected {
            return testTransport
        }
        guard status == .connected, let activeClient = client else {
            throw connectionFailure ?? SFTPError.disconnected
        }
        return LiveSFTPExternalSyncTransport(client: activeClient)
    }
}
