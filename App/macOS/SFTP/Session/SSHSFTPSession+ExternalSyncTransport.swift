import Foundation
import SSHMonCore
import SSHMonSSHMac

extension SSHSFTPSession {
    // MARK: - Staging Download & External Sync Reconnect Transport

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

        guard status == .connected, let activeClient = client, activeClient.isConnected else {
            throw SFTPError.disconnected
        }

        var resolvedExpectedSize = entry.size
        if resolvedExpectedSize == nil,
           let attrs = try? await activeClient.stat(entry.path, followSymlinks: true) {
            resolvedExpectedSize = attrs.size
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

    func ensureConnectedClientForExternalSync() async throws -> SSHSFTPClient {
        if status == .connected, let activeClient = client, activeClient.isConnected {
            return activeClient
        }
        guard !isDemo, status != .unsupported else {
            throw SFTPError.disconnected
        }
        if status != .connecting {
            start()
        }
        await connectTask?.value
        try Task.checkCancellation()
        guard status == .connected, let activeClient = client, activeClient.isConnected else {
            throw SFTPError.disconnected
        }
        return activeClient
    }

    func ensureExternalSyncTransport() async throws -> any SFTPExternalSyncTransport {
        if let overrideConnect = externalSyncTransportConnectOverride {
            if status == .connected,
               let active = activeTestingExternalSyncTransport,
               active.isConnected {
                return active
            }
            guard !isDemo, status != .unsupported else {
                throw SFTPError.disconnected
            }
            stopClientOnly()
            status = .connecting
            do {
                let connected = try await overrideConnect()
                try Task.checkCancellation()
                guard connected.isConnected else {
                    status = .failed
                    throw SFTPError.disconnected
                }
                activeTestingExternalSyncTransport = connected
                status = .connected
                return connected
            } catch {
                activeTestingExternalSyncTransport?.close()
                activeTestingExternalSyncTransport = nil
                status = .failed
                throw error
            }
        }
        let activeClient = try await ensureConnectedClientForExternalSync()
        return LiveSFTPExternalSyncTransport(client: activeClient)
    }

    static func isDisconnectedUploadFailure(_ error: Error, transportIsConnected: Bool) -> Bool {
        if error is CancellationError { return false }
        if case SFTPError.cancelled = error { return false }
        if !transportIsConnected { return true }
        if case SFTPError.disconnected = error { return true }
        return false
    }
}
