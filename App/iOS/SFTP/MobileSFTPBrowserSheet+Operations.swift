import Foundation
import SSHMonCore

// MARK: - SFTP Directory & File Transfer Operations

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

    func cancelActiveTransfer() {
        transferTask?.cancel()
        transferTask = nil
        activeTransferLabel = nil
        let targetDir = currentPath
        client?.close()
        client = nil
        Task {
            await reconnectDirectoryAfterCancel(targetPath: targetDir)
        }
    }

    private func reconnectDirectoryAfterCancel(targetPath: String) async {
        do {
            let fd = try await MobileBridgeClient.shared.openSFTPSocketFD(
                transport: transport,
                sshConfig: sshConfig,
                peerNodeID: peerNodeID
            )
            let sftp = try await MobileSFTPFDClient.connect(socketFD: fd)
            self.client = sftp
            self.entries = try await sftp.listDirectory(targetPath)
        } catch {
            // Leave `errorMessage` untouched unless user performs another explicit action
        }
    }

    func downloadEntry(_ entry: SFTPDirectoryEntry, forQuickLook: Bool) {
        guard let client else { return }
        transferTask?.cancel()
        transferFraction = 0
        activeTransferLabel = "正在下载 \(entry.name)…"

        transferTask = Task {
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("SSHMonSFTPPreview", isDirectory: true)
            let localURL = tempDir.appendingPathComponent(entry.name)
            do {
                try await client.downloadFile(
                    remotePath: entry.path,
                    expectedSize: entry.size,
                    localURL: localURL
                ) { done, total in
                    let frac = (total ?? 0) > 0 ? Double(done) / Double(total!) : 0
                    Task { @MainActor in
                        self.transferFraction = min(1.0, max(0, frac))
                    }
                }
                await MainActor.run {
                    self.activeTransferLabel = nil
                    if forQuickLook {
                        self.quickLookURL = localURL
                    } else {
                        self.sharingFileURL = IdentifiableSFTPFileURL(url: localURL)
                    }
                }
            } catch is CancellationError {
                await MainActor.run { self.activeTransferLabel = nil }
            } catch {
                guard !Task.isCancelled else {
                    await MainActor.run { self.activeTransferLabel = nil }
                    return
                }
                await MainActor.run {
                    self.activeTransferLabel = nil
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }

    func uploadPickedFiles(_ urls: [URL]) {
        guard let client else { return }
        let targetFolder = currentPath
        transferTask?.cancel()
        transferTask = Task {
            for url in urls {
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                let fileName = url.lastPathComponent
                let remoteDest = SFTPPath.join(targetFolder, fileName)
                await MainActor.run {
                    self.transferFraction = 0
                    self.activeTransferLabel = "正在上传 \(fileName)…"
                }
                do {
                    try await client.uploadFile(localURL: url, remotePath: remoteDest) { done, total in
                        let frac = total > 0 ? Double(done) / Double(total) : 1.0
                        Task { @MainActor in
                            self.transferFraction = min(1.0, max(0, frac))
                        }
                    }
                } catch is CancellationError {
                    break
                } catch {
                    await MainActor.run { self.errorMessage = error.localizedDescription }
                    break
                }
            }
            await MainActor.run { self.activeTransferLabel = nil }
            await reloadDirectory()
        }
    }
}
