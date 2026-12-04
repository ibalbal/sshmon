import Darwin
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
        let t0 = DispatchTime.now().uptimeNanoseconds
        let (type, payload) = try await sendRequest(id: reqID, data: writer.framedPacket(type: .read))
        let elapsedSec = Double(DispatchTime.now().uptimeNanoseconds &- t0) / 1_000_000_000.0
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
        let chunk = try reader.readData()
        recordTransferSample(bytes: chunk.count, durationSeconds: elapsedSec)
        return chunk
    }

    func writeChunk(handle: Data, offset: UInt64, data: Data) async throws {
        let reqID = allocateRequestID()
        var writer = SFTPBufferWriter()
        writer.writeUInt32(reqID)
        writer.writeData(handle)
        writer.writeUInt64(offset)
        writer.writeData(data)
        let t0 = DispatchTime.now().uptimeNanoseconds
        let (type, payload) = try await sendRequest(id: reqID, data: writer.framedPacket(type: .write))
        let elapsedSec = Double(DispatchTime.now().uptimeNanoseconds &- t0) / 1_000_000_000.0
        try verifyOKStatus(type: type, payload: payload)
        recordTransferSample(bytes: data.count, durationSeconds: elapsedSec)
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

    func sendRequest(id: UInt32, data: Data) async throws -> (UInt8, Data) {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if closed {
                    lock.unlock()
                    continuation.resume(throwing: SFTPError.disconnected)
                    return
                }
                pendingRequests[id] = continuation
                lock.unlock()
                do {
                    try writeRaw(data)
                } catch {
                    lock.lock()
                    let removed = pendingRequests.removeValue(forKey: id)
                    lock.unlock()
                    removed?.resume(throwing: error)
                }
            }
        } onCancel: { [weak self] in
            self?.cancelRequest(id: id)
        }
    }

    private func cancelRequest(id: UInt32) {
        lock.lock()
        let waiter = pendingRequests.removeValue(forKey: id)
        lock.unlock()
        waiter?.resume(throwing: SFTPError.cancelled)
    }

    func writeRaw(_ data: Data) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        guard !writeClosed else { throw SFTPError.disconnected }
        try withExtendedLifetime(writeHandle) {
            let fd = writeHandle.fileDescriptor
            guard fd >= 0 else { throw SFTPError.disconnected }
            try data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var written = 0
                while written < raw.count {
                    let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw SFTPError.disconnected
                    }
                    if n == 0 { throw SFTPError.disconnected }
                    written += n
                }
            }
        }
    }

    static func readFDChunk(from handle: FileHandle, maxBytes: Int) -> Data? {
        withExtendedLifetime(handle) {
            let fd = handle.fileDescriptor
            guard fd >= 0, maxBytes > 0 else { return nil }
            var scratch = Data(count: maxBytes)
            let readCount: Int = scratch.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { return -1 }
                while true {
                    let n = Darwin.read(fd, base, maxBytes)
                    if n < 0 && errno == EINTR { continue }
                    return n
                }
            }
            guard readCount > 0 else { return nil }
            if readCount < maxBytes {
                scratch.removeSubrange(readCount..<maxBytes)
            }
            return scratch
        }
    }

    private static func readBigEndianUInt32(_ data: Data, at index: Int) -> UInt32 {
        let b0 = UInt32(data[index]) << 24
        let b1 = UInt32(data[index + 1]) << 16
        let b2 = UInt32(data[index + 2]) << 8
        let b3 = UInt32(data[index + 3])
        return b0 | b1 | b2 | b3
    }

    func startReaderLoop() {
        let handle = readHandle
        let sameAsWrite = (readHandle === writeHandle)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            defer {
                if let self {
                    let closeDeferredRead = self.lock.withLock { () -> Bool in
                        self.readerLoopExited = true
                        if self.handlesClosed && !self.readHandleClosed {
                            self.readHandleClosed = true
                            return true
                        }
                        return false
                    }
                    if closeDeferredRead && !sameAsWrite {
                        try? handle.close()
                    }
                } else if !sameAsWrite {
                    try? handle.close()
                }
            }
            var buffer = Data()
            var cursor = 0
            while let chunk = Self.readFDChunk(from: handle, maxBytes: 262_144) {
                guard let self else { return }
                buffer.append(chunk)
                let frameCap = self.lock.withLock { self.negotiatedMaxPacketLength }
                do {
                    while (buffer.count - cursor) >= 4 {
                        let start = buffer.startIndex + cursor
                        let packetLength = Self.readBigEndianUInt32(buffer, at: start)
                        guard packetLength >= 1, packetLength <= frameCap else {
                            throw SFTPError.protocolViolation("SFTP 帧长度无效 (\(packetLength))")
                        }
                        let totalFrame = 4 + Int(packetLength)
                        guard (buffer.count - cursor) >= totalFrame else { break }
                        let packetType = buffer[start + 4]
                        let payload = Data(buffer[(start + 5)..<(start + totalFrame)])
                        cursor += totalFrame
                        self.dispatchInboundPacket(type: packetType, payload: payload)
                    }
                    if cursor > 0 {
                        if cursor == buffer.count {
                            buffer.removeAll(keepingCapacity: buffer.count <= 1_048_576)
                            cursor = 0
                        } else if cursor >= 262_144 {
                            buffer.removeSubrange(0..<cursor)
                            cursor = 0
                        }
                    }
                } catch {
                    self.failAllPending(with: error)
                    return
                }
            }
            self?.failAllPending(with: SFTPError.disconnected)
        }
    }

    private func dispatchInboundPacket(type: UInt8, payload: Data) {
        if type == SFTPPacketType.version.rawValue {
            lock.lock()
            let waiter = handshakeWaiter
            handshakeWaiter = nil
            lock.unlock()
            waiter?.resume(returning: (type, payload))
            return
        }
        guard payload.count >= 4 else { return }
        let reqID = Self.readBigEndianUInt32(payload, at: payload.startIndex)
        lock.lock()
        let waiter = pendingRequests.removeValue(forKey: reqID)
        lock.unlock()
        waiter?.resume(returning: (type, payload))
    }

    func failAllPending(with error: Error) {
        lock.lock()
        closed = true
        let handshake = handshakeWaiter
        handshakeWaiter = nil
        let waiters = Array(pendingRequests.values)
        pendingRequests.removeAll()
        lock.unlock()
        handshake?.resume(throwing: error)
        for waiter in waiters {
            waiter.resume(throwing: error)
        }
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
