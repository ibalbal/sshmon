import CryptoKit
import Darwin
import Foundation
import SSHMonCore

// MARK: - SFTP Directory, Inline Preview & Concurrent Transfer Operations

extension MobileSFTPBrowserSheet {
    func connectAndOpenInitialDirectory() async {
        isLoading = true
        errorMessage = ""
        do {
            if let old = client {
                old.close()
                client = nil
            }
            let fd = try await MobileBridgeClient.shared.openSFTPSocketFD(
                transport: transport,
                sshConfig: sshConfig,
                peerNodeID: peerNodeID
            )
            let sftp = try await MobileSFTPFDClient.connect(socketFD: fd)
            self.client = sftp

            let targetDir: String
            if let initRaw = initialPath, !initRaw.isEmpty {
                let st = try? await sftp.stat(initRaw, followSymlinks: true)
                targetDir = (st?.isDirectory == true) ? SFTPPath.normalize(initRaw) : SFTPPath.parent(of: initRaw)
            } else {
                targetDir = (try? await sftp.realPath(".")) ?? "/"
            }
            currentPath = targetDir
            entries = try await sftp.listDirectory(targetDir)
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    func navigate(to path: String) async {
        guard let client else { return }
        isLoading = true
        errorMessage = ""
        do {
            let norm = SFTPPath.normalize(path)
            let listed = try await client.listDirectory(norm)
            currentPath = norm
            entries = listed
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    func reloadDirectory() async {
        await navigate(to: currentPath)
    }

    func createFolderNamed(_ rawName: String) async {
        guard let client else { return }
        do {
            let clean = try SFTPPath.validateSingleName(rawName)
            try await client.makeDirectory(SFTPPath.join(currentPath, clean))
            await reloadDirectory()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func renameEntry(_ entry: SFTPDirectoryEntry, to rawNewName: String) async {
        guard let client else { return }
        do {
            let clean = try SFTPPath.validateSingleName(rawNewName)
            let dest = SFTPPath.join(SFTPPath.parent(of: entry.path), clean)
            try await client.rename(from: entry.path, to: dest)
            await reloadDirectory()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func deleteEntry(_ entry: SFTPDirectoryEntry) async {
        guard let client else { return }
        do {
            if entry.kind == .directory {
                try await client.removeDirectoryRecursive(entry.path)
            } else {
                try await client.removeFile(entry.path)
            }
            await reloadDirectory()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - In-Memory Inline Preview (<= 256 KiB, Zero Temp Files)

    func makePreviewFetcher(
        for entry: SFTPDirectoryEntry
    ) -> @Sendable () async throws -> (data: Data, totalSize: UInt64?, truncated: Bool) {
        let routeTransport = transport
        let routeSSH = sshConfig
        let routePeerID = peerNodeID
        let remotePath = entry.path
        let expectedSize = entry.size
        return {
            try await Self.withDedicatedSFTPClient(
                transport: routeTransport,
                sshConfig: routeSSH,
                peerNodeID: routePeerID
            ) { worker in
                try await worker.readPrefix(
                    remotePath: remotePath,
                    maxBytes: MobileSFTPSyntaxHighlighter.maxPreviewBytes,
                    expectedSize: expectedSize
                )
            }
        }
    }

    // MARK: - 2-Way Concurrent Background Transfers

    func downloadEntry(_ entry: SFTPDirectoryEntry, forQuickLook: Bool) {
        guard client != nil else { return }
        let routeTransport = transport
        let routeSSH = sshConfig
        let routePeerID = peerNodeID
        let itemID = UUID()
        let localURL = uniqueLocalDownloadURL(for: entry, transferID: itemID)
        let remotePath = entry.path
        let expectedSize = entry.size

        transferQueue.enqueue(
            id: itemID,
            direction: .download,
            fileName: entry.name,
            remotePath: remotePath,
            totalBytes: expectedSize,
            onCompleted: {
                self.completedDownloads[itemID] = (url: localURL, forQuickLook: forQuickLook)
                if self.quickLookURL == nil && self.sharingFileURL == nil && self.inlinePreviewEntry == nil {
                    self.presentLocalDownload(url: localURL, forQuickLook: forQuickLook)
                }
            },
            operation: { reportProgress in
                try await Self.withDedicatedSFTPClient(
                    transport: routeTransport,
                    sshConfig: routeSSH,
                    peerNodeID: routePeerID
                ) { worker in
                    try await worker.downloadFile(
                        remotePath: remotePath,
                        expectedSize: expectedSize,
                        localURL: localURL
                    ) { done, total in
                        reportProgress(done, total)
                    }
                }
            }
        )
    }

    func uploadPickedFiles(_ urls: [URL]) {
        guard client != nil else { return }
        let targetFolder = currentPath
        let routeTransport = transport
        let routeSSH = sshConfig
        let routePeerID = peerNodeID

        for url in urls {
            let fileName = url.lastPathComponent
            let remoteDest = SFTPPath.join(targetFolder, fileName)
            let probed = url.startAccessingSecurityScopedResource()
            let knownSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64)
            if probed { url.stopAccessingSecurityScopedResource() }

            transferQueue.enqueue(
                direction: .upload,
                fileName: fileName,
                remotePath: remoteDest,
                totalBytes: knownSize,
                onCompleted: {
                    if self.currentPath == targetFolder {
                        Task { await self.reloadDirectory() }
                    }
                },
                operation: { reportProgress in
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                    try await Self.withDedicatedSFTPClient(
                        transport: routeTransport,
                        sshConfig: routeSSH,
                        peerNodeID: routePeerID
                    ) { worker in
                        try await worker.uploadFile(localURL: url, remotePath: remoteDest) { done, total in
                            reportProgress(done, total)
                        }
                    }
                }
            )
        }
    }

    func openCompletedDownload(id: UUID) {
        guard let record = completedDownloads[id] else { return }
        presentLocalDownload(url: record.url, forQuickLook: record.forQuickLook)
    }

    func pruneCompletedDownloadURLs() {
        let activeIDs = Set(transferQueue.items.map(\.id))
        let stale = completedDownloads.keys.filter { !activeIDs.contains($0) }
        for id in stale {
            if let removed = completedDownloads.removeValue(forKey: id) {
                let stillReferenced = completedDownloads.values.contains { $0.url == removed.url }
                if !stillReferenced && quickLookURL != removed.url && sharingFileURL?.url != removed.url {
                    try? FileManager.default.removeItem(at: removed.url.deletingLastPathComponent())
                }
            }
        }
    }

    func cleanupSessionPreviewDirectory() {
        completedDownloads.removeAll()
        try? FileManager.default.removeItem(at: sessionPreviewDir)
    }

    private func presentLocalDownload(url: URL, forQuickLook: Bool) {
        if forQuickLook {
            quickLookURL = url
        } else {
            sharingFileURL = IdentifiableSFTPFileURL(url: url)
        }
    }

    private func uniqueLocalDownloadURL(for entry: SFTPDirectoryEntry, transferID: UUID) -> URL {
        let digest = SHA256.hash(data: Data(entry.path.utf8))
        let tag = digest.prefix(4).map { String(format: "%02x", $0) }.joined()
        let slot = String(transferID.uuidString.prefix(8)).lowercased()
        return sessionPreviewDir
            .appendingPathComponent("\(tag)-\(slot)", isDirectory: true)
            .appendingPathComponent(entry.name, isDirectory: false)
    }

    /// Opens an isolated `MobileSFTPFDClient` for one transfer or preview read so cancellation
    /// tears down ONLY this socket without impacting sibling transfers or directory browsing.
    private nonisolated static func withDedicatedSFTPClient<T: Sendable>(
        transport: MobileChannelTransport,
        sshConfig: MobileBridgeSSHConfig,
        peerNodeID: String?,
        body: @Sendable (MobileSFTPFDClient) async throws -> T
    ) async throws -> T {
        let box = MobileSFTPCancellableClientBox()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let fd = try await MobileBridgeClient.shared.openSFTPSocketFD(
                transport: transport,
                sshConfig: sshConfig,
                peerNodeID: peerNodeID
            )
            if Task.isCancelled {
                _ = Darwin.close(fd)
                throw CancellationError()
            }
            let worker = try await MobileSFTPFDClient.connect(socketFD: fd)
            guard box.attach(worker) else {
                throw CancellationError()
            }
            defer {
                box.clear()
                worker.close()
            }
            return try await body(worker)
        } onCancel: {
            box.cancelAndClose()
        }
    }
}
