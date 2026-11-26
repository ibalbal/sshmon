import Darwin
import Foundation
import SSHMonCore
import SSHMonSSHMac

extension SFTPExternalEditManager {
    // MARK: - DispatchSource Dual Directory + File Watcher

    func armDirectoryWatcher(for context: WatchContext) {
        context.directorySource?.cancel()
        context.directorySource = nil

        let dirFD = Darwin.open(context.watchDirectoryURL.path, O_EVTONLY)
        guard dirFD >= 0 else { return }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: dirFD,
            eventMask: [.write, .rename, .attrib, .extend],
            queue: .main
        )
        let watchID = context.id
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.scheduleDebouncedSync(for: watchID)
            }
        }
        source.setCancelHandler {
            Darwin.close(dirFD)
        }
        context.directorySource = source
        source.resume()
    }

    func armFileWatcher(for context: WatchContext) {
        context.fileSource?.cancel()
        context.fileSource = nil
        context.needsFileSourceRearm = false

        var st = stat()
        guard lstat(context.localURL.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == getuid() else {
            context.needsFileSourceRearm = true
            return
        }
        if (st.st_mode & 0o077) != 0 {
            _ = Darwin.chmod(context.localURL.path, mode_t(0o600))
        }
        context.trackedInode = st.st_ino

        let fileFD = Darwin.open(context.localURL.path, O_EVTONLY)
        guard fileFD >= 0 else {
            context.needsFileSourceRearm = true
            return
        }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fileFD,
            eventMask: [.write, .extend, .attrib, .rename, .delete, .link, .revoke],
            queue: .main
        )
        let watchID = context.id
        source.setEventHandler { [weak self, weak source] in
            let flags = source?.data ?? []
            MainActor.assumeIsolated {
                guard let self, let ctx = self.watches[watchID], !ctx.isStopped else { return }
                if !flags.intersection([.rename, .delete, .link, .revoke]).isEmpty {
                    ctx.needsFileSourceRearm = true
                }
                self.scheduleDebouncedSync(for: watchID)
            }
        }
        source.setCancelHandler {
            Darwin.close(fileFD)
        }
        context.fileSource = source
        source.resume()
    }

    func scheduleDebouncedSync(for watchID: UUID) {
        guard let context = watches[watchID], !context.isStopped else { return }
        context.debounceTask?.cancel()
        let delayNanoseconds = UInt64(max(0.02, debounceInterval) * 1_000_000_000)
        context.debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delayNanoseconds)
            guard !Task.isCancelled else { return }
            await self?.evaluateAndSyncIfNeeded(watchID: watchID)
        }
    }

    func evaluateAndSyncIfNeeded(watchID: UUID) async {
        guard let context = watches[watchID], !context.isStopped else { return }

        // If an atomic-save editor briefly unlinked the target before renaming the temp file into place,
        // wait once briefly; directorySource will also fire again when rename completes.
        var fileStat = stat()
        if lstat(context.localURL.path, &fileStat) != 0 {
            context.needsFileSourceRearm = true
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled, watches[watchID] != nil, !context.isStopped else { return }
            guard lstat(context.localURL.path, &fileStat) == 0 else { return }
        }

        // Security check: refuse symlinks, non-regular files, or foreign-owned files.
        guard (fileStat.st_mode & S_IFMT) == S_IFREG,
              fileStat.st_uid == getuid() else {
            updateItemState(id: watchID) {
                $0.lastError = "本地暂存文件安全校验未通过，已跳过回传。"
            }
            return
        }

        let currentSize = UInt64(max(0, fileStat.st_size))
        guard currentSize <= Self.maxExternalEditBytes else {
            updateItemState(id: watchID) {
                $0.lastError = Self.fileTooLargeMessage
            }
            return
        }

        // Re-arm file descriptor watcher whenever the inode changed (atomic temp-file + rename save!)
        // or if the previous descriptor observed delete/rename/revoke.
        if fileStat.st_ino != context.trackedInode || context.needsFileSourceRearm || context.fileSource == nil {
            armFileWatcher(for: context)
        }

        if context.isUploading {
            context.pendingRecheckAfterUpload = true
            return
        }

        let localPath = context.localURL.path
        let maxBytes = Self.maxExternalEditBytes
        let inspection: (byteCount: UInt64, sha256Hex: String)
        do {
            inspection = try await Task.detached(priority: .utility) {
                try SFTPExternalEditFileInspector.inspectFile(at: localPath, maxBytes: maxBytes)
            }.value
        } catch SFTPError.fileTooLargeForEditor {
            guard watches[watchID] === context, !context.isStopped else { return }
            updateItemState(id: watchID) {
                $0.lastError = Self.fileTooLargeMessage
            }
            return
        } catch SFTPStagingSecurityError.insecureStagedFile {
            guard watches[watchID] === context, !context.isStopped else { return }
            updateItemState(id: watchID) {
                $0.lastError = "本地暂存文件安全校验未通过，已跳过回传。"
            }
            return
        } catch {
            return
        }

        guard watches[watchID] === context, !context.isStopped else { return }
        guard inspection.sha256Hex != context.lastSyncedHash else {
            // File was merely opened, touched, or saved with identical bytes — never spuriously upload.
            return
        }

        if context.isUploading {
            context.pendingRecheckAfterUpload = true
            return
        }

        let candidateHash = inspection.sha256Hex
        context.isUploading = true
        updateItemState(id: watchID) {
            $0.isSyncing = true
            $0.lastError = nil
        }

        do {
            try await context.fileUploader(context.entry, context.localURL, inspection.byteCount)
            guard watches[watchID] != nil, !context.isStopped else { return }
            context.lastSyncedHash = candidateHash
            context.isUploading = false
            let now = Date()
            updateItemState(id: watchID) {
                $0.isSyncing = false
                $0.syncedCount += 1
                $0.lastSyncedAt = now
                $0.lastError = nil
            }
        } catch {
            guard watches[watchID] != nil, !context.isStopped else { return }
            context.isUploading = false
            if !(error is CancellationError) {
                let message = SSHOutputSanitizer.clean(error.localizedDescription)
                updateItemState(id: watchID) {
                    $0.isSyncing = false
                    $0.lastError = message
                }
            } else {
                updateItemState(id: watchID) {
                    $0.isSyncing = false
                }
            }
        }

        if context.pendingRecheckAfterUpload, !context.isStopped {
            context.pendingRecheckAfterUpload = false
            await evaluateAndSyncIfNeeded(watchID: watchID)
        }
    }

    func updateItemState(id: UUID, mutate: (inout ExternalEditItem) -> Void) {
        guard let idx = activeItems.firstIndex(where: { $0.id == id }) else { return }
        var updated = activeItems[idx]
        mutate(&updated)
        activeItems[idx] = updated
    }

    func teardownContext(_ context: WatchContext, removeDirectory: Bool) {
        context.isStopped = true
        context.debounceTask?.cancel()
        context.debounceTask = nil
        context.fileSource?.cancel()
        context.fileSource = nil
        context.directorySource?.cancel()
        context.directorySource = nil
        if removeDirectory {
            try? FileManager.default.removeItem(at: context.watchDirectoryURL)
        }
    }
}
