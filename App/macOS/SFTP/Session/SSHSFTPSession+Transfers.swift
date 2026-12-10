import AppKit
import Foundation
import SSHMonCore
import SSHMonSSHMac

extension SSHSFTPSession {
    // MARK: - Upload Conflict Protection & Transfer Entrypoints

    func promptUploadPicker(in window: NSWindow?) {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.title = "选择要上传的文件或文件夹"
        panel.message = "上传至远端目录：\(currentPath)"
        panel.prompt = "上传"
        let targetDir = currentPath
        panel.presentNonBlocking(attachedTo: window ?? NSApp.keyWindow) { [weak self] response in
            guard response == .OK else { return }
            self?.requestUploadURLs(panel.urls, destinationDirectory: targetDir)
        }
    }

    /// Checks for existing remote entries in the target directory before uploading;
    /// presents an inline confirmation bar if any filenames collide.
    func requestUploadURLs(_ urls: [URL], destinationDirectory: String? = nil) {
        let remoteDir = SFTPPath.normalize(destinationDirectory ?? currentPath)
        let validURLs = urls.filter { $0.isFileURL }
        guard !validURLs.isEmpty else { return }

        if remoteDir == currentPath {
            let existingNames = Set(entries.map(\.name))
            let conflicts = validURLs.map(\.lastPathComponent).filter { existingNames.contains($0) }
            if !conflicts.isEmpty {
                pendingUploadConflict = PendingUploadConflict(
                    urls: validURLs,
                    destinationDirectory: remoteDir,
                    conflictingNames: conflicts
                )
                return
            }
            uploadURLs(validURLs, destinationDirectory: remoteDir)
            return
        }

        if isDemo {
            let existingNames = Set((demoFileSystem[remoteDir] ?? []).map(\.name))
            let conflicts = validURLs.map(\.lastPathComponent).filter { existingNames.contains($0) }
            if !conflicts.isEmpty {
                pendingUploadConflict = PendingUploadConflict(
                    urls: validURLs,
                    destinationDirectory: remoteDir,
                    conflictingNames: conflicts
                )
                return
            }
            uploadURLs(validURLs, destinationDirectory: remoteDir)
            return
        }

        guard status == .connected, let activeClient = client else {
            errorMessage = "请先连接 SFTP 后再拖拽上传文件。"
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let remoteItems: [SFTPDirectoryEntry]
            do {
                remoteItems = try await activeClient.listDirectory(remoteDir)
            } catch {
                guard self.client === activeClient else { return }
                self.errorMessage = Self.presentConnectionError(error)
                return
            }
            guard self.client === activeClient else { return }
            let existingNames = Set(remoteItems.map(\.name))
            let conflicts = validURLs.map(\.lastPathComponent).filter { existingNames.contains($0) }
            if !conflicts.isEmpty {
                self.pendingUploadConflict = PendingUploadConflict(
                    urls: validURLs,
                    destinationDirectory: remoteDir,
                    conflictingNames: conflicts
                )
            } else {
                self.uploadURLs(validURLs, destinationDirectory: remoteDir)
            }
        }
    }

    func resolveUploadConflict(_ resolution: UploadConflictResolution) {
        guard let conflict = pendingUploadConflict else { return }
        pendingUploadConflict = nil

        switch resolution {
        case .overwrite:
            uploadURLs(conflict.urls, destinationDirectory: conflict.destinationDirectory)

        case .skipExisting:
            let conflictSet = Set(conflict.conflictingNames)
            let remaining = conflict.urls.filter { !conflictSet.contains($0.lastPathComponent) }
            if remaining.isEmpty {
                statusMessage = "已跳过同名文件"
            } else {
                uploadURLs(remaining, destinationDirectory: conflict.destinationDirectory)
            }

        case .keepBoth:
            var occupied: Set<String>
            if conflict.destinationDirectory == currentPath {
                occupied = Set(entries.map(\.name))
            } else if isDemo {
                occupied = Set((demoFileSystem[conflict.destinationDirectory] ?? []).map(\.name))
            } else {
                occupied = Set(conflict.conflictingNames)
            }
            var overrides: [URL: String] = [:]
            for url in conflict.urls {
                let original = url.lastPathComponent
                let unique = SFTPDirectoryEntry.uniqueNonConflictingName(original, existingNames: occupied)
                occupied.insert(unique)
                if unique != original {
                    overrides[url] = unique
                }
            }
            uploadURLs(conflict.urls, destinationDirectory: conflict.destinationDirectory, overrideNames: overrides)
        }
    }

    func dismissUploadConflict() {
        pendingUploadConflict = nil
    }

    func uploadURLs(
        _ urls: [URL],
        destinationDirectory: String? = nil,
        overrideNames: [URL: String] = [:]
    ) {
        let remoteDir = SFTPPath.normalize(destinationDirectory ?? currentPath)
        let validURLs = urls.filter { $0.isFileURL }
        guard !validURLs.isEmpty else { return }

        if isDemo {
            for url in validURLs {
                let name = overrideNames[url] ?? url.lastPathComponent
                let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                let size = UInt64(max(0, (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 4_096))
                let remotePath = SFTPPath.join(remoteDir, name)
                let transferID = UUID()
                transfers.insert(TransferItem(
                    id: transferID,
                    name: name,
                    direction: .upload,
                    remotePath: remotePath,
                    localURL: url,
                    transferredBytes: size,
                    totalBytes: size,
                    speedBytesPerSecond: 0,
                    state: .completed(localURL: url),
                    startedAt: Date()
                ), at: 0)
                if !isDir, let text = try? String(contentsOf: url, encoding: .utf8) {
                    demoTextContents[remotePath] = text
                }
                var list = demoFileSystem[remoteDir] ?? []
                list.removeAll { $0.name == name }
                list.append(SFTPDirectoryEntry(
                    name: name,
                    path: remotePath,
                    kind: isDir ? .directory : .regularFile,
                    targetIsDirectory: isDir,
                    size: isDir ? nil : size,
                    permissions: isDir ? 0o040755 : 0o100644,
                    modifiedAt: Date()
                ))
                demoFileSystem[remoteDir] = list
                if isDir && demoFileSystem[remotePath] == nil {
                    demoFileSystem[remotePath] = []
                }
                if remoteDir == currentPath {
                    entries = list
                }
            }
            statusMessage = "DEMO · 已上传 \(validURLs.count) 项至 \(remoteDir)"
            return
        }

        guard status == .connected, client != nil else {
            errorMessage = "请先连接 SFTP 后再拖拽上传文件。"
            return
        }

        for url in validURLs {
            let itemID = UUID()
            let customName = overrideNames[url]
            let displayName = customName ?? url.lastPathComponent
            let remotePath = SFTPPath.join(remoteDir, displayName)
            let initialTotal = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { UInt64(max(0, $0)) }
            let item = TransferItem(
                id: itemID,
                name: displayName,
                direction: .upload,
                remotePath: remotePath,
                localURL: url,
                transferredBytes: 0,
                totalBytes: initialTotal,
                speedBytesPerSecond: 0,
                state: .queued,
                startedAt: Date()
            )
            transfers.insert(item, at: 0)
            trimTransfersIfNeeded()

            enqueueTransferJob(id: itemID, onFinish: nil) { [weak self] in
                Task { [weak self] in
                    guard let self, let activeClient = self.client else {
                        await MainActor.run { [weak self] in
                            self?.finishTransfer(id: itemID, state: .failed("SFTP 连接已断开。"), error: SFTPError.disconnected)
                        }
                        return
                    }
                    let throttler = TransferProgressThrottler()
                    do {
                        try await activeClient.uploadItem(
                            localURL: url,
                            remoteParentDirectory: remoteDir,
                            overrideName: customName
                        ) { [weak self] current, total in
                            guard let sample = throttler.record(transferred: current, total: total) else { return }
                            Task { @MainActor [weak self] in
                                self?.updateTransferProgress(id: itemID, transferred: sample.bytes, total: sample.total, speed: sample.speed)
                            }
                        }
                        await MainActor.run { [weak self] in
                            guard let self, self.runningTransferTasks[itemID] != nil else { return }
                            self.finishTransfer(id: itemID, state: .completed(localURL: url), error: nil)
                            self.statusMessage = "上传完成：\(displayName)"
                            if self.currentPath == remoteDir {
                                self.refresh()
                            }
                        }
                    } catch {
                        await MainActor.run { [weak self] in
                            self?.handleTransferTaskError(id: itemID, error: error)
                        }
                    }
                }
            }
        }
    }

    func promptAndDownload(entries targets: [SFTPDirectoryEntry], in window: NSWindow?) {
        guard !targets.isEmpty else { return }
        NSApp.activate(ignoringOtherApps: true)
        let defaultDir = Self.defaultDownloadsDirectoryURL()

        if targets.count == 1, let single = targets.first, !single.navigatesAsDirectory {
            let savePanel = NSSavePanel()
            savePanel.directoryURL = defaultDir
            savePanel.nameFieldStringValue = single.name
            savePanel.canCreateDirectories = true
            savePanel.title = "下载文件到本地"
            savePanel.message = "默认保存至「下载」文件夹，可直接确定下载或修改保存位置"
            savePanel.prompt = "确定下载"
            savePanel.presentNonBlocking(attachedTo: window ?? NSApp.keyWindow) { [weak self] response in
                guard response == .OK, let destinationURL = savePanel.url else { return }
                self?.downloadSingleEntry(single, toExactLocalURL: destinationURL)
            }
        } else {
            let openPanel = NSOpenPanel()
            openPanel.directoryURL = defaultDir
            openPanel.canChooseFiles = false
            openPanel.canChooseDirectories = true
            openPanel.canCreateDirectories = true
            openPanel.allowsMultipleSelection = false
            openPanel.title = "选择下载保存文件夹"
            if targets.count == 1, let single = targets.first {
                openPanel.message = "将文件夹「\(single.name)」下载到所选位置（默认：下载文件夹）"
            } else {
                openPanel.message = "将选中的 \(targets.count) 个项目下载到所选位置（默认：下载文件夹）"
            }
            openPanel.prompt = "确定下载"
            openPanel.presentNonBlocking(attachedTo: window ?? NSApp.keyWindow) { [weak self] response in
                guard response == .OK, let parentFolderURL = openPanel.url else { return }
                self?.downloadEntries(targets, intoDirectory: parentFolderURL)
            }
        }
    }

    func downloadEntries(_ targets: [SFTPDirectoryEntry], intoDirectory directoryURL: URL) {
        var rejectedNames: [String] = []
        for entry in targets {
            // Reject remote names containing `/`, `..` or NUL so a hostile server
            // cannot write outside the chosen download folder.
            guard (try? SFTPPath.validateSingleName(entry.name)) != nil else {
                rejectedNames.append(cleanLabel(entry.name))
                continue
            }
            let dest = directoryURL.appendingPathComponent(entry.name, isDirectory: entry.navigatesAsDirectory)
            downloadSingleEntry(entry, toExactLocalURL: dest)
        }
        if !rejectedNames.isEmpty {
            errorMessage = "已跳过名称不安全的远端项目：\(rejectedNames.joined(separator: "、"))"
        }
    }

    /// Used by `NSFilePromiseProvider` when a user drags a file directly out of SFTP onto Finder/Desktop.
    func downloadEntryForFilePromise(_ entry: SFTPDirectoryEntry, toExactLocalURL destinationURL: URL) async throws {
        try await withCheckedThrowingContinuation { continuation in
            downloadSingleEntry(entry, toExactLocalURL: destinationURL) { result in
                continuation.resume(with: result)
            }
        }
    }
}
