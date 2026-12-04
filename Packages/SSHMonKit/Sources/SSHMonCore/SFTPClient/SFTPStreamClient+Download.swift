import CryptoKit
import Foundation

extension SFTPStreamClient {
    /// Deterministic `.sshmon-part-<hash>` URL scoped to `(remotePath, remoteSize, remoteModifiedAt)`
    /// so interrupted downloads resume cleanly from the exact byte offset without corruption if
    /// the remote file changes.
    public static func partFileURL(
        for localURL: URL,
        remotePath: String,
        remoteSize: UInt64?,
        remoteModifiedAt: Date? = nil
    ) -> URL {
        let parentDir = localURL.deletingLastPathComponent()
        let mtimeSec = remoteModifiedAt.map { Int64($0.timeIntervalSince1970) } ?? 0
        let identity = "\(SFTPPath.normalize(remotePath))|\(remoteSize ?? 0)|\(mtimeSec)"
        let digest = SHA256.hash(data: Data(identity.utf8))
            .prefix(6)
            .map { String(format: "%02x", $0) }
            .joined()
        return parentDir.appendingPathComponent(".\(localURL.lastPathComponent).sshmon-part-\(digest)")
    }

    private static func locateResumablePartFile(
        for localURL: URL,
        canonicalPartURL: URL,
        expectedTotal: UInt64?
    ) -> (url: URL, resumeOffset: UInt64)? {
        let fm = FileManager.default
        if let attrs = try? fm.attributesOfItem(atPath: canonicalPartURL.path),
           let sz = (attrs[.size] as? NSNumber)?.uint64Value {
            if let total = expectedTotal {
                if sz > 0 && sz < total {
                    return (canonicalPartURL, sz)
                } else if sz >= total && total > 0 {
                    try? fm.removeItem(at: canonicalPartURL)
                }
            } else if sz > 0 {
                return (canonicalPartURL, sz)
            }
        }
        guard let total = expectedTotal, total > 0 else { return nil }
        let parentDir = localURL.deletingLastPathComponent()
        let prefix = ".\(localURL.lastPathComponent).sshmon-part-"
        guard let siblings = try? fm.contentsOfDirectory(
            at: parentDir,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
            options: []
        ) else {
            return nil
        }
        let candidates = siblings.compactMap { candidate -> (url: URL, size: UInt64, mtime: Date)? in
            let name = candidate.lastPathComponent
            guard name.hasPrefix(prefix),
                  let vals = try? candidate.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                  vals.isRegularFile == true,
                  let fsize = vals.fileSize, fsize > 0, UInt64(fsize) < total else {
                return nil
            }
            return (candidate, UInt64(fsize), vals.contentModificationDate ?? .distantPast)
        }.sorted { $0.mtime > $1.mtime }

        guard let best = candidates.first else { return nil }
        if best.url.standardizedFileURL != canonicalPartURL.standardizedFileURL {
            if (try? fm.moveItem(at: best.url, to: canonicalPartURL)) != nil {
                return (canonicalPartURL, best.size)
            }
            return (best.url, best.size)
        }
        return (best.url, best.size)
    }

    public func downloadFile(
        remotePath: String,
        expectedSize: UInt64? = nil,
        localURL: URL,
        allowResume: Bool = true,
        progress: (@Sendable (UInt64, UInt64?) -> Void)? = nil
    ) async throws {
        if Task.isCancelled { throw SFTPError.cancelled }
        let remoteAttrs = try? await stat(remotePath, followSymlinks: true)
        let resolvedTotal = remoteAttrs?.size ?? expectedSize
        let remoteMtime = remoteAttrs?.modificationTime

        let handle = try await openFile(remotePath, pflags: Self.openRead, attrs: SFTPFileAttributes())
        let parentDir = localURL.deletingLastPathComponent()
        let canonicalPartURL = Self.partFileURL(
            for: localURL,
            remotePath: remotePath,
            remoteSize: resolvedTotal,
            remoteModifiedAt: remoteMtime
        )

        do {
            try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        } catch {
            try? await closeHandle(handle)
            throw SFTPError.localFileError(error.localizedDescription)
        }

        let tempURL: URL
        var offset: UInt64 = 0
        let localWrite: FileHandle
        if allowResume,
           let resumed = Self.locateResumablePartFile(
               for: localURL,
               canonicalPartURL: canonicalPartURL,
               expectedTotal: resolvedTotal
           ) {
            tempURL = resumed.url
            do {
                localWrite = try FileHandle(forUpdating: tempURL)
                offset = try localWrite.seekToEnd()
            } catch {
                try? await closeHandle(handle)
                throw SFTPError.localFileError(error.localizedDescription)
            }
        } else {
            tempURL = canonicalPartURL
            do {
                if FileManager.default.fileExists(atPath: tempURL.path) {
                    try? FileManager.default.removeItem(at: tempURL)
                }
                FileManager.default.createFile(atPath: tempURL.path, contents: nil, attributes: [.posixPermissions: 0o644])
                localWrite = try FileHandle(forWritingTo: tempURL)
            } catch {
                try? FileManager.default.removeItem(at: tempURL)
                try? await closeHandle(handle)
                throw SFTPError.localFileError(error.localizedDescription)
            }
        }

        let readChunkLen = effectiveReadChunkSize
        progress?(offset, resolvedTotal)
        var localDiskFailed = false

        do {
            if let expectedTotal = resolvedTotal, expectedTotal > offset + UInt64(readChunkLen) {
                var requestedOffset: UInt64 = offset
                var inFlight: [Task<Data, Error>] = []

                func enqueueNextIfAvailable() {
                    guard requestedOffset < expectedTotal else { return }
                    let remaining = expectedTotal - requestedOffset
                    let reqLen = UInt32(min(UInt64(readChunkLen), remaining))
                    let slotOffset = requestedOffset
                    requestedOffset += UInt64(reqLen)
                    let readTask = Task {
                        try await self.readExactOrEOF(handle: handle, offset: slotOffset, length: reqLen)
                    }
                    inFlight.append(readTask)
                }

                let initialDepth = adaptivePipelineDepth(chunkSize: readChunkLen)
                while inFlight.count < initialDepth && requestedOffset < expectedTotal {
                    enqueueNextIfAvailable()
                }

                do {
                    while !inFlight.isEmpty {
                        if Task.isCancelled { throw SFTPError.cancelled }
                        let oldest = inFlight.removeFirst()
                        let chunk: Data
                        do {
                            chunk = try await oldest.value
                        } catch let partialErr as PartialChunkReadError {
                            if !partialErr.collected.isEmpty {
                                do {
                                    try localWrite.write(contentsOf: partialErr.collected)
                                    offset += UInt64(partialErr.collected.count)
                                    progress?(offset, expectedTotal)
                                } catch {
                                    localDiskFailed = true
                                    throw SFTPError.localFileError(error.localizedDescription)
                                }
                            }
                            throw partialErr.underlying
                        }
                        if !chunk.isEmpty {
                            do {
                                try localWrite.write(contentsOf: chunk)
                            } catch {
                                localDiskFailed = true
                                throw SFTPError.localFileError(error.localizedDescription)
                            }
                            offset += UInt64(chunk.count)
                            progress?(offset, expectedTotal)
                        }
                        if chunk.count < readChunkLen && offset < expectedTotal {
                            for task in inFlight { task.cancel() }
                            inFlight.removeAll()
                            break
                        }
                        let targetDepth = adaptivePipelineDepth(chunkSize: readChunkLen)
                        while inFlight.count < targetDepth && requestedOffset < expectedTotal {
                            enqueueNextIfAvailable()
                        }
                    }
                    while true {
                        if Task.isCancelled { throw SFTPError.cancelled }
                        let tail = try await readChunk(handle: handle, offset: offset, length: UInt32(readChunkLen))
                        if tail.isEmpty { break }
                        do {
                            try localWrite.write(contentsOf: tail)
                        } catch {
                            localDiskFailed = true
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
                    let chunk = try await readChunk(handle: handle, offset: offset, length: UInt32(readChunkLen))
                    if chunk.isEmpty { break }
                    do {
                        try localWrite.write(contentsOf: chunk)
                    } catch {
                        localDiskFailed = true
                        throw SFTPError.localFileError(error.localizedDescription)
                    }
                    offset += UInt64(chunk.count)
                    progress?(offset, resolvedTotal)
                }
            }
            try? localWrite.synchronize()
            try? localWrite.close()
            try await closeHandle(handle)
            if FileManager.default.fileExists(atPath: localURL.path) {
                _ = try FileManager.default.replaceItemAt(localURL, withItemAt: tempURL)
            } else {
                try FileManager.default.moveItem(at: tempURL, to: localURL)
            }
        } catch {
            try? localWrite.synchronize()
            try? localWrite.close()
            if offset == 0 || localDiskFailed || !allowResume {
                try? FileManager.default.removeItem(at: tempURL)
            }
            try? await closeHandle(handle)
            if error is CancellationError {
                throw SFTPError.cancelled
            }
            throw error
        }
    }

    private struct PartialChunkReadError: Error, Sendable {
        let collected: Data
        let underlying: any Error
    }

    private func readExactOrEOF(handle: Data, offset: UInt64, length: UInt32) async throws -> Data {
        var collected = Data()
        collected.reserveCapacity(Int(length))
        do {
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
        } catch {
            if !collected.isEmpty {
                throw PartialChunkReadError(collected: collected, underlying: error)
            }
            throw error
        }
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
        accumulator: SFTPTransferByteAccumulator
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
        let accumulator = SFTPTransferByteAccumulator(total: totalBytes, optionalCallback: progress)
        try await executeDirectoryDownloadPlan(plan, accumulator: accumulator)
        progress?(totalBytes, totalBytes)
    }
}
