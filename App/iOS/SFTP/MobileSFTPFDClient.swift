import Darwin
import Foundation
import SSHMonCore

/// Native iOS SFTP v3 + OpenSSH `limits@openssh.com` client operating over the anonymous
/// POSIX `socketpair` FD returned by `SMMobile_OpenSFTPFD`.
///
/// Blocking POSIX `Darwin.read` / `Darwin.write` calls execute exclusively on a dedicated serial
/// `DispatchQueue` (never on Swift's cooperative thread pool), while `SocketState` guards the raw FD
/// under `NSLock` so `nonisolated public func close()` can immediately call `shutdown(rawFD, SHUT_RDWR)`
/// and wake any stalled socket operation without deadlocking.
public final class MobileSFTPFDClient: @unchecked Sendable {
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

    final class SocketState: @unchecked Sendable {
        private let lock = NSLock()
        private var fd: Int32
        private var maxReadChunk: Int = 65_536
        private var maxWriteChunk: Int = 65_536

        init(fd: Int32) {
            self.fd = fd
        }

        var currentFD: Int32 {
            lock.lock()
            defer { lock.unlock() }
            return fd
        }

        var maxReadChunkBytes: Int {
            get { lock.lock(); defer { lock.unlock() }; return maxReadChunk }
            set { lock.lock(); maxReadChunk = newValue; lock.unlock() }
        }

        var maxWriteChunkBytes: Int {
            get { lock.lock(); defer { lock.unlock() }; return maxWriteChunk }
            set { lock.lock(); maxWriteChunk = newValue; lock.unlock() }
        }

        func takeFDForClose() -> Int32 {
            lock.lock()
            let raw = fd
            fd = -1
            lock.unlock()
            return raw
        }
    }

    final class CancellationBox: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }

        func markCancelled() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }
    }

    static let pflagRead: UInt32 = 0x0000_0001
    static let pflagWrite: UInt32 = 0x0000_0002
    static let pflagAppend: UInt32 = 0x0000_0004
    static let pflagCreat: UInt32 = 0x0000_0008
    static let pflagTrunc: UInt32 = 0x0000_0010

    let socketState: SocketState
    let ioQueue: DispatchQueue

    // Mutated exclusively on `ioQueue`
    var nextRequestID: UInt32 = 1
    var supportsPosixRename: Bool = false
    var supportsLimitsExt: Bool = false

    public var maxReadChunkBytes: Int { socketState.maxReadChunkBytes }
    public var maxWriteChunkBytes: Int { socketState.maxWriteChunkBytes }

    public init(socketFD: Int32) throws {
        guard socketFD >= 0 else { throw SFTPError.disconnected }
        _ = Darwin.fcntl(socketFD, F_SETFD, FD_CLOEXEC)
        var one: Int32 = 1
        guard Darwin.setsockopt(socketFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            _ = Darwin.close(socketFD)
            throw SFTPError.disconnected
        }
        self.socketState = SocketState(fd: socketFD)
        self.ioQueue = DispatchQueue(
            label: "com.sshmon.ios.sftp.io.\(socketFD).\(UUID().uuidString.prefix(6))",
            qos: .userInitiated
        )
    }

    deinit {
        close()
    }

    public static func connect(socketFD: Int32) async throws -> MobileSFTPFDClient {
        let client = try MobileSFTPFDClient(socketFD: socketFD)
        do {
            try await client.performHandshake()
            return client
        } catch {
            client.close()
            throw error
        }
    }

    /// Immediately shuts down the underlying POSIX socket so any blocked `Darwin.read`/`Darwin.write`
    /// on `ioQueue` wakes at once, then closes the descriptor on `ioQueue` after unwinding.
    public func close() {
        let rawFD = socketState.takeFDForClose()
        guard rawFD >= 0 else { return }
        _ = Darwin.shutdown(rawFD, SHUT_RDWR)
        ioQueue.async {
            _ = Darwin.close(rawFD)
        }
    }

    func runOnIOQueue<T: Sendable>(
        _ work: @Sendable @escaping (CancellationBox) throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        let box = CancellationBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                ioQueue.async {
                    if box.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    do {
                        try continuation.resume(returning: work(box))
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            box.markCancelled()
        }
    }

    // MARK: - Handshake & OpenSSH Limits Negotiation

    public func performHandshake() async throws {
        try await runOnIOQueue { _ in
            try self.performHandshakeSync()
        }
    }

    private func performHandshakeSync() throws {
        var w = WireWriter()
        w.writeUInt32(3)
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
                _ = try lr.readUInt64()
                let maxRead = try lr.readUInt64()
                let maxWrite = try lr.readUInt64()
                if maxRead >= 32_768 {
                    socketState.maxReadChunkBytes = Int(min(262_144, maxRead))
                }
                if maxWrite >= 32_768 {
                    socketState.maxWriteChunkBytes = Int(min(262_144, maxWrite))
                }
            }
        }
    }

    // MARK: - Directory & Metadata Operations

    public func realPath(_ path: String) async throws -> String {
        try await runOnIOQueue { _ in
            let reqID = self.allocateID()
            var w = WireWriter()
            w.writeUInt32(reqID)
            w.writeString(path.isEmpty ? "." : path)
            try self.sendPacket(type: .realpath, body: w.data)

            let (t, b) = try self.receivePacket()
            if t == .status { try self.throwStatus(from: b) }
            guard t == .name else { throw SFTPError.protocolViolation("REALPATH 响应异常") }
            var r = WireReader(b)
            _ = try r.readUInt32()
            let count = try r.readUInt32()
            guard count >= 1 else { throw SFTPError.protocolViolation("REALPATH 空结果") }
            return SFTPPath.normalize(try r.readString())
        }
    }

    public func stat(_ path: String, followSymlinks: Bool = true) async throws -> SFTPFileAttributes {
        try await runOnIOQueue { _ in
            try self.statSync(path, followSymlinks: followSymlinks)
        }
    }

    func statSync(_ path: String, followSymlinks: Bool) throws -> SFTPFileAttributes {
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

    public func listDirectory(_ directoryPath: String) async throws -> [SFTPDirectoryEntry] {
        try await runOnIOQueue { box in
            try self.listDirectorySync(directoryPath, cancelBox: box)
        }
    }

    private func listDirectorySync(_ directoryPath: String, cancelBox: CancellationBox) throws -> [SFTPDirectoryEntry] {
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
            if cancelBox.isCancelled { throw CancellationError() }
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
                _ = try nr.readString()
                let attrs = try nr.readAttributes()
                if filename == "." || filename == ".." || filename.isEmpty { continue }
                let fullPath = SFTPPath.join(normDir, filename)
                let kind: SFTPDirectoryEntry.Kind
                var targetIsDir = false
                if attrs.isDirectory {
                    kind = .directory
                } else if attrs.isSymlink {
                    kind = .symlink
                    targetIsDir = (try? statSync(fullPath, followSymlinks: true).isDirectory) ?? false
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

    public func makeDirectory(_ path: String, permissions: UInt32 = 0o755) async throws {
        try await runOnIOQueue { _ in
            let reqID = self.allocateID()
            var w = WireWriter()
            w.writeUInt32(reqID)
            w.writeString(path)
            w.writeAttributes(SFTPFileAttributes(permissions: permissions))
            try self.sendPacket(type: .mkdir, body: w.data)
            try self.expectOKStatus()
        }
    }

    public func rename(from oldPath: String, to newPath: String) async throws {
        try await runOnIOQueue { _ in
            let reqID = self.allocateID()
            var w = WireWriter()
            w.writeUInt32(reqID)
            if self.supportsPosixRename {
                w.writeString("posix-rename@openssh.com")
                w.writeString(oldPath)
                w.writeString(newPath)
                try self.sendPacket(type: .extended, body: w.data)
            } else {
                w.writeString(oldPath)
                w.writeString(newPath)
                try self.sendPacket(type: .rename, body: w.data)
            }
            try self.expectOKStatus()
        }
    }

    public func removeFile(_ path: String) async throws {
        try await runOnIOQueue { _ in
            try self.removeFileSync(path)
        }
    }

    private func removeFileSync(_ path: String) throws {
        let reqID = allocateID()
        var w = WireWriter()
        w.writeUInt32(reqID)
        w.writeString(path)
        try sendPacket(type: .remove, body: w.data)
        try expectOKStatus()
    }

    public func removeDirectoryRecursive(_ path: String, maxDepth: Int = 16) async throws {
        try await runOnIOQueue { box in
            try self.removeDirectoryRecursiveSync(path, maxDepth: maxDepth, cancelBox: box)
        }
    }

    private func removeDirectoryRecursiveSync(_ path: String, maxDepth: Int, cancelBox: CancellationBox) throws {
        guard maxDepth > 0 else { throw SFTPError.protocolViolation("目录层级超过安全删除上限") }
        let children = try listDirectorySync(path, cancelBox: cancelBox)
        for item in children {
            if cancelBox.isCancelled { throw CancellationError() }
            if item.kind == .directory {
                try removeDirectoryRecursiveSync(item.path, maxDepth: maxDepth - 1, cancelBox: cancelBox)
            } else {
                try removeFileSync(item.path)
            }
        }
        let reqID = allocateID()
        var w = WireWriter()
        w.writeUInt32(reqID)
        w.writeString(path)
        try sendPacket(type: .rmdir, body: w.data)
        try expectOKStatus()
    }
}
