import Foundation
import SSHMonCore

// MARK: - Pipelined High-Throughput Transfers with `.sshmon-part` Resume

extension MobileSFTPFDClient {
    private struct InFlightRead {
        let reqID: UInt32
        let offset: UInt64
        let length: UInt32
    }

    public func downloadFile(
        remotePath: String,
        expectedSize: UInt64? = nil,
        localURL: URL,
        allowResume: Bool = true,
        progress: (@Sendable (UInt64, UInt64?) -> Void)? = nil
    ) async throws {
        try await runOnIOQueue { cancelBox in
            try self.downloadFileSync(
                remotePath: remotePath,
                expectedSize: expectedSize,
                localURL: localURL,
                allowResume: allowResume,
                cancelBox: cancelBox,
                progress: progress
            )
        }
    }

    private func downloadFileSync(
        remotePath: String,
        expectedSize: UInt64?,
        localURL: URL,
        allowResume: Bool,
        cancelBox: CancellationBox,
        progress: (@Sendable (UInt64, UInt64?) -> Void)?
    ) throws {
        let totalSize: UInt64? = expectedSize ?? (try? statSync(remotePath, followSymlinks: true).size)
        let partURL = localURL.deletingLastPathComponent()
            .appendingPathComponent(".\(localURL.lastPathComponent).sshmon-part")
        let fm = FileManager.default
        try fm.createDirectory(at: localURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        var startOffset: UInt64 = 0
        if allowResume,
           let attrs = try? fm.attributesOfItem(atPath: partURL.path),
           let existingBytes = attrs[.size] as? UInt64,
           existingBytes > 0,
           (totalSize == nil || existingBytes < totalSize!) {
            startOffset = existingBytes
        } else {
            try? fm.removeItem(at: partURL)
            _ = fm.createFile(atPath: partURL.path, contents: nil)
        }

        let outHandle = try FileHandle(forWritingTo: partURL)
        defer { try? outHandle.close() }
        if startOffset > 0 {
            try outHandle.seekToEnd()
        }

        let rHandle = try openRemoteFile(path: remotePath, pflags: Self.pflagRead, attrs: SFTPFileAttributes())
        defer { try? closeRemoteHandle(rHandle) }

        let chunkLen = UInt32(maxReadChunkBytes)
        var contiguousFrontier = startOffset
        progress?(contiguousFrontier, totalSize)

        // 1. Pipelined 8-in-flight `SSH_FXP_READ` fast path when `totalSize` is known
        var reachedEOF = false
        if let knownTotal = totalSize, knownTotal > contiguousFrontier {
            let pipelineLimit = 8
            var inFlight: [InFlightRead] = []
            var bufferedByOffset: [UInt64: (data: Data, requestedLength: Int)] = [:]
            var nextIssueOffset = contiguousFrontier
            var stopIssuingPipeline = false

            func issuePipelineReads() throws {
                while !stopIssuingPipeline,
                      !cancelBox.isCancelled,
                      inFlight.count < pipelineLimit,
                      nextIssueOffset < knownTotal {
                    let askLen = UInt32(min(UInt64(chunkLen), knownTotal - nextIssueOffset))
                    let reqID = allocateID()
                    var rw = WireWriter()
                    rw.writeUInt32(reqID)
                    rw.writeData(rHandle)
                    rw.writeUInt64(nextIssueOffset)
                    rw.writeUInt32(askLen)
                    try sendPacket(type: .read, body: rw.data)
                    inFlight.append(InFlightRead(reqID: reqID, offset: nextIssueOffset, length: askLen))
                    nextIssueOffset += UInt64(askLen)
                }
            }

            try issuePipelineReads()

            while !inFlight.isEmpty {
                let (t, b) = try receivePacket()
                var r = WireReader(b)
                let respID = try r.readUInt32()
                let matchIdx = inFlight.firstIndex(where: { $0.reqID == respID }) ?? 0
                let req = inFlight.remove(at: matchIdx)

                if t == .status {
                    let code = try r.readUInt32()
                    if code == SFTPError.statusEOF {
                        stopIssuingPipeline = true
                        if req.offset <= contiguousFrontier {
                            reachedEOF = true
                        }
                    } else {
                        let msg = (try? r.readString()) ?? ""
                        throw SFTPError.remoteStatus(code: code, message: msg)
                    }
                } else if t == .data {
                    let chunk = try r.readData()
                    if chunk.count < Int(req.length) {
                        stopIssuingPipeline = true
                    }
                    if !stopIssuingPipeline || req.offset == contiguousFrontier {
                        bufferedByOffset[req.offset] = (chunk, Int(req.length))
                    }
                } else {
                    throw SFTPError.protocolViolation("READ 响应异常")
                }

                // Flush strictly contiguous chunks so `.sshmon-part` never develops sparse holes
                while let ready = bufferedByOffset.removeValue(forKey: contiguousFrontier) {
                    if ready.data.isEmpty {
                        reachedEOF = true
                        stopIssuingPipeline = true
                        bufferedByOffset.removeAll()
                        break
                    }
                    try outHandle.write(contentsOf: ready.data)
                    contiguousFrontier += UInt64(ready.data.count)
                    progress?(contiguousFrontier, totalSize)
                    if ready.data.count < ready.requestedLength {
                        stopIssuingPipeline = true
                        bufferedByOffset.removeAll()
                        break
                    }
                }

                try issuePipelineReads()
            }

            if cancelBox.isCancelled {
                throw CancellationError()
            }
        }

        // 2. Sequential tail / unknown-size fallback until exact EOF
        while !reachedEOF && (totalSize == nil || contiguousFrontier < totalSize!) {
            if cancelBox.isCancelled { throw CancellationError() }
            let reqID = allocateID()
            var rw = WireWriter()
            rw.writeUInt32(reqID)
            rw.writeData(rHandle)
            rw.writeUInt64(contiguousFrontier)
            rw.writeUInt32(chunkLen)
            try sendPacket(type: .read, body: rw.data)

            let (t, b) = try receivePacket()
            if t == .status {
                var sr = WireReader(b)
                _ = try sr.readUInt32()
                let code = try sr.readUInt32()
                if code == SFTPError.statusEOF { break }
                let msg = (try? sr.readString()) ?? ""
                throw SFTPError.remoteStatus(code: code, message: msg)
            }
            guard t == .data else { throw SFTPError.protocolViolation("READ 响应异常") }
            var dr = WireReader(b)
            _ = try dr.readUInt32()
            let chunk = try dr.readData()
            if chunk.isEmpty { break }
            try outHandle.write(contentsOf: chunk)
            contiguousFrontier += UInt64(chunk.count)
            progress?(contiguousFrontier, totalSize)
        }

        try? outHandle.synchronize()
        try? outHandle.close()
        if fm.fileExists(atPath: localURL.path) {
            try fm.removeItem(at: localURL)
        }
        try fm.moveItem(at: partURL, to: localURL)
    }

    public func uploadFile(
        localURL: URL,
        remotePath: String,
        progress: (@Sendable (UInt64, UInt64) -> Void)? = nil
    ) async throws {
        try await runOnIOQueue { cancelBox in
            try self.uploadFileSync(
                localURL: localURL,
                remotePath: remotePath,
                cancelBox: cancelBox,
                progress: progress
            )
        }
    }

    private func uploadFileSync(
        localURL: URL,
        remotePath: String,
        cancelBox: CancellationBox,
        progress: (@Sendable (UInt64, UInt64) -> Void)?
    ) throws {
        let attrs = try FileManager.default.attributesOfItem(atPath: localURL.path)
        let totalBytes = (attrs[.size] as? UInt64) ?? 0
        let inHandle = try FileHandle(forReadingFrom: localURL)
        defer { try? inHandle.close() }

        let rHandle = try openRemoteFile(
            path: remotePath,
            pflags: Self.pflagWrite | Self.pflagCreat | Self.pflagTrunc,
            attrs: SFTPFileAttributes(permissions: 0o644)
        )
        defer { try? closeRemoteHandle(rHandle) }

        var offset: UInt64 = 0
        let pipelineLimit = 8
        var inFlight = 0
        let writeChunkLimit = maxWriteChunkBytes
        progress?(0, totalBytes)

        while true {
            if cancelBox.isCancelled {
                while inFlight > 0 {
                    try? expectOKStatus()
                    inFlight -= 1
                }
                throw CancellationError()
            }
            let data = try inHandle.read(upToCount: writeChunkLimit) ?? Data()
            if data.isEmpty { break }

            let reqID = allocateID()
            var ww = WireWriter()
            ww.writeUInt32(reqID)
            ww.writeData(rHandle)
            ww.writeUInt64(offset)
            ww.writeData(data)
            try sendPacket(type: .write, body: ww.data)
            offset += UInt64(data.count)
            inFlight += 1

            if inFlight >= pipelineLimit {
                try expectOKStatus()
                inFlight -= 1
                progress?(offset, totalBytes)
            }
        }

        while inFlight > 0 {
            try expectOKStatus()
            inFlight -= 1
        }
        progress?(offset, totalBytes)
    }

    /// Reads at most `maxBytes` of a remote file directly into memory (no temporary file created).
    /// Reads up to `maxBytes + 1` bytes so truncation is detected accurately even when `stat` size is absent.
    public func readPrefix(
        remotePath: String,
        maxBytes: Int = 256 * 1024,
        expectedSize: UInt64? = nil
    ) async throws -> (data: Data, totalSize: UInt64?, truncated: Bool) {
        let limit = min(max(1, maxBytes), 16 * 1024 * 1024 - 1)
        return try await runOnIOQueue { cancelBox in
            try self.readPrefixSync(
                remotePath: remotePath,
                maxBytes: limit,
                expectedSize: expectedSize,
                cancelBox: cancelBox
            )
        }
    }

    private func readPrefixSync(
        remotePath: String,
        maxBytes: Int,
        expectedSize: UInt64?,
        cancelBox: CancellationBox
    ) throws -> (data: Data, totalSize: UInt64?, truncated: Bool) {
        let totalSize: UInt64? = expectedSize ?? (try? statSync(remotePath, followSymlinks: true).size)
        let rHandle = try openRemoteFile(path: remotePath, pflags: Self.pflagRead, attrs: SFTPFileAttributes())
        defer { try? closeRemoteHandle(rHandle) }

        let targetCap = maxBytes + 1
        var buffer = Data()
        buffer.reserveCapacity(min(targetCap, Int(min(totalSize ?? UInt64(targetCap), UInt64(targetCap)))))
        var offset: UInt64 = 0
        var reachedEOF = false
        let chunkLimit = maxReadChunkBytes

        while buffer.count < targetCap {
            if cancelBox.isCancelled { throw CancellationError() }
            let remaining = targetCap - buffer.count
            let askLen = UInt32(min(chunkLimit, remaining))
            let reqID = allocateID()
            var rw = WireWriter()
            rw.writeUInt32(reqID)
            rw.writeData(rHandle)
            rw.writeUInt64(offset)
            rw.writeUInt32(askLen)
            try sendPacket(type: .read, body: rw.data)

            let (t, b) = try receivePacket()
            if t == .status {
                var sr = WireReader(b)
                _ = try sr.readUInt32()
                let code = try sr.readUInt32()
                if code == SFTPError.statusEOF { reachedEOF = true; break }
                let msg = (try? sr.readString()) ?? ""
                throw SFTPError.remoteStatus(code: code, message: msg)
            }
            guard t == .data else { throw SFTPError.protocolViolation("READ 响应异常") }
            var dr = WireReader(b)
            _ = try dr.readUInt32()
            let chunk = try dr.readData()
            if chunk.isEmpty { reachedEOF = true; break }
            let takeCount = min(chunk.count, remaining)
            buffer.append(chunk.prefix(takeCount))
            offset += UInt64(takeCount)
        }

        let exceeded = buffer.count > maxBytes
        let slice = exceeded ? Data(buffer.prefix(maxBytes)) : buffer
        let effectiveTotal: UInt64? = reachedEOF ? UInt64(slice.count) : totalSize
        let isTruncated = exceeded || (!reachedEOF && (effectiveTotal.map { $0 > UInt64(slice.count) } ?? false))
        return (slice, effectiveTotal, isTruncated)
    }
}
