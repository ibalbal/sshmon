import Foundation

extension SFTPStreamClient {
    /// A listing entry must be exactly one path component: never empty, `.`/`..`,
    /// or containing `/` / NUL (a malicious server could otherwise smuggle `../x`).
    public static func isSafeListingName(_ name: String) -> Bool {
        guard !name.isEmpty, name != ".", name != ".." else { return false }
        guard !name.contains("/"), !name.contains("\0") else { return false }
        return (try? SFTPPath.validateSingleName(name)) != nil
    }

    public func realPath(_ path: String) async throws -> String {
        let reqID = allocateRequestID()
        var writer = SFTPBufferWriter()
        writer.writeUInt32(reqID)
        writer.writeString(path)
        let (type, payload) = try await sendRequest(id: reqID, data: writer.framedPacket(type: .realpath))
        if type == SFTPPacketType.status.rawValue {
            throw try decodeStatusError(payload)
        }
        guard type == SFTPPacketType.name.rawValue else {
            throw SFTPError.protocolViolation("REALPATH 返回意外包类型 (\(type))")
        }
        var reader = SFTPBufferReader(payload)
        _ = try reader.readUInt32() // id
        let count = try reader.readUInt32()
        guard count >= 1 else { throw SFTPError.protocolViolation("REALPATH 未返回路径") }
        let resolved = try reader.readString()
        return SFTPPath.normalize(resolved)
    }

    public func stat(_ path: String, followSymlinks: Bool = true) async throws -> SFTPFileAttributes {
        let reqID = allocateRequestID()
        var writer = SFTPBufferWriter()
        writer.writeUInt32(reqID)
        writer.writeString(path)
        let ptype: SFTPPacketType = followSymlinks ? .stat : .lstat
        let (type, payload) = try await sendRequest(id: reqID, data: writer.framedPacket(type: ptype))
        if type == SFTPPacketType.status.rawValue {
            throw try decodeStatusError(payload)
        }
        guard type == SFTPPacketType.attrs.rawValue else {
            throw SFTPError.protocolViolation("STAT 返回意外包类型 (\(type))")
        }
        var reader = SFTPBufferReader(payload)
        _ = try reader.readUInt32() // id
        return try reader.readAttributes()
    }

    public func listDirectory(_ directoryPath: String) async throws -> [SFTPDirectoryEntry] {
        let normalizedDir = SFTPPath.normalize(directoryPath)
        let dirHandle = try await openDirectory(normalizedDir)
        var rawEntries: [(name: String, attrs: SFTPFileAttributes)] = []
        do {
            while true {
                try Task.checkCancellation()
                let batch = try await readDirectoryBatch(handle: dirHandle)
                if batch.isEmpty { break }
                rawEntries.append(contentsOf: batch)
                if rawEntries.count > 20_000 { break }
            }
            try await closeHandle(dirHandle)
        } catch {
            try? await closeHandle(dirHandle)
            throw error
        }

        let filteredRaw = rawEntries.filter { Self.isSafeListingName($0.name) }
        var symlinkResolutions: [Int: (isDir: Bool, size: UInt64?)] = [:]
        let symlinkIndices = filteredRaw.enumerated().compactMap { index, item in
            item.attrs.isSymlink ? index : nil
        }

        if !symlinkIndices.isEmpty {
            let batchSize = 12
            var cursor = 0
            while cursor < symlinkIndices.count {
                try Task.checkCancellation()
                let end = min(cursor + batchSize, symlinkIndices.count)
                let slice = symlinkIndices[cursor..<end]
                try await withThrowingTaskGroup(of: (Int, Bool, UInt64?)?.self) { group in
                    for idx in slice {
                        let fullPath = SFTPPath.join(normalizedDir, filteredRaw[idx].name)
                        group.addTask { [self] in
                            do {
                                let targetAttrs = try await self.stat(fullPath, followSymlinks: true)
                                return (idx, targetAttrs.isDirectory, targetAttrs.isDirectory ? nil : targetAttrs.size)
                            } catch SFTPError.remoteStatus {
                                // A dangling or inaccessible target is still an entry in this directory.
                                return nil
                            }
                        }
                    }
                    for try await resolved in group {
                        if let (idx, isDir, sz) = resolved {
                            symlinkResolutions[idx] = (isDir, sz)
                        }
                    }
                }
                cursor = end
            }
        }

        var entries: [SFTPDirectoryEntry] = []
        entries.reserveCapacity(filteredRaw.count)
        for (index, item) in filteredRaw.enumerated() {
            let (name, attrs) = item
            let fullPath = SFTPPath.join(normalizedDir, name)
            let kind: SFTPDirectoryEntry.Kind
            if attrs.isDirectory {
                kind = .directory
            } else if attrs.isSymlink {
                kind = .symlink
            } else if attrs.isRegularFile || attrs.permissions == nil {
                kind = .regularFile
            } else {
                kind = .other
            }
            let targetIsDir = symlinkResolutions[index]?.isDir ?? false
            let resolvedSize = symlinkResolutions[index]?.size ?? attrs.size
            entries.append(SFTPDirectoryEntry(
                name: name,
                path: fullPath,
                kind: kind,
                targetIsDirectory: targetIsDir,
                size: resolvedSize,
                permissions: attrs.permissions,
                modifiedAt: attrs.modificationTime
            ))
        }
        return entries
    }

    public func makeDirectory(_ path: String, permissions: UInt32 = 0o755) async throws {
        let reqID = allocateRequestID()
        var writer = SFTPBufferWriter()
        writer.writeUInt32(reqID)
        writer.writeString(path)
        writer.writeAttributes(SFTPFileAttributes(permissions: permissions))
        let (type, payload) = try await sendRequest(id: reqID, data: writer.framedPacket(type: .mkdir))
        try verifyOKStatus(type: type, payload: payload)
    }

    public func rename(from oldPath: String, to newPath: String, overwrite: Bool = false) async throws {
        let canPosix = lock.withLock { supportsPosixRename }
        let reqID = allocateRequestID()
        var writer = SFTPBufferWriter()
        writer.writeUInt32(reqID)
        if overwrite && canPosix {
            writer.writeString("posix-rename@openssh.com")
            writer.writeString(oldPath)
            writer.writeString(newPath)
            let (type, payload) = try await sendRequest(id: reqID, data: writer.framedPacket(type: .extended))
            try verifyOKStatus(type: type, payload: payload)
        } else {
            writer.writeString(oldPath)
            writer.writeString(newPath)
            let (type, payload) = try await sendRequest(id: reqID, data: writer.framedPacket(type: .rename))
            try verifyOKStatus(type: type, payload: payload)
        }
    }

    public func removeFile(_ path: String) async throws {
        let reqID = allocateRequestID()
        var writer = SFTPBufferWriter()
        writer.writeUInt32(reqID)
        writer.writeString(path)
        let (type, payload) = try await sendRequest(id: reqID, data: writer.framedPacket(type: .remove))
        try verifyOKStatus(type: type, payload: payload)
    }

    public func removeDirectoryRecursive(_ path: String, maxDepth: Int = 32) async throws {
        guard maxDepth >= 0 else {
            throw SFTPError.remoteStatus(code: SFTPError.statusFailure, message: "目录层级过深，已中止递归删除。")
        }
        try Task.checkCancellation()
        let children = try await listDirectory(path)
        for child in children {
            try Task.checkCancellation()
            if child.kind == .directory {
                try await removeDirectoryRecursive(child.path, maxDepth: maxDepth - 1)
            } else {
                try await removeFile(child.path)
            }
        }
        let reqID = allocateRequestID()
        var writer = SFTPBufferWriter()
        writer.writeUInt32(reqID)
        writer.writeString(path)
        let (type, payload) = try await sendRequest(id: reqID, data: writer.framedPacket(type: .rmdir))
        try verifyOKStatus(type: type, payload: payload)
    }

    public func setPermissions(_ path: String, permissions: UInt32) async throws {
        let reqID = allocateRequestID()
        var writer = SFTPBufferWriter()
        writer.writeUInt32(reqID)
        writer.writeString(path)
        writer.writeAttributes(SFTPFileAttributes(permissions: permissions & 0o7777))
        let (type, payload) = try await sendRequest(id: reqID, data: writer.framedPacket(type: .setstat))
        try verifyOKStatus(type: type, payload: payload)
    }

    public func readFileData(
        _ remotePath: String,
        maxBytes: UInt64 = maxEditableTextBytes
    ) async throws -> (data: Data, permissions: UInt32?) {
        try Task.checkCancellation()
        let attrs = try await stat(remotePath, followSymlinks: true)
        if let size = attrs.size, size > maxBytes {
            throw SFTPError.fileTooLargeForEditor(maxBytes)
        }
        let handle = try await openFile(remotePath, pflags: Self.openRead, attrs: SFTPFileAttributes())
        let cap = max(1, min(effectiveReadChunkSize, Int(clamping: maxBytes)))
        let readChunkLen = UInt32(cap)
        var collected = Data()
        if let size = attrs.size, size > 0 {
            collected.reserveCapacity(Int(min(size, maxBytes)))
        }
        do {
            var offset: UInt64 = 0
            while true {
                try Task.checkCancellation()
                let chunk = try await readChunk(handle: handle, offset: offset, length: readChunkLen)
                if chunk.isEmpty { break }
                if UInt64(collected.count) + UInt64(chunk.count) > maxBytes {
                    throw SFTPError.fileTooLargeForEditor(maxBytes)
                }
                collected.append(chunk)
                offset += UInt64(chunk.count)
            }
            try await closeHandle(handle)
        } catch {
            try? await closeHandle(handle)
            throw error
        }
        return (collected, attrs.permissions)
    }

    public func readPrefix(
        remotePath: String,
        maxBytes: Int,
        expectedSize: UInt64?
    ) async throws -> (data: Data, totalSize: UInt64?, truncated: Bool) {
        let limit = min(max(1, maxBytes), Int(Self.hardMaxPacketLength) - 1)
        let handle = try await openFile(remotePath, pflags: Self.openRead, attrs: SFTPFileAttributes())
        var buffer = Data()
        do {
            while buffer.count <= limit {
                try Task.checkCancellation()
                let count = min(effectiveReadChunkSize, limit + 1 - buffer.count)
                let chunk = try await readChunk(handle: handle, offset: UInt64(buffer.count), length: UInt32(count))
                if chunk.isEmpty { break }
                buffer.append(chunk.prefix(count))
            }
            try await closeHandle(handle)
        } catch {
            try? await closeHandle(handle)
            throw error
        }
        let truncated = buffer.count > limit
        let totalSize = truncated ? expectedSize.flatMap { $0 > UInt64(limit) ? $0 : nil } : UInt64(buffer.count)
        return (Data(buffer.prefix(limit)), totalSize, truncated)
    }

    public func readTextFile(
        _ remotePath: String,
        maxBytes: UInt64 = maxEditableTextBytes
    ) async throws -> (text: String, permissions: UInt32?) {
        try Task.checkCancellation()
        let attrs = try await stat(remotePath, followSymlinks: true)
        if let size = attrs.size, size > maxBytes {
            throw SFTPError.fileTooLargeForEditor(maxBytes)
        }
        let handle = try await openFile(remotePath, pflags: Self.openRead, attrs: SFTPFileAttributes())
        let readChunkLen = UInt32(min(effectiveReadChunkSize, Int(maxBytes)))
        var collected = Data()
        if let size = attrs.size, size > 0 {
            collected.reserveCapacity(Int(min(size, maxBytes)))
        }
        do {
            var offset: UInt64 = 0
            while true {
                try Task.checkCancellation()
                let chunk = try await readChunk(handle: handle, offset: offset, length: readChunkLen)
                if chunk.isEmpty { break }
                if UInt64(collected.count + chunk.count) > maxBytes {
                    throw SFTPError.fileTooLargeForEditor(maxBytes)
                }
                if chunk.contains(0) {
                    throw SFTPError.binaryFileNotEditable
                }
                collected.append(chunk)
                offset += UInt64(chunk.count)
            }
            try await closeHandle(handle)
        } catch {
            try? await closeHandle(handle)
            throw error
        }
        guard let decoded = String(data: collected, encoding: .utf8) else {
            throw SFTPError.binaryFileNotEditable
        }
        return (decoded, attrs.permissions)
    }

    public func writeTextFile(
        _ text: String,
        to remotePath: String,
        permissions: UInt32? = nil
    ) async throws {
        try Task.checkCancellation()
        let payload = Data(text.utf8)
        let resolvedPerms = ((permissions ?? 0o644) & 0o7777)
        let canPosix = lock.withLock { supportsPosixRename }

        if canPosix {
            let parent = SFTPPath.parent(of: remotePath)
            let baseName = (remotePath as NSString).lastPathComponent
            let tempRemote = SFTPPath.join(parent, ".\(baseName).sshmon-tmp-\(UUID().uuidString.prefix(8))")
            do {
                try await writeInMemoryBuffer(payload, to: tempRemote, permissions: resolvedPerms)
                try await rename(from: tempRemote, to: remotePath, overwrite: true)
                return
            } catch {
                try? await removeFile(tempRemote)
                if error is CancellationError { throw SFTPError.cancelled }
                if case SFTPError.cancelled = error { throw error }
            }
        }
        try await writeInMemoryBuffer(payload, to: remotePath, permissions: resolvedPerms)
    }

    private func writeInMemoryBuffer(_ payload: Data, to remotePath: String, permissions: UInt32) async throws {
        let handle = try await openFile(
            remotePath,
            pflags: Self.openWrite | Self.openCreate | Self.openTruncate,
            attrs: SFTPFileAttributes(permissions: permissions)
        )
        let chunkCap = effectiveWriteChunkSize
        do {
            var offset = 0
            while offset < payload.count {
                try Task.checkCancellation()
                let end = min(offset + chunkCap, payload.count)
                let slice = Data(payload[offset..<end])
                try await writeChunk(handle: handle, offset: UInt64(offset), data: slice)
                offset = end
            }
            try await closeHandle(handle)
        } catch {
            try? await closeHandle(handle)
            throw error
        }
    }
}
