import CryptoKit
import Darwin
import Foundation

extension SFTPStreamClient {
    public static let uploadStagingPrefix = ".airtty-up-"
    public static let uploadTailVerificationWindowBytes: Int = 4_096

    /// Validates a remote upload target path, rejecting empty strings, NUL bytes,
    /// trailing directory slashes, `.`/`..` traversal components, and oversized leaf names.
    public static func validateRemoteUploadTargetPath(
        _ rawPath: String
    ) throws -> (normalizedTarget: String, parentDirectory: String, targetName: String) {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\0") else {
            throw SFTPError.invalidFileName("远端目标路径无效或包含空字符。")
        }
        guard trimmed != "/", !trimmed.hasSuffix("/") else {
            throw SFTPError.invalidFileName("远端上传目标必须为文件路径，不能是目录。")
        }
        let rawSegments = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        for segment in rawSegments {
            if segment == "." || segment == ".." {
                throw SFTPError.invalidFileName("远端上传路径不允许包含「.」或「..」目录穿越片段。")
            }
        }
        let nonEmpty = trimmed.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard let last = nonEmpty.last else {
            throw SFTPError.invalidFileName("远端上传目标缺少文件名。")
        }
        let targetName = try SFTPPath.validateSingleName(last)
        if trimmed.hasPrefix("/") {
            let normalized = SFTPPath.normalize(trimmed)
            guard normalized != "/" else {
                throw SFTPError.invalidFileName("远端上传目标不能为根目录。")
            }
            return (normalized, SFTPPath.parent(of: normalized), targetName)
        }
        let normalized = nonEmpty.joined(separator: "/")
        let parent = nonEmpty.count > 1 ? nonEmpty.dropLast().joined(separator: "/") : "."
        return (normalized, parent, targetName)
    }

    /// Deterministic `.airtty-up-<sha6>` staging path placed beside the remote target.
    /// Scoped to `(targetName, fileSize, modifiedAt)` so any edited source file or size change
    /// generates a distinct staging name instead of falsely appending onto stale bytes.
    public static func uploadStagingPath(
        for remotePath: String,
        fileSize: UInt64,
        modifiedAt: Date? = nil
    ) throws -> String {
        let parsed = try validateRemoteUploadTargetPath(remotePath)
        let mtimeMicros = modifiedAt.map { Int64(($0.timeIntervalSince1970 * 1_000_000.0).rounded()) } ?? 0
        let identity = "\(parsed.targetName)|\(fileSize)|\(mtimeMicros)"
        let digest = SHA256.hash(data: Data(identity.utf8))
            .prefix(6)
            .map { String(format: "%02x", $0) }
            .joined()
        let stagingName = "\(uploadStagingPrefix)\(digest)"
        if parsed.parentDirectory == "." {
            return stagingName
        }
        return SFTPPath.join(parsed.parentDirectory, stagingName)
    }

    /// Removes the deterministic `.airtty-up-*` staging file for a cancelled/discarded upload.
    /// Succeeds silently if the staging file does not exist.
    public func discardUploadStaging(localURL: URL, remotePath: String) async throws {
        let localAttrs: [FileAttributeKey: Any]
        do {
            localAttrs = try FileManager.default.attributesOfItem(atPath: localURL.path)
        } catch {
            throw SFTPError.localFileError(error.localizedDescription)
        }
        let totalBytes = (localAttrs[.size] as? NSNumber)?.uint64Value ?? 0
        let modifiedAt = localAttrs[.modificationDate] as? Date
        let stagingPath = try Self.uploadStagingPath(
            for: remotePath,
            fileSize: totalBytes,
            modifiedAt: modifiedAt
        )
        try await discardUploadStaging(at: stagingPath)
    }

    /// Removes a specific `.airtty-up-*` remote staging file if present.
    public func discardUploadStaging(at stagingPath: String) async throws {
        let parsed = try Self.validateRemoteUploadTargetPath(stagingPath)
        guard parsed.targetName.hasPrefix(Self.uploadStagingPrefix) else {
            throw SFTPError.invalidFileName("仅允许清理 \(Self.uploadStagingPrefix)* 暂存文件。")
        }
        do {
            try await removeFile(parsed.normalizedTarget)
        } catch SFTPError.remoteStatus(code: SFTPError.statusNoSuchFile, _) {
            return
        }
    }

    func executeResumableUpload(
        localURL: URL,
        remotePath: String,
        allowResume: Bool,
        discardStagingOnCancel: Bool,
        progress: (@Sendable (UInt64, UInt64) -> Void)?
    ) async throws {
        try Task.checkCancellation()
        let parsed = try Self.validateRemoteUploadTargetPath(remotePath)

        let localInfo = try inspectLocalUploadSource(at: localURL)
        let readFile: FileHandle
        do {
            readFile = try FileHandle(forReadingFrom: localURL)
        } catch {
            throw SFTPError.localFileError(error.localizedDescription)
        }
        defer { try? readFile.close() }

        let totalBytes = localInfo.size
        let posixPerms = localInfo.posixPermissions
        let stagingPath = try Self.uploadStagingPath(
            for: parsed.normalizedTarget,
            fileSize: totalBytes,
            modifiedAt: localInfo.modifiedAt
        )

        try await rejectUnsafeRemoteTarget(at: parsed.normalizedTarget)

        let probe = try await probeRemoteUploadStaging(
            stagingPath: stagingPath,
            localFile: readFile,
            totalBytes: totalBytes,
            allowResume: allowResume
        )
        let resumeOffset = probe.resumeOffset
        let hadPriorStaging = probe.existed

        progress?(resumeOffset, totalBytes)

        var offset = resumeOffset
        var completedBytes = resumeOffset

        if !(resumeOffset == totalBytes && totalBytes > 0 && hadPriorStaging) {
            do {
                try readFile.seek(toOffset: resumeOffset)
            } catch {
                throw SFTPError.localFileError(error.localizedDescription)
            }

            let openFlags: UInt32 = resumeOffset > 0
                ? (Self.openWrite | Self.openCreate)
                : (Self.openWrite | Self.openCreate | Self.openTruncate)
            let handle = try await openFile(
                stagingPath,
                pflags: openFlags,
                attrs: SFTPFileAttributes(permissions: posixPerms)
            )

            let writeChunkLen = effectiveWriteChunkSize
            let orderGate = SFTPUploadWriteOrderGate(client: self)
            var nextTicket = 0
            var inFlight: [(len: UInt64, task: Task<Void, Error>)] = []

            do {
                while true {
                    if Task.isCancelled { throw SFTPError.cancelled }
                    let chunkData = try readLocalChunk(from: readFile, length: writeChunkLen)
                    if chunkData.isEmpty { break }
                    let writeOffset = offset
                    let chunkLen = UInt64(chunkData.count)
                    let ticket = nextTicket
                    nextTicket += 1
                    offset += chunkLen

                    let writeTask = Task {
                        try await self.sendOrderedWriteChunk(
                            handle: handle,
                            offset: writeOffset,
                            data: chunkData,
                            ticket: ticket,
                            gate: orderGate
                        )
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
                orderGate.abort()
                for item in inFlight { item.task.cancel() }
                let isCancel = (error is CancellationError) || isSFTPCancelled(error)
                let shouldDiscard = !allowResume
                    || (isCancel && discardStagingOnCancel)
                    || (offset == 0 && resumeOffset == 0 && !hadPriorStaging)
                await cleanupInterruptedUpload(
                    handle: handle,
                    stagingPath: stagingPath,
                    removeStaging: shouldDiscard
                )
                if isCancel {
                    throw SFTPError.cancelled
                }
                throw error
            }
        }

        try Task.checkCancellation()
        let finalAttrs = try await stat(stagingPath, followSymlinks: false)
        if finalAttrs.isSymlink || finalAttrs.isDirectory {
            throw SFTPError.invalidFileName("远端暂存文件类型异常，已拒绝覆盖目标。")
        }
        if let remoteSize = finalAttrs.size, remoteSize != offset || remoteSize != totalBytes {
            throw SFTPError.protocolViolation(
                "远端暂存文件校验大小不匹配（远端 \(remoteSize) 字节，预期 \(totalBytes) 字节）。"
            )
        }

        try await promoteUploadStaging(from: stagingPath, to: parsed.normalizedTarget)
        progress?(totalBytes, totalBytes)
    }

    private func inspectLocalUploadSource(
        at localURL: URL
    ) throws -> (size: UInt64, modifiedAt: Date?, posixPermissions: UInt32) {
        var st = Darwin.stat()
        guard Darwin.lstat(localURL.path, &st) == 0 else {
            throw SFTPError.localFileError(String(cString: strerror(errno)))
        }
        let fileType = st.st_mode & S_IFMT
        if fileType == S_IFLNK {
            throw SFTPError.invalidFileName("本地上传源文件为符号链接，已拒绝上传。")
        }
        guard fileType == S_IFREG else {
            throw SFTPError.localFileError("本地上传源不是普通文件。")
        }
        let attrs: [FileAttributeKey: Any]
        do {
            attrs = try FileManager.default.attributesOfItem(atPath: localURL.path)
        } catch {
            throw SFTPError.localFileError(error.localizedDescription)
        }
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? UInt64(max(0, st.st_size))
        let modifiedAt = attrs[.modificationDate] as? Date
        let posixPerms = ((attrs[.posixPermissions] as? NSNumber)?.uint32Value ?? UInt32(st.st_mode)) & 0o777
        return (size, modifiedAt, posixPerms)
    }

    private func statIfExistsNoFollow(_ path: String) async throws -> SFTPFileAttributes? {
        do {
            return try await stat(path, followSymlinks: false)
        } catch SFTPError.remoteStatus(code: SFTPError.statusNoSuchFile, _) {
            return nil
        }
    }

    private func rejectUnsafeRemoteTarget(at remotePath: String) async throws {
        guard let destAttrs = try await statIfExistsNoFollow(remotePath) else { return }
        if destAttrs.isSymlink {
            throw SFTPError.invalidFileName("远端目标路径为符号链接，已拒绝覆盖上传。")
        }
        if destAttrs.isDirectory {
            throw SFTPError.invalidFileName("远端目标路径为目录，已拒绝覆盖上传。")
        }
    }

    private func probeRemoteUploadStaging(
        stagingPath: String,
        localFile: FileHandle,
        totalBytes: UInt64,
        allowResume: Bool
    ) async throws -> (existed: Bool, resumeOffset: UInt64) {
        guard let stagingAttrs = try await statIfExistsNoFollow(stagingPath) else {
            return (false, 0)
        }
        if stagingAttrs.isSymlink || stagingAttrs.isDirectory
            || (stagingAttrs.permissions != nil && !stagingAttrs.isRegularFile) {
            throw SFTPError.invalidFileName("远端暂存路径不是普通文件（存在符号链接或目录），已拒绝续传。")
        }
        guard allowResume,
              totalBytes > 0,
              let remoteSize = stagingAttrs.size,
              remoteSize > 0,
              remoteSize <= totalBytes else {
            return (true, 0)
        }
        let tailMatches = try await verifyRemoteStagingTail(
            stagingPath: stagingPath,
            remoteSize: remoteSize,
            localFile: localFile
        )
        return (true, tailMatches ? remoteSize : 0)
    }

    private func verifyRemoteStagingTail(
        stagingPath: String,
        remoteSize: UInt64,
        localFile: FileHandle
    ) async throws -> Bool {
        let checkLen = Int(min(UInt64(Self.uploadTailVerificationWindowBytes), remoteSize))
        guard checkLen > 0 else { return true }
        let startOffset = remoteSize - UInt64(checkLen)

        let localTail: Data
        do {
            try localFile.seek(toOffset: startOffset)
            localTail = try localFile.read(upToCount: checkLen) ?? Data()
        } catch {
            throw SFTPError.localFileError(error.localizedDescription)
        }
        guard localTail.count == checkLen else { return false }

        let readHandle: Data
        do {
            readHandle = try await openFile(stagingPath, pflags: Self.openRead, attrs: SFTPFileAttributes())
        } catch let err as SFTPError {
            if case .disconnected = err { throw err }
            if case .cancelled = err { throw err }
            return false
        }

        var remoteTail = Data()
        remoteTail.reserveCapacity(checkLen)
        do {
            while remoteTail.count < checkLen {
                try Task.checkCancellation()
                let piece = try await readChunk(
                    handle: readHandle,
                    offset: startOffset + UInt64(remoteTail.count),
                    length: UInt32(checkLen - remoteTail.count)
                )
                if piece.isEmpty { break }
                remoteTail.append(piece)
            }
            try? await closeHandle(readHandle)
        } catch {
            try? await closeHandle(readHandle)
            if error is CancellationError || isSFTPCancelled(error) { throw SFTPError.cancelled }
            if case SFTPError.disconnected = error { throw error }
            return false
        }
        return remoteTail.count == checkLen && remoteTail == localTail
    }

    private func promoteUploadStaging(from stagingPath: String, to targetPath: String) async throws {
        try await rejectUnsafeRemoteTarget(at: targetPath)
        let canPosix = lock.withLock { supportsPosixRename }
        if canPosix {
            try await rename(from: stagingPath, to: targetPath, overwrite: true)
            return
        }
        do {
            try await rename(from: stagingPath, to: targetPath, overwrite: false)
        } catch let err as SFTPError {
            guard case .remoteStatus(let code, _) = err,
                  code != SFTPError.statusPermissionDenied,
                  let existing = try await statIfExistsNoFollow(targetPath),
                  !existing.isSymlink,
                  !existing.isDirectory else {
                throw err
            }
            try await removeFile(targetPath)
            try await rename(from: stagingPath, to: targetPath, overwrite: false)
        }
    }

    private func cleanupInterruptedUpload(
        handle: Data,
        stagingPath: String,
        removeStaging: Bool
    ) async {
        guard lock.withLock({ !closed }) else { return }
        await Task.detached(priority: .utility) { [self] in
            try? await self.closeHandle(handle)
            if removeStaging {
                try? await self.removeFile(stagingPath)
            }
        }.value
    }

    private func isSFTPCancelled(_ error: Error) -> Bool {
        if case SFTPError.cancelled = error { return true }
        return false
    }
}
