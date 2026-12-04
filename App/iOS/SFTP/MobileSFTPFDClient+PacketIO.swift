import Darwin
import Foundation
import SSHMonCore

// MARK: - Low-Level SFTP Helpers & POSIX Socket I/O (`ioQueue`-exclusive)

extension MobileSFTPFDClient {
    func allocateID() -> UInt32 {
        defer { nextRequestID &+= 1 }
        if nextRequestID == 0 { nextRequestID = 1 }
        return nextRequestID
    }

    func openRemoteFile(path: String, pflags: UInt32, attrs: SFTPFileAttributes) throws -> Data {
        let reqID = allocateID()
        var w = WireWriter()
        w.writeUInt32(reqID)
        w.writeString(path)
        w.writeUInt32(pflags)
        w.writeAttributes(attrs)
        try sendPacket(type: .open, body: w.data)
        return try expectHandle()
    }

    func closeRemoteHandle(_ handle: Data) throws {
        let reqID = allocateID()
        var w = WireWriter()
        w.writeUInt32(reqID)
        w.writeData(handle)
        try sendPacket(type: .close, body: w.data)
        try expectOKStatus()
    }

    func expectHandle() throws -> Data {
        let (t, b) = try receivePacket()
        if t == .status { try throwStatus(from: b) }
        guard t == .handle else { throw SFTPError.protocolViolation("未收到文件句柄") }
        var r = WireReader(b)
        _ = try r.readUInt32()
        return try r.readData()
    }

    func expectOKStatus() throws {
        let (t, b) = try receivePacket()
        guard t == .status else { throw SFTPError.protocolViolation("预期 STATUS 响应") }
        var r = WireReader(b)
        _ = try r.readUInt32()
        let code = try r.readUInt32()
        if code != SFTPError.statusOK {
            let msg = (try? r.readString()) ?? ""
            throw SFTPError.remoteStatus(code: code, message: msg)
        }
    }

    func throwStatus(from body: Data) throws -> Never {
        var r = WireReader(body)
        _ = try r.readUInt32()
        let code = try r.readUInt32()
        let msg = (try? r.readString()) ?? ""
        throw SFTPError.remoteStatus(code: code, message: msg)
    }

    func sendPacket(type: PacketType, body: Data) throws {
        guard socketState.currentFD >= 0 else { throw SFTPError.disconnected }
        var packet = Data(capacity: 5 + body.count)
        var lenBig = UInt32(1 + body.count).bigEndian
        withUnsafeBytes(of: &lenBig) { packet.append(contentsOf: $0) }
        packet.append(type.rawValue)
        packet.append(body)
        try writeAll(packet)
    }

    func receivePacket() throws -> (PacketType, Data) {
        let header = try readExact(4)
        let length = (UInt32(header[0]) << 24)
            | (UInt32(header[1]) << 16)
            | (UInt32(header[2]) << 8)
            | UInt32(header[3])
        guard length >= 1, length <= 16 * 1024 * 1024 else {
            throw SFTPError.protocolViolation("SFTP 包长度异常: \(length)")
        }
        let payload = try readExact(Int(length))
        guard let kind = PacketType(rawValue: payload[0]) else {
            throw SFTPError.protocolViolation("未知 SFTP 包类型: \(payload[0])")
        }
        return (kind, payload.subdata(in: 1..<payload.count))
    }

    private func writeAll(_ data: Data) throws {
        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var written = 0
            while written < data.count {
                let rawFD = socketState.currentFD
                guard rawFD >= 0 else { throw SFTPError.disconnected }
                let n = Darwin.write(rawFD, base.advanced(by: written), data.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw SFTPError.disconnected
                }
                if n == 0 { throw SFTPError.disconnected }
                written += n
            }
        }
    }

    private func readExact(_ count: Int) throws -> Data {
        var buf = Data(count: count)
        try buf.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var offset = 0
            while offset < count {
                let rawFD = socketState.currentFD
                guard rawFD >= 0 else { throw SFTPError.disconnected }
                let n = Darwin.read(rawFD, base.advanced(by: offset), count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw SFTPError.disconnected
                }
                if n == 0 { throw SFTPError.disconnected }
                offset += n
            }
        }
        return buf
    }
}
