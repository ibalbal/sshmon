import Foundation

extension SFTPStreamClient {
    public func uploadFile(
        localURL: URL,
        remotePath: String,
        progress: (@Sendable (UInt64, UInt64) -> Void)? = nil
    ) async throws {
        try Task.checkCancellation()
        let localAttrs: [FileAttributeKey: Any]
        let readFile: FileHandle
        do {
            localAttrs = try FileManager.default.attributesOfItem(atPath: localURL.path)
            readFile = try FileHandle(forReadingFrom: localURL)
        } catch {
            throw SFTPError.localFileError(error.localizedDescription)
        }
        defer { try? readFile.close() }

        let totalBytes = (localAttrs[.size] as? NSNumber)?.uint64Value ?? 0
        let posixPerms = ((localAttrs[.posixPermissions] as? NSNumber)?.uint32Value ?? 0o644) & 0o777
        let handle = try await openFile(
            remotePath,
            pflags: Self.openWrite | Self.openCreate | Self.openTruncate,
            attrs: SFTPFileAttributes(permissions: posixPerms)
        )

        let writeChunkLen = effectiveWriteChunkSize
        var offset: UInt64 = 0
        var completedBytes: UInt64 = 0
        var inFlight: [(len: UInt64, task: Task<Void, Error>)] = []
        progress?(0, totalBytes)

        do {
            while true {
                if Task.isCancelled { throw SFTPError.cancelled }
                let chunkData = try readLocalChunk(from: readFile, length: writeChunkLen)
                if chunkData.isEmpty { break }
                let writeOffset = offset
                let chunkLen = UInt64(chunkData.count)
                offset += chunkLen

                let writeTask = Task {
                    try await self.writeChunk(handle: handle, offset: writeOffset, data: chunkData)
                }
                inFlight.append((chunkLen, writeTask))

                let targetDepth = adaptivePipelineDepth(chunkSize: writeChunkLen)
                while inFlight.count >= targetDepth {
                    let oldest = inFlight.removeFirst()
                    try await oldest.task.value
                    completedBytes += oldest.len
                    progress?(completedBytes, max(completedBytes, totalBytes))
                }
            }
            for item in inFlight {
                try await item.task.value
                completedBytes += item.len
                progress?(completedBytes, max(completedBytes, totalBytes))
            }
            progress?(offset, max(offset, totalBytes))
            try await closeHandle(handle)
        } catch {
            for item in inFlight { item.task.cancel() }
            try? await closeHandle(handle)
            if error is CancellationError {
                throw SFTPError.cancelled
            }
            throw error
        }
    }

    public func uploadItem(
        localURL: URL,
        remoteParentDirectory: String,
        overrideName: String? = nil,
        progress: (@Sendable (UInt64, UInt64) -> Void)? = nil
    ) async throws {
        let totalBytes = Self.computeLocalTotalSize(at: localURL)
        let counter = SFTPTransferByteAccumulator(total: totalBytes, callback: progress)
        try await uploadItemRecursive(
            localURL: localURL,
            remoteParentDirectory: remoteParentDirectory,
            overrideName: overrideName,
            accumulator: counter,
            depth: 0
        )
    }

    private func uploadItemRecursive(
        localURL: URL,
        remoteParentDirectory: String,
        overrideName: String? = nil,
        accumulator: SFTPTransferByteAccumulator,
        depth: Int
    ) async throws {
        guard depth <= 32 else {
            throw SFTPError.localFileError("本地文件夹层级过深。")
        }
        if Task.isCancelled { throw SFTPError.cancelled }
        let rawName = (depth == 0 ? overrideName : nil) ?? localURL.lastPathComponent
        let name = try SFTPPath.validateSingleName(rawName)
        let remoteTarget = SFTPPath.join(remoteParentDirectory, name)
        let values = try localURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        if values.isSymbolicLink == true {
            return
        }
        if values.isDirectory == true {
            if (try? await stat(remoteTarget, followSymlinks: true)) == nil {
                try await makeDirectory(remoteTarget, permissions: 0o755)
            }
            let children = try FileManager.default.contentsOfDirectory(
                at: localURL,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey],
                options: []
            )
            for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                try await uploadItemRecursive(
                    localURL: child,
                    remoteParentDirectory: remoteTarget,
                    accumulator: accumulator,
                    depth: depth + 1
                )
            }
        } else {
            let reporter = accumulator.makeFileProgressHandler()
            try await uploadFile(localURL: localURL, remotePath: remoteTarget) { current, _ in
                reporter(current)
            }
        }
    }
}

final class SFTPTransferByteAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var transferred: UInt64 = 0
    private let total: UInt64?
    private let callback: (@Sendable (UInt64, UInt64) -> Void)?
    private let optionalCallback: (@Sendable (UInt64, UInt64?) -> Void)?

    init(total: UInt64, callback: (@Sendable (UInt64, UInt64) -> Void)?) {
        self.total = total
        self.callback = callback
        self.optionalCallback = nil
    }

    init(total: UInt64?, optionalCallback: (@Sendable (UInt64, UInt64?) -> Void)?) {
        self.total = total
        self.callback = nil
        self.optionalCallback = optionalCallback
    }

    func add(_ delta: UInt64) {
        lock.lock()
        transferred += delta
        let current = transferred
        lock.unlock()
        if let callback, let total {
            callback(current, max(current, total))
        }
        optionalCallback?(current, total)
    }

    func makeFileProgressHandler() -> @Sendable (UInt64) -> Void {
        final class FileDeltaBox: @unchecked Sendable {
            let lock = NSLock()
            var lastReported: UInt64 = 0
        }
        let box = FileDeltaBox()
        return { [self] current in
            let delta: UInt64 = box.lock.withLock {
                guard current > box.lastReported else { return 0 }
                let d = current - box.lastReported
                box.lastReported = current
                return d
            }
            if delta > 0 {
                self.add(delta)
            }
        }
    }
}
