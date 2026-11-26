import Foundation
import SSHMonCore
import SSHMonSSHMac

extension SSHSFTPSession {
    // MARK: - File Management Actions (Folder, Rename, Delete, Chmod, Text Editor)

    func createFolder(named rawName: String) async -> Bool {
        let validName: String
        do {
            validName = try SFTPPath.validateSingleName(rawName)
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
        let targetPath = SFTPPath.join(currentPath, validName)
        if isDemo {
            var list = demoFileSystem[currentPath] ?? []
            guard !list.contains(where: { $0.name == validName }) else {
                errorMessage = "同名项目「\(validName)」已存在。"
                return false
            }
            let created = SFTPDirectoryEntry(
                name: validName,
                path: targetPath,
                kind: .directory,
                targetIsDirectory: true,
                size: nil,
                permissions: 0o040755,
                modifiedAt: Date()
            )
            list.append(created)
            demoFileSystem[currentPath] = list
            demoFileSystem[targetPath] = []
            entries = list
            selectedPaths = [targetPath]
            errorMessage = ""
            statusMessage = "已新建文件夹「\(validName)」"
            return true
        }
        guard let activeClient = client, status == .connected else {
            errorMessage = "SFTP 尚未连接。"
            return false
        }
        do {
            try await activeClient.makeDirectory(targetPath)
            await loadDirectoryInternal(path: currentPath, recordHistory: false)
            selectedPaths = [targetPath]
            statusMessage = "已新建文件夹「\(validName)」"
            return true
        } catch {
            errorMessage = SSHOutputSanitizer.clean(error.localizedDescription)
            return false
        }
    }

    func renameEntry(_ entry: SFTPDirectoryEntry, to rawNewName: String) async -> Bool {
        let validName: String
        do {
            validName = try SFTPPath.validateSingleName(rawNewName)
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
        guard validName != entry.name else { return true }
        let parentDir = SFTPPath.parent(of: entry.path)
        let newPath = SFTPPath.join(parentDir, validName)
        if isDemo {
            var list = demoFileSystem[parentDir] ?? []
            guard !list.contains(where: { $0.name == validName }) else {
                errorMessage = "同名项目「\(validName)」已存在。"
                return false
            }
            if let index = list.firstIndex(where: { $0.path == entry.path }) {
                list[index] = SFTPDirectoryEntry(
                    name: validName,
                    path: newPath,
                    kind: entry.kind,
                    targetIsDirectory: entry.targetIsDirectory,
                    size: entry.size,
                    permissions: entry.permissions,
                    modifiedAt: Date()
                )
                demoFileSystem[parentDir] = list
                if entry.kind == .directory, let children = demoFileSystem.removeValue(forKey: entry.path) {
                    demoFileSystem[newPath] = children
                }
                if let text = demoTextContents.removeValue(forKey: entry.path) {
                    demoTextContents[newPath] = text
                }
                if parentDir == currentPath { entries = list }
                selectedPaths = [newPath]
            }
            errorMessage = ""
            statusMessage = "已重命名为「\(validName)」"
            return true
        }
        guard let activeClient = client, status == .connected else {
            errorMessage = "SFTP 尚未连接。"
            return false
        }
        do {
            try await activeClient.rename(from: entry.path, to: newPath)
            await loadDirectoryInternal(path: currentPath, recordHistory: false)
            selectedPaths = [newPath]
            statusMessage = "已重命名为「\(validName)」"
            return true
        } catch {
            errorMessage = SSHOutputSanitizer.clean(error.localizedDescription)
            return false
        }
    }

    func changePermissions(for entry: SFTPDirectoryEntry, octalString: String) async -> Bool {
        guard let parsed = SFTPDirectoryEntry.parseOctalPermissions(octalString) else {
            errorMessage = "请输入有效的八进制权限（如 644、755、0600）。"
            return false
        }
        if isDemo {
            let parentDir = SFTPPath.parent(of: entry.path)
            if var list = demoFileSystem[parentDir],
               let index = list.firstIndex(where: { $0.path == entry.path }) {
                let typeBits = (entry.permissions ?? (entry.kind == .directory ? 0o040000 : 0o100000)) & 0o170000
                list[index] = SFTPDirectoryEntry(
                    name: entry.name,
                    path: entry.path,
                    kind: entry.kind,
                    targetIsDirectory: entry.targetIsDirectory,
                    size: entry.size,
                    permissions: typeBits | parsed,
                    modifiedAt: entry.modifiedAt
                )
                demoFileSystem[parentDir] = list
                if parentDir == currentPath { entries = list }
            }
            errorMessage = ""
            statusMessage = "已更新「\(entry.name)」权限为 \(String(format: "%03o", parsed))"
            return true
        }
        guard let activeClient = client, status == .connected else {
            errorMessage = "SFTP 尚未连接。"
            return false
        }
        do {
            try await activeClient.setPermissions(entry.path, permissions: parsed)
            await loadDirectoryInternal(path: currentPath, recordHistory: false)
            statusMessage = "已更新「\(entry.name)」权限为 \(String(format: "%03o", parsed))"
            return true
        } catch {
            errorMessage = SSHOutputSanitizer.clean(error.localizedDescription)
            return false
        }
    }

    func openTextEditor(for entry: SFTPDirectoryEntry) {
        guard !entry.navigatesAsDirectory else { return }
        if let sz = entry.size, sz > SSHSFTPClient.maxEditableTextBytes {
            errorMessage = SFTPError.fileTooLargeForEditor(SSHSFTPClient.maxEditableTextBytes).localizedDescription
            return
        }
        if isDemo {
            let content = demoTextContents[entry.path] ?? "# \(entry.name)\n# Path: \(entry.path)\n"
            editingDocument = EditingDocument(
                entry: entry,
                originalText: content,
                draftText: content,
                permissions: entry.permissions
            )
            errorMessage = ""
            return
        }
        guard let activeClient = client, status == .connected else {
            errorMessage = "SFTP 尚未连接。"
            return
        }
        textEditorTask?.cancel()
        let requestID = UUID()
        let expectedGeneration = generation
        textEditorRequestID = requestID
        isLoadingDocument = true
        errorMessage = ""
        textEditorTask = Task { @MainActor [weak self] in
            let result: Result<(String, UInt32?), Error>
            do {
                let loaded = try await activeClient.readTextFile(entry.path)
                result = .success((loaded.text, loaded.permissions))
            } catch {
                result = .failure(error)
            }
            // Drop stale loads: a newer open request, a closed editor, or a
            // reconnect (generation bump) must never resurrect an old document.
            guard let self,
                  !Task.isCancelled,
                  self.textEditorRequestID == requestID,
                  self.generation == expectedGeneration else { return }
            self.textEditorTask = nil
            self.isLoadingDocument = false
            switch result {
            case .success(let (text, perms)):
                self.editingDocument = EditingDocument(
                    entry: entry,
                    originalText: text,
                    draftText: text,
                    permissions: perms ?? entry.permissions
                )
            case .failure(let error):
                self.errorMessage = SSHOutputSanitizer.clean(error.localizedDescription)
            }
        }
    }

    func cancelPendingTextEditorLoad() {
        textEditorTask?.cancel()
        textEditorTask = nil
        textEditorRequestID = nil
        isLoadingDocument = false
    }

    func saveEditingDocument() async -> Bool {
        guard var doc = editingDocument, !doc.isSaving else { return false }
        doc.isSaving = true
        editingDocument = doc
        let content = doc.draftText
        let targetEntry = doc.entry
        if isDemo {
            demoTextContents[targetEntry.path] = content
            let byteCount = UInt64(content.utf8.count)
            let parentDir = SFTPPath.parent(of: targetEntry.path)
            if var list = demoFileSystem[parentDir],
               let idx = list.firstIndex(where: { $0.path == targetEntry.path }) {
                list[idx] = SFTPDirectoryEntry(
                    name: targetEntry.name,
                    path: targetEntry.path,
                    kind: targetEntry.kind,
                    targetIsDirectory: targetEntry.targetIsDirectory,
                    size: byteCount,
                    permissions: targetEntry.permissions,
                    modifiedAt: Date()
                )
                demoFileSystem[parentDir] = list
                if parentDir == currentPath { entries = list }
            }
            doc.originalText = content
            doc.isSaving = false
            editingDocument = doc
            statusMessage = "已保存：\(targetEntry.name)"
            return true
        }
        guard let activeClient = client, status == .connected else {
            doc.isSaving = false
            editingDocument = doc
            errorMessage = "SFTP 尚未连接。"
            return false
        }
        do {
            try await activeClient.writeTextFile(content, to: targetEntry.path, permissions: doc.permissions)
            doc.originalText = content
            doc.isSaving = false
            editingDocument = doc
            statusMessage = "已保存写回：\(targetEntry.name)"
            await loadDirectoryInternal(path: currentPath, recordHistory: false)
            return true
        } catch {
            doc.isSaving = false
            editingDocument = doc
            errorMessage = SSHOutputSanitizer.clean(error.localizedDescription)
            return false
        }
    }

    func closeTextEditor() {
        cancelPendingTextEditorLoad()
        editingDocument = nil
    }

    func deleteEntries(_ targets: [SFTPDirectoryEntry]) async -> Bool {
        guard !targets.isEmpty else { return true }
        if isDemo {
            let removedSet = Set(targets.map(\.path))
            var list = demoFileSystem[currentPath] ?? []
            list.removeAll { removedSet.contains($0.path) }
            demoFileSystem[currentPath] = list
            for item in targets {
                demoTextContents.removeValue(forKey: item.path)
                if item.kind == .directory {
                    demoFileSystem.removeValue(forKey: item.path)
                }
            }
            entries = list
            selectedPaths.subtract(removedSet)
            errorMessage = ""
            statusMessage = "已删除 \(targets.count) 项"
            return true
        }
        guard let activeClient = client, status == .connected else {
            errorMessage = "SFTP 尚未连接。"
            return false
        }
        do {
            for item in targets {
                if item.kind == .directory {
                    try await activeClient.removeDirectoryRecursive(item.path)
                } else {
                    try await activeClient.removeFile(item.path)
                }
            }
            await loadDirectoryInternal(path: currentPath, recordHistory: false)
            statusMessage = "已删除 \(targets.count) 项"
            return true
        } catch {
            await loadDirectoryInternal(path: currentPath, recordHistory: false)
            errorMessage = SSHOutputSanitizer.clean(error.localizedDescription)
            return false
        }
    }
}
