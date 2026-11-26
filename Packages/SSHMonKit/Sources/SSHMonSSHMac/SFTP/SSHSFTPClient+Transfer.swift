#if os(macOS)
import Foundation
import SSHMonCore

extension SSHSFTPClient {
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

        var offset: UInt64 = 0
        var inFlight: [Task<Void, Error>] = []
        progress?(0, totalBytes)

        do {
            while true {
                if Task.isCancelled { throw SFTPError.cancelled }
                let chunkData = try readLocalChunk(from: readFile, length: Self.transferChunkSize)
                if chunkData.isEmpty { break }
                let writeOffset = offset
                let chunkLen = UInt64(chunkData.count)
                offset += chunkLen

                let writeTask = Task {
                    try await self.writeChunk(handle: handle, offset: writeOffset, data: chunkData)
                }
                inFlight.append(writeTask)

                if inFlight.count >= Self.maxPipelineDepth {
                    let oldest = inFlight.removeFirst()
                    try await oldest.value
                    progress?(min(offset, totalBytes > 0 ? max(offset, totalBytes) : offset), max(offset, totalBytes))
                }
            }
            for task in inFlight {
                try await task.value
            }
            progress?(offset, max(offset, totalBytes))
            try await closeHandle(handle)
        } catch {
            for task in inFlight { task.cancel() }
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
        let counter = TransferByteAccumulator(total: totalBytes, callback: progress)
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
        accumulator: TransferByteAccumulator,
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

    public func downloadFile(
        remotePath: String,
        expectedSize: UInt64? = nil,
        localURL: URL,
        progress: (@Sendable (UInt64, UInt64?) -> Void)? = nil
    ) async throws {
        if Task.isCancelled { throw SFTPError.cancelled }
        let resolvedTotal: UInt64?
        if let expectedSize {
            resolvedTotal = expectedSize
        } else {
            resolvedTotal = (try? await stat(remotePath, followSymlinks: true))?.size
        }

        let handle = try await openFile(remotePath, pflags: Self.openRead, attrs: SFTPFileAttributes())
        let parentDir = localURL.deletingLastPathComponent()
        let tempURL = parentDir.appendingPathComponent(".\(localURL.lastPathComponent).sshmon-part-\(UUID().uuidString.prefix(8))")
        do {
            try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: tempURL.path, contents: nil, attributes: [.posixPermissions: 0o644])
        } catch {
            try? await closeHandle(handle)
            throw SFTPError.localFileError(error.localizedDescription)
        }

        let localWrite: FileHandle
        do {
            localWrite = try FileHandle(forWritingTo: tempURL)
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            try? await closeHandle(handle)
            throw SFTPError.localFileError(error.localizedDescription)
        }

        var offset: UInt64 = 0
        progress?(0, resolvedTotal)

        do {
            if let expectedTotal = resolvedTotal, expectedTotal > UInt64(Self.readChunkSize) {
                // High-throughput sliding-window pipelined reads (up to 8 in-flight chunks = 256 KiB window).
                var requestedOffset: UInt64 = 0
                var inFlight: [Task<Data, Error>] = []

                func enqueueNextIfAvailable() {
                    guard requestedOffset < expectedTotal else { return }
                    let remaining = expectedTotal - requestedOffset
                    let reqLen = UInt32(min(UInt64(Self.readChunkSize), remaining))
                    let slotOffset = requestedOffset
                    requestedOffset += UInt64(reqLen)
                    let readTask = Task {
                        try await self.readExactOrEOF(handle: handle, offset: slotOffset, length: reqLen)
                    }
                    inFlight.append(readTask)
                }

                while inFlight.count < Self.maxPipelineDepth && requestedOffset < expectedTotal {
                    enqueueNextIfAvailable()
                }

                do {
                    while !inFlight.isEmpty {
                        if Task.isCancelled { throw SFTPError.cancelled }
                        let oldest = inFlight.removeFirst()
                        let chunk = try await oldest.value
                        if !chunk.isEmpty {
                            do {
                                try localWrite.write(contentsOf: chunk)
                            } catch {
                                throw SFTPError.localFileError(error.localizedDescription)
                            }
                            offset += UInt64(chunk.count)
                            progress?(offset, expectedTotal)
                        }
                        if chunk.count < Self.readChunkSize && offset < expectedTotal {
                            // File truncated concurrently on server; cancel speculative reads and finish tail sequentially.
                            for task in inFlight { task.cancel() }
                            inFlight.removeAll()
                            break
                        }
                        enqueueNextIfAvailable()
                    }
                    // Drain any extra bytes if the file grew on the server during download.
                    while true {
                        if Task.isCancelled { throw SFTPError.cancelled }
                        let tail = try await readChunk(handle: handle, offset: offset, length: UInt32(Self.readChunkSize))
                        if tail.isEmpty { break }
                        do {
                            try localWrite.write(contentsOf: tail)
                        } catch {
                            throw SFTPError.localFileError(error.localizedDescription)
                        }
                        offset += UInt64(tail.count)
                        progress?(offset, max(offset, expectedTotal))
                    }
                } catch {
                    for task in inFlight { task.cancel() }
                    throw error
                }
            } else {
                while true {
                    if Task.isCancelled { throw SFTPError.cancelled }
                    let chunk = try await readChunk(handle: handle, offset: offset, length: UInt32(Self.readChunkSize))
                    if chunk.isEmpty { break }
                    do {
                        try localWrite.write(contentsOf: chunk)
                    } catch {
                        throw SFTPError.localFileError(error.localizedDescription)
                    }
                    offset += UInt64(chunk.count)
                    progress?(offset, resolvedTotal)
                }
            }
            try? localWrite.close()
            try await closeHandle(handle)
            if FileManager.default.fileExists(atPath: localURL.path) {
                _ = try FileManager.default.replaceItemAt(localURL, withItemAt: tempURL)
            } else {
                try FileManager.default.moveItem(at: tempURL, to: localURL)
            }
        } catch {
            try? localWrite.close()
            try? FileManager.default.removeItem(at: tempURL)
            try? await closeHandle(handle)
            if error is CancellationError {
                throw SFTPError.cancelled
            }
            throw error
        }
    }

    private func readExactOrEOF(handle: Data, offset: UInt64, length: UInt32) async throws -> Data {
        var collected = Data()
        collected.reserveCapacity(Int(length))
        while collected.count < Int(length) {
            try Task.checkCancellation()
            let piece = try await readChunk(
                handle: handle,
                offset: offset + UInt64(collected.count),
                length: length - UInt32(collected.count)
            )
            if piece.isEmpty { break }
            collected.append(piece)
        }
        return collected
    }

    private struct DirectoryDownloadNode: Sendable {
        let localDirectoryURL: URL
        let files: [(remotePath: String, localURL: URL, size: UInt64)]
        let subdirectories: [DirectoryDownloadNode]
    }

    private func buildDirectoryDownloadPlan(
        remotePath: String,
        localDirectoryURL: URL,
        depth: Int
    ) async throws -> (plan: DirectoryDownloadNode, totalBytes: UInt64) {
        guard depth <= 32 else {
            throw SFTPError.localFileError("远端目录层级过深。")
        }
        try Task.checkCancellation()
        let entries = try await listDirectory(remotePath)
        var files: [(remotePath: String, localURL: URL, size: UInt64)] = []
        var subdirs: [DirectoryDownloadNode] = []
        var total: UInt64 = 0
        for entry in entries {
            try Task.checkCancellation()
            let childLocal = localDirectoryURL.appendingPathComponent(entry.name, isDirectory: entry.kind == .directory)
            if entry.kind == .directory {
                let (subPlan, subTotal) = try await buildDirectoryDownloadPlan(
                    remotePath: entry.path,
                    localDirectoryURL: childLocal,
                    depth: depth + 1
                )
                subdirs.append(subPlan)
                total += subTotal
            } else if entry.kind == .regularFile {
                let sz = entry.size ?? 0
                files.append((entry.path, childLocal, sz))
                total += sz
            }
        }
        return (DirectoryDownloadNode(localDirectoryURL: localDirectoryURL, files: files, subdirectories: subdirs), total)
    }

    private func executeDirectoryDownloadPlan(
        _ node: DirectoryDownloadNode,
        accumulator: TransferByteAccumulator
    ) async throws {
        if Task.isCancelled { throw SFTPError.cancelled }
        do {
            try FileManager.default.createDirectory(at: node.localDirectoryURL, withIntermediateDirectories: true)
        } catch {
            throw SFTPError.localFileError(error.localizedDescription)
        }
        for file in node.files {
            if Task.isCancelled { throw SFTPError.cancelled }
            let reporter = accumulator.makeFileProgressHandler()
            try await downloadFile(remotePath: file.remotePath, expectedSize: file.size, localURL: file.localURL) { current, _ in
                reporter(current)
            }
        }
        for sub in node.subdirectories {
            try await executeDirectoryDownloadPlan(sub, accumulator: accumulator)
        }
    }

    public func downloadDirectory(
        remotePath: String,
        localDirectoryURL: URL,
        progress: (@Sendable (UInt64, UInt64?) -> Void)? = nil,
        depth: Int = 0
    ) async throws {
        guard depth <= 32 else {
            throw SFTPError.localFileError("远端目录层级过深。")
        }
        let (plan, totalBytes) = try await buildDirectoryDownloadPlan(
            remotePath: remotePath,
            localDirectoryURL: localDirectoryURL,
            depth: depth
        )
        progress?(0, totalBytes)
        let accumulator = TransferByteAccumulator(total: totalBytes, optionalCallback: progress)
        try await executeDirectoryDownloadPlan(plan, accumulator: accumulator)
        progress?(totalBytes, totalBytes)
    }
}

private final class TransferByteAccumulator: @unchecked Sendable {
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
#endif
