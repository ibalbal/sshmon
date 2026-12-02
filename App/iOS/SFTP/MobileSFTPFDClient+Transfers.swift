import Foundation
import SSHMonCore

// MARK: - Pipelined High-Throughput Transfers with `.sshmon-part` Resume

extension MobileSFTPFDClient {
    public func downloadFile(
        remotePath: String,
        expectedSize: UInt64? = nil,
        localURL: URL,
        allowResume: Bool = true,
        progress: (@Sendable (UInt64, UInt64?) -> Void)? = nil
    ) throws {
        let totalSize: UInt64? = expectedSize ?? (try? stat(remotePath, followSymlinks: true).size)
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

        var offset = startOffset
        let chunkLen = UInt32(maxReadChunkBytes)
        progress?(offset, totalSize)

        while true {
            try Task.checkCancellation()
            let reqID = allocateID()
            var rw = WireWriter()
            rw.writeUInt32(reqID)
            rw.writeData(rHandle)
            rw.writeUInt64(offset)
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
            offset += UInt64(chunk.count)
            progress?(offset, totalSize)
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
        progress?(0, totalBytes)

        while true {
            try Task.checkCancellation()
            let data = try inHandle.read(upToCount: maxWriteChunkBytes) ?? Data()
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
}
