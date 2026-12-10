import Foundation

extension SFTPStreamClient {
    // MARK: - Low-level SFTP Wire Framing & Multiplexed Request I/O

    func openDirectory(_ path: String) async throws -> Data {
        let reqID = allocateRequestID()
        var writer = SFTPBufferWriter()
        writer.writeUInt32(reqID)
        writer.writeString(path)
        let (type, payload) = try await sendRequest(id: reqID, data: writer.framedPacket(type: .opendir))
        if type == SFTPPacketType.status.rawValue {
            throw try decodeStatusError(payload)
        }
        guard type == SFTPPacketType.handle.rawValue else {
            throw SFTPError.protocolViolation("OPENDIR 返回意外包类型 (\(type))")
        }
        var reader = SFTPBufferReader(payload)
        _ = try reader.readUInt32()
        return try reader.readData()
    }

    func readDirectoryBatch(handle: Data) async throws -> [(name: String, attrs: SFTPFileAttributes)] {
        let reqID = allocateRequestID()
        var writer = SFTPBufferWriter()
        writer.writeUInt32(reqID)
        writer.writeData(handle)
        let (type, payload) = try await sendRequest(id: reqID, data: writer.framedPacket(type: .readdir))
        if type == SFTPPacketType.status.rawValue {
            var reader = SFTPBufferReader(payload)
            _ = try reader.readUInt32()
            let code = try reader.readUInt32()
            if code == SFTPError.statusEOF {
                return []
            }
            let message = (try? reader.readString()) ?? ""
            throw SFTPError.remoteStatus(code: code, message: message)
        }
        guard type == SFTPPacketType.name.rawValue else {
            throw SFTPError.protocolViolation("READDIR 返回意外包类型 (\(type))")
        }
        var reader = SFTPBufferReader(payload)
        _ = try reader.readUInt32()
        let count = try reader.readUInt32()
        guard count <= 10_000 else {
            throw SFTPError.protocolViolation("单批目录项过多 (\(count))")
        }
        var batch: [(name: String, attrs: SFTPFileAttributes)] = []
        batch.reserveCapacity(Int(count))
        for _ in 0..<count {
            let filename = try reader.readString()
            _ = try reader.readString() // longname
            let attrs = try reader.readAttributes()
            batch.append((filename, attrs))
        }
        return batch
    }

    func openFile(_ path: String, pflags: UInt32, attrs: SFTPFileAttributes) async throws -> Data {
        let reqID = allocateRequestID()
        var writer = SFTPBufferWriter()
        writer.writeUInt32(reqID)
        writer.writeString(path)
        writer.writeUInt32(pflags)
        writer.writeAttributes(attrs)
        let (type, payload) = try await sendRequest(id: reqID, data: writer.framedPacket(type: .open))
        if type == SFTPPacketType.status.rawValue {
            throw try decodeStatusError(payload)
        }
        guard type == SFTPPacketType.handle.rawValue else {
            throw SFTPError.protocolViolation("OPEN 返回意外包类型 (\(type))")
        }
        var reader = SFTPBufferReader(payload)
        _ = try reader.readUInt32()
        return try reader.readData()
    }

    func closeHandle(_ handle: Data) async throws {
        let reqID = allocateRequestID()
        var writer = SFTPBufferWriter()
        writer.writeUInt32(reqID)
        writer.writeData(handle)
        let (type, payload) = try await sendRequest(id: reqID, data: writer.framedPacket(type: .close))
        try verifyOKStatus(type: type, payload: payload)
    }

    func readChunk(handle: Data, offset: UInt64, length: UInt32) async throws -> Data {
        let reqID = allocateRequestID()
        var writer = SFTPBufferWriter()
        writer.writeUInt32(reqID)
        writer.writeData(handle)
        writer.writeUInt64(offset)
        writer.writeUInt32(length)
        let (type, payload) = try await sendRequest(
            id: reqID, data: writer.framedPacket(type: .read),
            payload: .read(bytes: Int(length), blockSize: effectiveReadChunkSize)
        )
        if type == SFTPPacketType.status.rawValue {
            var reader = SFTPBufferReader(payload)
            _ = try reader.readUInt32()
            let code = try reader.readUInt32()
            if code == SFTPError.statusEOF {
                return Data()
            }
            let message = (try? reader.readString()) ?? ""
            throw SFTPError.remoteStatus(code: code, message: message)
        }
        guard type == SFTPPacketType.data.rawValue else {
            throw SFTPError.protocolViolation("READ 返回意外包类型 (\(type))")
        }
        var reader = SFTPBufferReader(payload)
        _ = try reader.readUInt32()
        return try reader.readData()
    }

    func enqueueWriteChunk(handle: Data, offset: UInt64, data: Data) throws -> AirTTYSFTPRequestQueue.Request {
        let reqID = allocateRequestID()
        var writer = SFTPBufferWriter()
        writer.writeUInt32(reqID)
        writer.writeData(handle)
        writer.writeUInt64(offset)
        writer.writeData(data)
        return try requests.enqueue(
            id: reqID, packet: writer.framedPacket(type: .write),
            payload: .write(bytes: data.count, blockSize: effectiveWriteChunkSize)
        )
    }

    func writeChunk(handle: Data, offset: UInt64, data: Data) async throws {
        let request = try enqueueWriteChunk(handle: handle, offset: offset, data: data)
        try await awaitWriteAcknowledgement(request)
    }

    func awaitWriteAcknowledgement(_ request: AirTTYSFTPRequestQueue.Request) async throws {
        let (type, payload) = try await requests.response(to: request)
        try verifyOKStatus(type: type, payload: payload)
    }

    func verifyOKStatus(type: UInt8, payload: Data) throws {
        guard type == SFTPPacketType.status.rawValue else {
            throw SFTPError.protocolViolation("预期 STATUS 包，实际收到 \(type)")
        }
        var reader = SFTPBufferReader(payload)
        _ = try reader.readUInt32()
        let code = try reader.readUInt32()
        if code == SFTPError.statusOK { return }
        let message = (try? reader.readString()) ?? ""
        throw SFTPError.remoteStatus(code: code, message: message)
    }

    func decodeStatusError(_ payload: Data) throws -> SFTPError {
        var reader = SFTPBufferReader(payload)
        _ = try reader.readUInt32()
        let code = try reader.readUInt32()
        let message = (try? reader.readString()) ?? ""
        return .remoteStatus(code: code, message: message)
    }

    func allocateRequestID() -> UInt32 {
        lock.lock()
        defer { lock.unlock() }
        let id = nextRequestID
        nextRequestID = nextRequestID == .max ? 1 : nextRequestID + 1
        return id
    }

    func sendRequest(
        id: UInt32, data: Data, payload: AirTTYSFTPRequestQueue.Payload = .control
    ) async throws -> (UInt8, Data) {
        let request = try requests.enqueue(id: id, packet: data, payload: payload)
        return try await requests.response(to: request)
    }

    private static func readBigEndianUInt32(_ data: Data, at index: Int) -> UInt32 {
        let b0 = UInt32(data[index]) << 24
        let b1 = UInt32(data[index + 1]) << 16
        let b2 = UInt32(data[index + 2]) << 8
        let b3 = UInt32(data[index + 3])
        return b0 | b1 | b2 | b3
    }

    func startReaderLoop() {
        Task { [weak self, handle, requests] in
            var buffer = Data()
            do {
                while true {
                    let data = try await handle.read(maxBytes: 256 * 1_024)
                    guard !data.isEmpty else { break }
                    guard let self else { return }
                    buffer.append(data)
                    try self.readFrames(from: &buffer)
                }
                guard buffer.isEmpty else { throw SFTPError.protocolViolation("SFTP 流在响应结束前关闭") }
                if requests.finish(.success(())) { await handle.close() }
            } catch {
                if requests.finish(.failure(error)) { await handle.close() }
            }
        }
    }

    private func readFrames(from buffer: inout Data) throws {
        var cursor = buffer.startIndex
        while buffer.endIndex - cursor >= 4 {
            let packetLength = Self.readBigEndianUInt32(buffer, at: cursor)
            let frameCap = lock.withLock { negotiatedMaxPacketLength }
            guard packetLength >= 1, packetLength <= frameCap else {
                throw SFTPError.protocolViolation("SFTP 帧长度无效 (\(packetLength))")
            }
            let end = cursor + 4 + Int(packetLength)
            guard end <= buffer.endIndex else { break }
            let type = buffer[cursor + 4]
            let data = Data(buffer[(cursor + 5)..<end])
            let id: UInt32
            if type == SFTPPacketType.version.rawValue {
                id = 0
            } else {
                guard data.count >= 4 else { throw SFTPError.protocolViolation("SFTP 响应缺少请求 ID") }
                id = Self.readBigEndianUInt32(data, at: data.startIndex)
            }
            requests.receive(id: id, type: type, data: data)
            cursor = end
        }
        buffer.removeSubrange(buffer.startIndex..<cursor)
    }

    func readLocalChunk(from handle: FileHandle, length: Int) throws -> Data {
        do {
            return try handle.read(upToCount: length) ?? Data()
        } catch {
            throw SFTPError.localFileError(error.localizedDescription)
        }
    }

    static func computeLocalTotalSize(at url: URL) -> UInt64 {
        let fm = FileManager.default
        if let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey]), vals.isDirectory != true {
            return UInt64(max(0, vals.fileSize ?? 0))
        }
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: []
        ) else { return 0 }
        var total: UInt64 = 0
        for case let fileURL as URL in enumerator {
            if let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
               vals.isRegularFile == true {
                total += UInt64(max(0, vals.fileSize ?? 0))
            }
        }
        return total
    }
}
