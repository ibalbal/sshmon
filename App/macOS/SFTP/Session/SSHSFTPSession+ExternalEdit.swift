import AppKit
import Foundation
import UniformTypeIdentifiers
import SSHMonCore
import SSHMonSSHMac

extension SSHSFTPSession {
    // MARK: - External Local Editor (save-to-upload)

    @discardableResult
    func openInExternalEditor(
        _ entry: SFTPDirectoryEntry,
        applicationURL: URL? = nil,
        jumpLocation: SFTPEditorJumpLocation? = nil,
        launchApplication: Bool = true
    ) async -> ExternalEditItem? {
        guard !entry.navigatesAsDirectory else { return nil }
        if let knownSize = entry.size, knownSize > SFTPExternalEditManager.maxExternalEditBytes {
            errorMessage = SFTPExternalEditManager.fileTooLargeMessage
            return nil
        }
        if !isDemo {
            guard status == .connected, (client != nil || activeTestingExternalSyncTransport != nil) else {
                errorMessage = "SFTP 尚未连接。"
                return nil
            }
        }
        errorMessage = ""
        statusMessage = "正在拉取文件至本机编辑器：\(entry.name)…"
        do {
            let item = try await externalEditManager.startStreamingExternalEdit(
                for: entry,
                applicationURL: applicationURL,
                jumpLocation: jumpLocation,
                launchApplication: launchApplication,
                downloader: { [weak self] target, localURL in
                    guard let self else { throw SFTPError.cancelled }
                    try await self.downloadFileForStaging(
                        target,
                        to: localURL,
                        maxBytes: SFTPExternalEditManager.maxExternalEditBytes,
                        oversizeError: SFTPStagingSecurityError.fileTooLargeForExternalEdit(SFTPExternalEditManager.maxExternalEditBytes)
                    )
                },
                fileUploader: { [weak self] target, localURL, byteCount in
                    guard let self else { throw SFTPError.cancelled }
                    try await self.uploadExternallyEditedFile(target, localURL: localURL, byteCount: byteCount)
                }
            )
            let lineSuffix = jumpLocation?.line.map { ":\($0)" } ?? ""
            statusMessage = "已用本机应用打开（保存自动回传）：\(entry.name)\(lineSuffix)"
            return item
        } catch {
            statusMessage = ""
            errorMessage = SSHOutputSanitizer.clean(error.localizedDescription)
            return nil
        }
    }

    func promptOpenWithApplicationAndEdit(_ entry: SFTPDirectoryEntry, in window: NSWindow?) {
        guard !entry.navigatesAsDirectory else { return }
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.allowedContentTypes = [.applicationBundle, .application]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.title = "选择本机应用打开编辑"
        panel.message = "打开「\(entry.name)」，保存后将自动回传至 \(entry.path)"
        panel.prompt = "打开编辑"
        panel.presentNonBlocking(attachedTo: window ?? NSApp.keyWindow) { [weak self] response in
            guard response == .OK, let appURL = panel.url else { return }
            Task { @MainActor [weak self] in
                _ = await self?.openInExternalEditor(entry, applicationURL: appURL)
            }
        }
    }

    func stopExternalEdit(_ id: UUID) {
        let name = activeExternalEdits.first(where: { $0.id == id })?.fileName
        externalEditManager.stopWatching(id)
        if let name {
            statusMessage = "已停止自动回传监听：\(name)"
        }
    }

    func stopAllExternalEdits() {
        guard !activeExternalEdits.isEmpty else { return }
        externalEditManager.stopAll()
        statusMessage = "已停止全部外部编辑监听"
    }

    func uploadExternallyEditedFile(
        _ entry: SFTPDirectoryEntry,
        localURL: URL,
        byteCount: UInt64
    ) async throws {
        let parentDir = SFTPPath.parent(of: entry.path)

        if isDemo {
            let localPath = localURL.path
            let maxBytes = SFTPExternalEditManager.maxExternalEditBytes
            let data = try await Task.detached(priority: .utility) {
                try SFTPExternalEditFileInspector.readVerifiedData(at: localPath, maxBytes: maxBytes)
            }.value
            let actualByteCount = UInt64(data.count)
            demoBinaryContents[entry.path] = data
            if let decoded = String(data: data, encoding: .utf8) {
                demoTextContents[entry.path] = decoded
            } else {
                demoTextContents.removeValue(forKey: entry.path)
            }
            if var list = demoFileSystem[parentDir],
               let idx = list.firstIndex(where: { $0.path == entry.path }) {
                list[idx] = SFTPDirectoryEntry(
                    name: entry.name,
                    path: entry.path,
                    kind: entry.kind,
                    targetIsDirectory: entry.targetIsDirectory,
                    size: actualByteCount,
                    permissions: entry.permissions,
                    modifiedAt: Date()
                )
                demoFileSystem[parentDir] = list
                if SFTPPath.normalize(currentPath) == parentDir {
                    entries = list
                }
            }
            errorMessage = ""
            statusMessage = "已自动回传远端：\(entry.name)"
            return
        }

        activeExternalUploadCount += 1
        syncSystemSleepAssertion()
        defer {
            activeExternalUploadCount = max(0, activeExternalUploadCount - 1)
            syncSystemSleepAssertion()
        }

        var transport = try await ensureExternalSyncTransport()
        syncSystemSleepAssertion()
        do {
            try await transport.uploadExternallyEdited(localURL: localURL, remotePath: entry.path)
        } catch {
            guard Self.isDisconnectedUploadFailure(error, transportIsConnected: transport.isConnected) else {
                throw error
            }
            stopClientOnly()
            if status == .connected {
                status = .idle
            }
            transport = try await ensureExternalSyncTransport()
            syncSystemSleepAssertion()
            try await transport.uploadExternallyEdited(localURL: localURL, remotePath: entry.path)
        }

        if let perms = entry.permissions {
            try? await transport.applyPermissions(perms & 0o7777, remotePath: entry.path)
        }
        if SFTPPath.normalize(currentPath) == parentDir, client != nil {
            await loadDirectoryInternal(path: currentPath, recordHistory: false)
        }
        errorMessage = ""
        statusMessage = "已自动回传远端：\(entry.name)"
    }
}
