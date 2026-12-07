import CryptoKit
import Darwin
import Foundation
import os
import SSHMonCore

/// Thread-safe dismissal token preventing unwinding background transfers from re-creating temp dirs.
final class MobileSFTPSessionLifetime: Sendable {
    private let invalidated = OSAllocatedUnfairLock(initialState: false)
    var isInvalidated: Bool { invalidated.withLock { $0 } }
    func invalidate() { invalidated.withLock { $0 = true } }
}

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
        let previewRoot = sessionPreviewDir
        let lifetime = sessionLifetime
        let localURL = Self.makeSafeDownloadURL(
            baseDir: previewRoot,
            remotePath: entry.path,
            fileName: entry.name,
            transferID: itemID
        )
        let slotDir = localURL.deletingLastPathComponent()
        let remotePath = entry.path
        let expectedSize = entry.size

        transferQueue.enqueue(
            id: itemID,
            direction: .download,
            fileName: entry.name,
            remotePath: remotePath,
            totalBytes: expectedSize,
            onCompleted: {
                guard !lifetime.isInvalidated else {
                    Self.removeSafelyIfInside(slotDir, root: previewRoot)
                    return
                }
                self.completedDownloads[itemID] = (url: localURL, forQuickLook: forQuickLook)
                if self.quickLookURL == nil && self.sharingFileURL == nil && self.inlinePreviewEntry == nil {
                    self.presentLocalDownload(url: localURL, forQuickLook: forQuickLook)
                }
            },
            operation: { reportProgress in
                guard !lifetime.isInvalidated else { throw CancellationError() }
                defer {
                    if lifetime.isInvalidated {
                        Self.removeSafelyIfInside(slotDir, root: previewRoot)
                        try? FileManager.default.removeItem(at: previewRoot)
                    }
                }
                try await Self.withDedicatedSFTPClient(
                    transport: routeTransport,
                    sshConfig: routeSSH,
                    peerNodeID: routePeerID
                ) { worker in
                    guard !lifetime.isInvalidated else { throw CancellationError() }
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
        let lifetime = sessionLifetime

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
                    guard !lifetime.isInvalidated, self.currentPath == targetFolder else { return }
                    Task { await self.reloadDirectory() }
                },
                operation: { reportProgress in
                    guard !lifetime.isInvalidated else { throw CancellationError() }
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                    try await Self.withDedicatedSFTPClient(
                        transport: routeTransport,
                        sshConfig: routeSSH,
                        peerNodeID: routePeerID
                    ) { worker in
                        guard !lifetime.isInvalidated else { throw CancellationError() }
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
                    let slotDir = removed.url.standardizedFileURL.deletingLastPathComponent()
                    Self.removeSafelyIfInside(slotDir, root: sessionPreviewDir)
                }
            }
        }
    }

    func teardownSession() {
        sessionLifetime.invalidate()
        transferQueue.cancelAll(clearJobs: true)
        client?.close()
        client = nil
        completedDownloads.removeAll()
        try? FileManager.default.removeItem(at: sessionPreviewDir)
        if let token = meshDemandToken {
            MobileLifecycleCoordinator.shared.releaseMeshDemand(token)
            meshDemandToken = nil
        }
    }

    private func presentLocalDownload(url: URL, forQuickLook: Bool) {
        if forQuickLook {
            quickLookURL = url
        } else {
            sharingFileURL = IdentifiableSFTPFileURL(url: url)
        }
    }

    /// Sanitizes an untrusted remote SFTP filename into a single flat basename (`<= 200` UTF-8 bytes)
    /// preventing path traversal (`../`, `/`, `\`, `:`, NUL, controls) and `ENAMETOOLONG` with `.sshmon-part`.
    nonisolated static func sanitizeDownloadFileName(_ raw: String, maxUTF8Bytes: Int = 200) -> String {
        var cleanedScalars = String.UnicodeScalarView()
        cleanedScalars.reserveCapacity(raw.unicodeScalars.count)
        for scalar in raw.unicodeScalars {
            let v = scalar.value
            if scalar == "/" || scalar == "\\" || scalar == ":" || v == 0 || v < 0x20 || v == 0x7F
                || scalar.properties.generalCategory == .control {
                cleanedScalars.append("_")
            } else {
                cleanedScalars.append(scalar)
            }
        }
        let replaced = String(cleanedScalars).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !replaced.isEmpty, replaced != ".", replaced != ".." else {
            return "download"
        }
        if replaced.utf8.count <= maxUTF8Bytes { return replaced }

        let ns = replaced as NSString
        let ext = ns.pathExtension
        let suffix = (!ext.isEmpty && ext.utf8.count <= 32 && ext.utf8.count + 1 < maxUTF8Bytes) ? ".\(ext)" : ""
        let stemSource = suffix.isEmpty ? replaced : String(replaced.dropLast(suffix.count))
        let stemBudget = max(1, maxUTF8Bytes - suffix.utf8.count)
        var stem = ""
        for ch in stemSource {
            let nextBytes = String(ch).utf8.count
            if stem.utf8.count + nextBytes > stemBudget { break }
            stem.append(ch)
        }
        let result = (stem.isEmpty || stem == "." || stem == "..") ? "download\(suffix)" : "\(stem)\(suffix)"
        return result.utf8.count <= maxUTF8Bytes ? result : "download"
    }

    nonisolated static func makeSafeDownloadURL(
        baseDir: URL,
        remotePath: String,
        fileName: String,
        transferID: UUID
    ) -> URL {
        let root = baseDir.standardizedFileURL
        let digest = SHA256.hash(data: Data(remotePath.utf8))
        let tag = digest.prefix(4).map { String(format: "%02x", $0) }.joined()
        let slot = String(transferID.uuidString.prefix(8)).lowercased()
        let slotDir = root.appendingPathComponent("\(tag)-\(slot)", isDirectory: true).standardizedFileURL
        let safeName = sanitizeDownloadFileName(fileName)
        let candidate = slotDir.appendingPathComponent(safeName, isDirectory: false).standardizedFileURL
        guard candidate.deletingLastPathComponent() == slotDir, isStrictlyInside(candidate, root: root) else {
            return slotDir.appendingPathComponent("download", isDirectory: false)
        }
        return candidate
    }

    nonisolated static func isStrictlyInside(_ target: URL, root: URL) -> Bool {
        let targetPath = target.standardizedFileURL.path
        let rootPath = root.standardizedFileURL.path
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        return targetPath.count > prefix.count && targetPath.hasPrefix(prefix)
    }

    private nonisolated static func removeSafelyIfInside(_ target: URL, root: URL) {
        guard isStrictlyInside(target, root: root) else { return }
        try? FileManager.default.removeItem(at: target.standardizedFileURL)
    }

    /// Opens an isolated `MobileSFTPFDClient` for one transfer or preview read.
    /// Attaches the client BEFORE `performHandshake()` so cancellation immediately shuts down the FD.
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
            let worker = try MobileSFTPFDClient(socketFD: fd)
            guard box.attach(worker) else {
                throw CancellationError()
            }
            defer {
                box.clear()
                worker.close()
            }
            try await worker.performHandshake()
            return try await body(worker)
        } onCancel: {
            box.cancelAndClose()
        }
    }
}
