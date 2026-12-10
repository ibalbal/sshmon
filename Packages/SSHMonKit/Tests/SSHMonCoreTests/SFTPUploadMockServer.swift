import Darwin
import Foundation
@testable import SSHMonCore

/// Stateful in-memory mock SFTP v3 server for deterministic resumable upload tests.
final class SFTPUploadMockFS: @unchecked Sendable {
    struct Entry {
        var data: Data
        var permissions: UInt32
        var isSymlink: Bool
        var isDirectory: Bool
    }

    struct Config: Sendable {
        var advertisePosixRename: Bool = true
        var maxWriteLength: UInt64 = 64 * 1024
        var dropAfterWrittenBytes: Int? = nil
        var stallAllWrites: Bool = false
        var failStagingToTargetLegacyRenameAfterBackup: Bool = false
        var vanishStagingOnFirstLegacyRename: Bool = false
    }

    let lock = NSLock()
    var entries: [String: Entry] = [:]
    var realPathMap: [String: String] = [:]
    var failRealPathFor: [String: UInt32] = [:]
    var openCalls: [(path: String, flags: UInt32)] = []
    var openDirCalls: [String] = []
    var writeOffsets: [(path: String, offset: UInt64, length: Int)] = []
    var readCalls: [(path: String, offset: UInt64, length: UInt32)] = []
    var posixRenameCalls: [(from: String, to: String)] = []
    var legacyRenameCalls: [(from: String, to: String)] = []
    var removeCalls: [String] = []
    var closedHandles = 0
    var onNextWrite: (@Sendable () -> Void)?

    func resetTrace() {
        lock.withLock {
            openCalls.removeAll()
            openDirCalls.removeAll()
            writeOffsets.removeAll()
            readCalls.removeAll()
            posixRenameCalls.removeAll()
            legacyRenameCalls.removeAll()
            removeCalls.removeAll()
            closedHandles = 0
        }
    }

    static func runServer(fd: Int32, fs: SFTPUploadMockFS, config: Config) {
        var handles: [Data: String] = [:]
        var nextHandle = 1
        var bytesWrittenThisSession = 0
        var delayedAcknowledgements: [Data: [UInt32]] = [:]

        while let pkt = readPacket(fd: fd) {
            var dec = SFTPBufferReader(pkt)
            guard let msgType = try? dec.readUInt8() else { return }
            switch msgType {
            case SFTPPacketType.initialize.rawValue:
                var rep = SFTPBufferWriter()
                rep.writeUInt32(3)
                rep.writeString("limits@openssh.com")
                rep.writeString("1")
                if config.advertisePosixRename {
                    rep.writeString("posix-rename@openssh.com")
                    rep.writeString("1")
                }
                if !writeFramed(fd: fd, packet: rep.framedPacket(type: .version)) { return }

            case SFTPPacketType.extended.rawValue:
                guard let reqID = try? dec.readUInt32(),
                      let extName = try? dec.readString() else { return }
                if extName == "limits@openssh.com" {
                    var rep = SFTPBufferWriter()
                    rep.writeUInt32(reqID)
                    rep.writeUInt64(config.maxWriteLength + 4_096)
                    rep.writeUInt64(config.maxWriteLength)
                    rep.writeUInt64(config.maxWriteLength)
                    rep.writeUInt64(1024)
                    if !writeFramed(fd: fd, packet: rep.framedPacket(type: .extendedReply)) { return }
                } else if extName == "posix-rename@openssh.com" {
                    guard let oldPath = try? dec.readString(),
                          let newPath = try? dec.readString() else { return }
                    let ok: Bool = fs.lock.withLock {
                        fs.posixRenameCalls.append((oldPath, newPath))
                        guard let item = fs.entries.removeValue(forKey: oldPath) else { return false }
                        fs.entries[newPath] = item
                        return true
                    }
                    if !sendStatus(fd: fd, reqID: reqID, code: ok ? 0 : 2) { return }
                } else {
                    if !sendStatus(fd: fd, reqID: reqID, code: 8) { return }
                }

            case SFTPPacketType.stat.rawValue, SFTPPacketType.lstat.rawValue:
                guard let reqID = try? dec.readUInt32(),
                      let path = try? dec.readString() else { return }
                let entry = fs.lock.withLock { fs.entries[path] }
                guard let entry else {
                    if !sendStatus(fd: fd, reqID: reqID, code: SFTPError.statusNoSuchFile) { return }
                    continue
                }
                var rep = SFTPBufferWriter()
                rep.writeUInt32(reqID)
                rep.writeAttributes(SFTPFileAttributes(
                    size: UInt64(entry.data.count),
                    permissions: entry.permissions
                ))
                if !writeFramed(fd: fd, packet: rep.framedPacket(type: .attrs)) { return }

            case SFTPPacketType.open.rawValue:
                guard let reqID = try? dec.readUInt32(),
                      let path = try? dec.readString(),
                      let pflags = try? dec.readUInt32(),
                      let attrs = try? dec.readAttributes() else { return }
                let status: UInt32 = fs.lock.withLock {
                    fs.openCalls.append((path, pflags))
                    let isWrite = (pflags & SFTPStreamClient.openWrite) != 0
                    let isCreate = (pflags & SFTPStreamClient.openCreate) != 0
                    let isTrunc = (pflags & SFTPStreamClient.openTruncate) != 0
                    if var existing = fs.entries[path] {
                        if isWrite && isTrunc {
                            existing.data = Data()
                            fs.entries[path] = existing
                        }
                        return 0
                    }
                    guard isCreate else { return SFTPError.statusNoSuchFile }
                    let perms = 0o100000 | ((attrs.permissions ?? 0o644) & 0o777)
                    fs.entries[path] = .init(data: Data(), permissions: perms, isSymlink: false, isDirectory: false)
                    return 0
                }
                if status != 0 {
                    if !sendStatus(fd: fd, reqID: reqID, code: status) { return }
                    continue
                }
                let handle = Data("h-\(nextHandle)".utf8)
                nextHandle += 1
                handles[handle] = path
                var rep = SFTPBufferWriter()
                rep.writeUInt32(reqID)
                rep.writeData(handle)
                if !writeFramed(fd: fd, packet: rep.framedPacket(type: .handle)) { return }

            case SFTPPacketType.write.rawValue:
                guard let reqID = try? dec.readUInt32(),
                      let handle = try? dec.readData(),
                      let offset = try? dec.readUInt64(),
                      let chunk = try? dec.readData() else { return }
                guard let path = handles[handle] else {
                    if !sendStatus(fd: fd, reqID: reqID, code: SFTPError.statusFailure) { return }
                    continue
                }
                if let limit = config.dropAfterWrittenBytes, bytesWrittenThisSession >= limit {
                    return
                }
                let onWrite = fs.lock.withLock {
                    fs.writeOffsets.append((path, offset, chunk.count))
                    var entry = fs.entries[path] ?? .init(data: Data(), permissions: 0o100644, isSymlink: false, isDirectory: false)
                    let end = Int(offset) + chunk.count
                    if entry.data.count < end {
                        entry.data.append(Data(count: end - entry.data.count))
                    }
                    entry.data.replaceSubrange(Int(offset)..<end, with: chunk)
                    fs.entries[path] = entry
                    let notify = fs.onNextWrite
                    fs.onNextWrite = nil
                    return notify
                }
                bytesWrittenThisSession += chunk.count
                onWrite?()
                if config.stallAllWrites {
                    delayedAcknowledgements[handle, default: []].append(reqID)
                    continue
                }
                if !sendStatus(fd: fd, reqID: reqID, code: 0) { return }

            case SFTPPacketType.read.rawValue:
                guard let reqID = try? dec.readUInt32(),
                      let handle = try? dec.readData(),
                      let offset = try? dec.readUInt64(),
                      let length = try? dec.readUInt32() else { return }
                guard let path = handles[handle] else {
                    if !sendStatus(fd: fd, reqID: reqID, code: SFTPError.statusFailure) { return }
                    continue
                }
                let slice: Data? = fs.lock.withLock {
                    fs.readCalls.append((path, offset, length))
                    guard let entry = fs.entries[path], Int(offset) < entry.data.count else { return nil }
                    let end = min(entry.data.count, Int(offset) + Int(length))
                    return entry.data.subdata(in: Int(offset)..<end)
                }
                if let slice {
                    var rep = SFTPBufferWriter()
                    rep.writeUInt32(reqID)
                    rep.writeData(slice)
                    if !writeFramed(fd: fd, packet: rep.framedPacket(type: .data)) { return }
                } else {
                    if !sendStatus(fd: fd, reqID: reqID, code: SFTPError.statusEOF) { return }
                }

            case SFTPPacketType.realpath.rawValue:
                guard let reqID = try? dec.readUInt32(),
                      let path = try? dec.readString() else { return }
                let outcome: (resolved: String?, errCode: UInt32) = fs.lock.withLock {
                    if let code = fs.failRealPathFor[path] {
                        return (nil, code)
                    }
                    if let mapped = fs.realPathMap[path] {
                        return (mapped, 0)
                    }
                    if fs.entries[path] != nil {
                        return (SFTPPath.normalize(path), 0)
                    }
                    return (nil, SFTPError.statusNoSuchFile)
                }
                if let resolved = outcome.resolved {
                    var rep = SFTPBufferWriter()
                    rep.writeUInt32(reqID)
                    rep.writeUInt32(1)
                    rep.writeString(resolved)
                    rep.writeString(resolved)
                    rep.writeAttributes(SFTPFileAttributes())
                    if !writeFramed(fd: fd, packet: rep.framedPacket(type: .name)) { return }
                } else {
                    if !sendStatus(fd: fd, reqID: reqID, code: outcome.errCode) { return }
                }

            case SFTPPacketType.opendir.rawValue:
                guard let reqID = try? dec.readUInt32(),
                      let path = try? dec.readString() else { return }
                fs.lock.withLock { fs.openDirCalls.append(path) }
                let handle = Data("d-\(nextHandle)".utf8)
                nextHandle += 1
                handles[handle] = path
                var rep = SFTPBufferWriter()
                rep.writeUInt32(reqID)
                rep.writeData(handle)
                if !writeFramed(fd: fd, packet: rep.framedPacket(type: .handle)) { return }

            case SFTPPacketType.readdir.rawValue:
                guard let reqID = try? dec.readUInt32(),
                      let _ = try? dec.readData() else { return }
                if !sendStatus(fd: fd, reqID: reqID, code: SFTPError.statusEOF) { return }

            case SFTPPacketType.mkdir.rawValue:
                guard let reqID = try? dec.readUInt32(),
                      let path = try? dec.readString(),
                      let _ = try? dec.readAttributes() else { return }
                fs.lock.withLock {
                    fs.entries[path] = .init(data: Data(), permissions: 0o040755, isSymlink: false, isDirectory: true)
                }
                if !sendStatus(fd: fd, reqID: reqID, code: 0) { return }

            case SFTPPacketType.rename.rawValue:
                guard let reqID = try? dec.readUInt32(),
                      let oldPath = try? dec.readString(),
                      let newPath = try? dec.readString() else { return }
                let code: UInt32 = fs.lock.withLock {
                    fs.legacyRenameCalls.append((oldPath, newPath))
                    if config.vanishStagingOnFirstLegacyRename && oldPath.contains(SFTPStreamClient.uploadStagingPrefix) {
                        fs.entries.removeValue(forKey: oldPath)
                        return SFTPError.statusNoSuchFile
                    }
                    if config.failStagingToTargetLegacyRenameAfterBackup
                        && oldPath.contains(SFTPStreamClient.uploadStagingPrefix)
                        && fs.entries[newPath] == nil {
                        return SFTPError.statusFailure
                    }
                    if fs.entries[newPath] != nil {
                        return SFTPError.statusFailure
                    }
                    guard let item = fs.entries.removeValue(forKey: oldPath) else {
                        return SFTPError.statusNoSuchFile
                    }
                    fs.entries[newPath] = item
                    return 0
                }
                if !sendStatus(fd: fd, reqID: reqID, code: code) { return }

            case SFTPPacketType.remove.rawValue:
                guard let reqID = try? dec.readUInt32(),
                      let path = try? dec.readString() else { return }
                let existed: Bool = fs.lock.withLock {
                    fs.removeCalls.append(path)
                    return fs.entries.removeValue(forKey: path) != nil
                }
                if !sendStatus(fd: fd, reqID: reqID, code: existed ? 0 : SFTPError.statusNoSuchFile) { return }

            case SFTPPacketType.close.rawValue:
                guard let reqID = try? dec.readUInt32(),
                      let handle = try? dec.readData() else { return }
                handles.removeValue(forKey: handle)
                for writeID in delayedAcknowledgements.removeValue(forKey: handle) ?? [] {
                    if !sendStatus(fd: fd, reqID: writeID, code: 0) { return }
                }
                fs.lock.withLock { fs.closedHandles += 1 }
                if !sendStatus(fd: fd, reqID: reqID, code: 0) { return }

            default:
                return
            }
        }
    }

    private static func sendStatus(fd: Int32, reqID: UInt32, code: UInt32) -> Bool {
        var writer = SFTPBufferWriter()
        writer.writeUInt32(reqID)
        writer.writeUInt32(code)
        writer.writeString(code == 0 ? "OK" : "ERR")
        writer.writeString("")
        return writeFramed(fd: fd, packet: writer.framedPacket(type: .status))
    }

    private static func readPacket(fd: Int32) -> Data? {
        guard let hdr = readExact(fd: fd, count: 4) else { return nil }
        let len = hdr.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self)) }
        guard len > 0, len <= 1_048_576 else { return nil }
        return readExact(fd: fd, count: Int(len))
    }

    private static func readExact(fd: Int32, count: Int) -> Data? {
        var data = Data(count: count)
        var off = 0
        while off < count {
            let n = data.withUnsafeMutableBytes {
                Darwin.read(fd, $0.baseAddress!.advanced(by: off), count - off)
            }
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return nil }
            off += n
        }
        return data
    }

    private static func writeFramed(fd: Int32, packet: Data) -> Bool {
        packet.withUnsafeBytes { ptr in
            var off = 0
            while off < ptr.count {
                let n = Darwin.write(fd, ptr.baseAddress!.advanced(by: off), ptr.count - off)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { return false }
                off += n
            }
            return true
        }
    }
}
