import AppKit
import Foundation
import SSHMonCore
import SSHMonSSHMac

extension SSHSFTPSession {
    // MARK: - Download Execution & Bounded Transfer Queue

    func downloadSingleEntry(
        _ entry: SFTPDirectoryEntry,
        toExactLocalURL destinationURL: URL,
        completion: ((Result<Void, Error>) -> Void)? = nil
    ) {
        if isDemo {
            let size = entry.size ?? 2_048
            do {
                if entry.navigatesAsDirectory {
                    try writeDemoDirectoryRecursive(remotePath: entry.path, localURL: destinationURL)
                } else {
                    try FileManager.default.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    let payload = demoData(for: entry)
                    try payload.write(to: destinationURL, options: .atomic)
                }
                transfers.insert(TransferItem(
                    id: UUID(),
                    name: entry.name,
                    direction: .download,
                    remotePath: entry.path,
                    localURL: destinationURL,
                    transferredBytes: size,
                    totalBytes: size,
                    speedBytesPerSecond: 0,
                    state: .completed(localURL: destinationURL),
                    startedAt: Date()
                ), at: 0)
                statusMessage = "DEMO · 已下载至 \(destinationURL.lastPathComponent)"
                completion?(.success(()))
            } catch {
                errorMessage = "本地写入失败：\(error.localizedDescription)"
                completion?(.failure(error))
            }
            return
        }

        guard status == .connected, client != nil else {
            let err = SFTPError.disconnected
            errorMessage = "SFTP 尚未连接。"
            completion?(.failure(err))
            return
        }

        let itemID = UUID()
        let item = TransferItem(
            id: itemID,
            name: entry.name,
            direction: .download,
            remotePath: entry.path,
            localURL: destinationURL,
            transferredBytes: 0,
            totalBytes: entry.size,
            speedBytesPerSecond: 0,
            state: .queued,
            startedAt: Date()
        )
        transfers.insert(item, at: 0)
        trimTransfersIfNeeded()

        enqueueTransferJob(id: itemID, onFinish: completion) { [weak self] in
            Task { [weak self] in
                guard let self, let activeClient = self.client else {
                    await MainActor.run { [weak self] in
                        self?.finishTransfer(id: itemID, state: .failed("SFTP 连接已断开。"), error: SFTPError.disconnected)
                    }
                    return
                }
                let throttler = TransferProgressThrottler()
                do {
                    if entry.navigatesAsDirectory {
                        try await activeClient.downloadDirectory(remotePath: entry.path, localDirectoryURL: destinationURL) { [weak self] current, total in
                            guard let sample = throttler.record(transferred: current, total: total) else { return }
                            Task { @MainActor [weak self] in
                                self?.updateTransferProgress(id: itemID, transferred: sample.bytes, total: sample.total, speed: sample.speed)
                            }
                        }
                    } else {
                        try await activeClient.downloadFile(remotePath: entry.path, expectedSize: entry.size, localURL: destinationURL) { [weak self] current, total in
                            guard let sample = throttler.record(transferred: current, total: total) else { return }
                            Task { @MainActor [weak self] in
                                self?.updateTransferProgress(id: itemID, transferred: sample.bytes, total: sample.total, speed: sample.speed)
                            }
                        }
                    }
                    await MainActor.run { [weak self] in
                        guard let self, self.runningTransferTasks[itemID] != nil else { return }
                        self.finishTransfer(id: itemID, state: .completed(localURL: destinationURL), error: nil)
                        self.statusMessage = "已下载：\(entry.name)"
                    }
                } catch {
                    await MainActor.run { [weak self] in
                        self?.handleTransferTaskError(id: itemID, error: error)
                    }
                }
            }
        }
    }

    func enqueueTransferJob(
        id: UUID,
        onFinish: ((Result<Void, Error>) -> Void)?,
        execute: @escaping @MainActor () -> Task<Void, Never>
    ) {
        queuedTransferJobs.append(QueuedTransferJob(id: id, execute: execute, onFinish: onFinish))
        syncSystemSleepAssertion()
        pumpTransferQueue()
    }

    func pumpTransferQueue() {
        guard status == .connected, client?.isConnected == true else { return }
        while runningTransferTasks.count < Self.maxConcurrentTransfers, !queuedTransferJobs.isEmpty {
            let nextJob = queuedTransferJobs.removeFirst()
            guard let idx = transfers.firstIndex(where: { $0.id == nextJob.id }),
                  transfers[idx].state == .queued else {
                nextJob.onFinish?(.failure(SFTPError.cancelled))
                continue
            }
            transfers[idx].state = .running
            if let cb = nextJob.onFinish {
                runningTransferCallbacks[nextJob.id] = cb
            }
            runningTransferTasks[nextJob.id] = nextJob.execute()
        }
        syncSystemSleepAssertion()
    }

    func handleTransferTaskError(id: UUID, error: Error) {
        guard runningTransferTasks[id] != nil else { return }
        if case SFTPError.cancelled = error {
            finishTransfer(id: id, state: .cancelled, error: SFTPError.cancelled)
        } else if error is CancellationError {
            finishTransfer(id: id, state: .cancelled, error: SFTPError.cancelled)
        } else {
            let clean = Self.presentConnectionError(error)
            finishTransfer(id: id, state: .failed(clean), error: error)
            errorMessage = clean
        }
    }

    func cancelTransfer(_ id: UUID, discardRemoteStaging: Bool = false) {
        if let qIdx = queuedTransferJobs.firstIndex(where: { $0.id == id }) {
            let removed = queuedTransferJobs.remove(at: qIdx)
            removed.onFinish?(.failure(SFTPError.cancelled))
        }
        let cancelledTask = runningTransferTasks.removeValue(forKey: id)
        cancelledTask?.cancel()
        if let cb = runningTransferCallbacks.removeValue(forKey: id) {
            cb(.failure(SFTPError.cancelled))
        }
        var stagingTarget: (localURL: URL, remotePath: String)?
        if let idx = transfers.firstIndex(where: { $0.id == id }) {
            transfers[idx].speedBytesPerSecond = 0
            transfers[idx].state = .cancelled
            if discardRemoteStaging, transfers[idx].direction == .upload, let localURL = transfers[idx].localURL {
                stagingTarget = (localURL, transfers[idx].remotePath)
            }
        }
        if let stagingTarget, let activeClient = client {
            Task.detached(priority: .utility) {
                await cancelledTask?.value
                guard activeClient.isConnected else { return }
                try? await activeClient.discardUploadStaging(
                    localURL: stagingTarget.localURL,
                    remotePath: stagingTarget.remotePath
                )
            }
        }
        pumpTransferQueue()
        syncSystemSleepAssertion()
    }

    func discardUploadStaging(for transferID: UUID) {
        guard let item = transfers.first(where: { $0.id == transferID }),
              item.direction == .upload,
              let localURL = item.localURL,
              let activeClient = client,
              activeClient.isConnected else {
            return
        }
        let remotePath = item.remotePath
        Task.detached(priority: .utility) {
            try? await activeClient.discardUploadStaging(localURL: localURL, remotePath: remotePath)
        }
    }

    func clearFinishedTransfers() {
        transfers.removeAll { !$0.isActive }
        syncSystemSleepAssertion()
    }

    func writeDemoDirectoryRecursive(remotePath: String, localURL: URL) throws {
        try FileManager.default.createDirectory(at: localURL, withIntermediateDirectories: true)
        for child in demoFileSystem[remotePath] ?? [] {
            let childLocal = localURL.appendingPathComponent(child.name, isDirectory: child.navigatesAsDirectory)
            if child.navigatesAsDirectory {
                try writeDemoDirectoryRecursive(remotePath: child.path, localURL: childLocal)
            } else {
                try demoData(for: child).write(to: childLocal, options: .atomic)
            }
        }
    }

    func revealInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func updateTransferProgress(id: UUID, transferred: UInt64, total: UInt64?, speed: Double) {
        guard let idx = transfers.firstIndex(where: { $0.id == id }), transfers[idx].isRunning else { return }
        transfers[idx].transferredBytes = transferred
        if let total { transfers[idx].totalBytes = total }
        transfers[idx].speedBytesPerSecond = speed
    }

    func finishTransfer(id: UUID, state: TransferItem.State, error: Error?) {
        guard runningTransferTasks.removeValue(forKey: id) != nil else { return }
        let callback = runningTransferCallbacks.removeValue(forKey: id)
        if let idx = transfers.firstIndex(where: { $0.id == id }) {
            if case .completed = state, let total = transfers[idx].totalBytes {
                transfers[idx].transferredBytes = max(transfers[idx].transferredBytes, total)
            }
            transfers[idx].speedBytesPerSecond = 0
            transfers[idx].state = state
        }
        if let error {
            callback?(.failure(error))
        } else {
            callback?(.success(()))
        }
        pumpTransferQueue()
        syncSystemSleepAssertion()
    }

    func trimTransfersIfNeeded() {
        guard transfers.count > 60 else { return }
        while transfers.count > 60, let lastFinished = transfers.lastIndex(where: { !$0.isActive }) {
            transfers.remove(at: lastFinished)
        }
    }
}
