import Darwin
import Foundation
import SSHMonCore

/// Native iOS SFTP v3 + OpenSSH `limits@openssh.com` client operating directly over the
/// anonymous POSIX `socketpair` FD returned by `SMMobile_OpenSFTPFD` (supports Direct SSH,
/// Jump Bastions, Mesh `SUBNET_TCP`, Mesh `HOST_SSH`, and zero-SSHD `PEER_SFTP`).
public actor MobileSFTPFDClient {
    enum PacketType: UInt8 {
        case initialize = 1
        case version = 2
        case open = 3
        case close = 4
        case read = 5
        case write = 6
        case lstat = 7
        case opendir = 11
        case readdir = 12
        case remove = 13
        case mkdir = 14
        case rmdir = 15
        case realpath = 16
        case stat = 17
        case rename = 18
        case status = 101
        case handle = 102
        case data = 103
        case name = 104
        case attrs = 105
        case extended = 200
        case extendedReply = 201
    }

    static let pflagRead: UInt32 = 0x0000_0001
    static let pflagWrite: UInt32 = 0x0000_0002
    static let pflagAppend: UInt32 = 0x0000_0004
    static let pflagCreat: UInt32 = 0x0000_0008
    static let pflagTrunc: UInt32 = 0x0000_0010

    private var fd: Int32
    private var nextRequestID: UInt32 = 1
    private var supportsPosixRename: Bool = false
    private var supportsLimitsExt: Bool = false
    public private(set) var maxReadChunkBytes: Int = 65_536
    public private(set) var maxWriteChunkBytes: Int = 65_536

    public init(socketFD: Int32) throws {
        guard socketFD >= 0 else { throw SFTPError.disconnected }
        var one: Int32 = 1
        _ = Darwin.setsockopt(socketFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        self.fd = socketFD
    }

    deinit {
        if fd >= 0 {
            _ = Darwin.close(fd)
        }
    }

    public static func connect(socketFD: Int32) async throws -> MobileSFTPFDClient {
        let client = try MobileSFTPFDClient(socketFD: socketFD)
        try await client.performHandshake()
        return client
    }

    public func close() {
        if fd >= 0 {
            _ = Darwin.shutdown(fd, SHUT_RDWR)
            _ = Darwin.close(fd)
            fd = -1
        }
    }

    // MARK: - Handshake & OpenSSH Limits Negotiation

    public func performHandshake() throws {
        var w = WireWriter()
        w.writeUInt32(3) // SFTP protocol v3
        try sendPacket(type: .initialize, body: w.data)

        let (respType, respBody) = try receivePacket()
        guard respType == .version else {
            throw SFTPError.protocolViolation("握手未返回 VERSION 包")
        }
        var r = WireReader(respBody)
        let version = try r.readUInt32()
        guard version == 3 else {
            throw SFTPError.protocolViolation("不支持的 SFTP 版本 \(version)")
        }
        while r.remaining > 0 {
            let extName = try r.readString()
            let extVal = try r.readString()
            if extName == "posix-rename@openssh.com" && extVal == "1" {
                supportsPosixRename = true
            } else if extName == "limits@openssh.com" && extVal == "1" {
                supportsLimitsExt = true
            }
        }

        if supportsLimitsExt {
            let reqID = allocateID()
            var lw = WireWriter()
            lw.writeUInt32(reqID)
            lw.writeString("limits@openssh.com")
            try sendPacket(type: .extended, body: lw.data)
            let (lt, lb) = try receivePacket()
            if lt == .extendedReply {
                var lr = WireReader(lb)
                _ = try lr.readUInt32()
                _ = try lr.readUInt64() // maxPacketLength
                let maxRead = try lr.readUInt64()
                let maxWrite = try lr.readUInt64()
                if maxRead >= 32_768 {
                    maxReadChunkBytes = Int(min(262_144, maxRead))
                }
                if maxWrite >= 32_768 {
                    maxWriteChunkBytes = Int(min(262_144, maxWrite))
                }
            }
        }
    }

    // MARK: - Directory & Metadata Operations

    public func realPath(_ path: String) throws -> String {
        let reqID = allocateID()
        var w = WireWriter()
        w.writeUInt32(reqID)
        w.writeString(path.isEmpty ? "." : path)
        try sendPacket(type: .realpath, body: w.data)

        let (t, b) = try receivePacket()
        if t == .status { try throwStatus(from: b) }
        guard t == .name else { throw SFTPError.protocolViolation("REALPATH 响应异常") }
        var r = WireReader(b)
        _ = try r.readUInt32()
        let count = try r.readUInt32()
        guard count >= 1 else { throw SFTPError.protocolViolation("REALPATH 空结果") }
        return SFTPPath.normalize(try r.readString())
    }

    public func stat(_ path: String, followSymlinks: Bool = true) throws -> SFTPFileAttributes {
        let reqID = allocateID()
        var w = WireWriter()
        w.writeUInt32(reqID)
        w.writeString(path)
        try sendPacket(type: followSymlinks ? .stat : .lstat, body: w.data)

        let (t, b) = try receivePacket()
        if t == .status { try throwStatus(from: b) }
        guard t == .attrs else { throw SFTPError.protocolViolation("STAT 响应异常") }
        var r = WireReader(b)
        _ = try r.readUInt32()
        return try r.readAttributes()
    }

    public func listDirectory(_ directoryPath: String) throws -> [SFTPDirectoryEntry] {
        let normDir = SFTPPath.normalize(directoryPath)
        let openID = allocateID()
        var ow = WireWriter()
        ow.writeUInt32(openID)
        ow.writeString(normDir)
        try sendPacket(type: .opendir, body: ow.data)

        let dirHandle = try expectHandle()
        defer { try? closeRemoteHandle(dirHandle) }

        var entries: [SFTPDirectoryEntry] = []
        while true {
            let readID = allocateID()
            var rw = WireWriter()
            rw.writeUInt32(readID)
            rw.writeData(dirHandle)
            try sendPacket(type: .readdir, body: rw.data)

            let (t, b) = try receivePacket()
            if t == .status {
                var sr = WireReader(b)
                _ = try sr.readUInt32()
                let code = try sr.readUInt32()
                if code == SFTPError.statusEOF { break }
                let msg = (try? sr.readString()) ?? ""
                throw SFTPError.remoteStatus(code: code, message: msg)
            }
            guard t == .name else { throw SFTPError.protocolViolation("READDIR 响应异常") }
            var nr = WireReader(b)
            _ = try nr.readUInt32()
            let count = try nr.readUInt32()
            for _ in 0..<count {
                let filename = try nr.readString()
                _ = try nr.readString() // longname
                let attrs = try nr.readAttributes()
                if filename == "." || filename == ".." || filename.isEmpty { continue }
                let fullPath = SFTPPath.join(normDir, filename)
                let kind: SFTPDirectoryEntry.Kind
                var targetIsDir = false
                if attrs.isDirectory {
                    kind = .directory
                } else if attrs.isSymlink {
                    kind = .symlink
                    targetIsDir = (try? stat(fullPath, followSymlinks: true).isDirectory) ?? false
                } else if attrs.isRegularFile {
                    kind = .regularFile
                } else {
                    kind = .other
                }
                entries.append(SFTPDirectoryEntry(
                    name: filename,
                    path: fullPath,
                    kind: kind,
                    targetIsDirectory: targetIsDir,
                    size: attrs.size,
                    permissions: attrs.permissions,
                    modifiedAt: attrs.modificationTime
                ))
            }
        }

        return entries.sorted { lhs, rhs in
            if lhs.navigatesAsDirectory != rhs.navigatesAsDirectory {
                return lhs.navigatesAsDirectory && !rhs.navigatesAsDirectory
            }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    public func makeDirectory(_ path: String, permissions: UInt32 = 0o755) throws {
        let reqID = allocateID()
        var w = WireWriter()
        w.writeUInt32(reqID)
        w.writeString(path)
        w.writeAttributes(SFTPFileAttributes(permissions: permissions))
        try sendPacket(type: .mkdir, body: w.data)
        try expectOKStatus()
    }

    public func rename(from oldPath: String, to newPath: String) throws {
        let reqID = allocateID()
        var w = WireWriter()
        w.writeUInt32(reqID)
        if supportsPosixRename {
            w.writeString("posix-rename@openssh.com")
            w.writeString(oldPath)
            w.writeString(newPath)
            try sendPacket(type: .extended, body: w.data)
        } else {
            w.writeString(oldPath)
            w.writeString(newPath)
            try sendPacket(type: .rename, body: w.data)
        }
        try expectOKStatus()
    }

    public func removeFile(_ path: String) throws {
        let reqID = allocateID()
        var w = WireWriter()
        w.writeUInt32(reqID)
        w.writeString(path)
        try sendPacket(type: .remove, body: w.data)
        try expectOKStatus()
    }

    public func removeDirectoryRecursive(_ path: String, maxDepth: Int = 16) throws {
        guard maxDepth > 0 else { throw SFTPError.protocolViolation("目录层级超过安全删除上限") }
        let children = try listDirectory(path)
        for item in children {
            if item.kind == .directory {
                try removeDirectoryRecursive(item.path, maxDepth: maxDepth - 1)
            } else {
                try removeFile(item.path)
            }
        }
        let reqID = allocateID()
        var w = WireWriter()
        w.writeUInt32(reqID)
        w.writeString(path)
        try sendPacket(type: .rmdir, body: w.data)
        try expectOKStatus()
    }

    // MARK: - Low-Level SFTP Helpers & POSIX Socket I/O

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
        guard fd >= 0 else { throw SFTPError.disconnected }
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
                guard fd >= 0 else { throw SFTPError.disconnected }
                let n = Darwin.write(fd, base.advanced(by: written), data.count - written)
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
                guard fd >= 0 else { throw SFTPError.disconnected }
                let n = Darwin.read(fd, base.advanced(by: offset), count - offset)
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
