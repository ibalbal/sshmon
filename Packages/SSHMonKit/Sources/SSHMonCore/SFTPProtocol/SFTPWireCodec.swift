import Foundation

// MARK: - SFTP v3 Binary Wire Codec

package enum SFTPPacketType: UInt8, Sendable {
    case initialize = 1
    case version = 2
    case open = 3
    case close = 4
    case read = 5
    case write = 6
    case lstat = 7
    case setstat = 9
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

package struct SFTPBufferWriter {
    package init() {}
    package private(set) var data = Data()

    package mutating func writeUInt8(_ value: UInt8) {
        data.append(value)
    }

    package mutating func writeUInt32(_ value: UInt32) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
    }

    package mutating func writeUInt64(_ value: UInt64) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
    }

    package mutating func writeData(_ bytes: Data) {
        writeUInt32(UInt32(bytes.count))
        data.append(bytes)
    }

    package mutating func writeString(_ text: String) {
        writeData(Data(text.utf8))
    }

    package mutating func writeAttributes(_ attrs: SFTPFileAttributes) {
        var flags: UInt32 = 0
        if attrs.size != nil { flags |= SFTPFileAttributes.flagSize }
        if attrs.uid != nil && attrs.gid != nil { flags |= SFTPFileAttributes.flagUIDGID }
        if attrs.permissions != nil { flags |= SFTPFileAttributes.flagPermissions }
        if attrs.accessTime != nil && attrs.modificationTime != nil { flags |= SFTPFileAttributes.flagAcModTime }
        writeUInt32(flags)
        if let size = attrs.size { writeUInt64(size) }
        if let uid = attrs.uid, let gid = attrs.gid { writeUInt32(uid); writeUInt32(gid) }
        if let perms = attrs.permissions { writeUInt32(perms) }
        if let atime = attrs.accessTime, let mtime = attrs.modificationTime {
            writeUInt32(UInt32(clamping: Int64(atime.timeIntervalSince1970)))
            writeUInt32(UInt32(clamping: Int64(mtime.timeIntervalSince1970)))
        }
    }

    package func framedPacket(type: SFTPPacketType) -> Data {
        var out = Data(capacity: 5 + data.count)
        var lenBig = UInt32(1 + data.count).bigEndian
        withUnsafeBytes(of: &lenBig) { out.append(contentsOf: $0) }
        out.append(type.rawValue)
        out.append(data)
        return out
    }
}

package struct SFTPBufferReader {
    private let bytes: [UInt8]
    package private(set) var offset = 0

    package init(_ data: Data) {
        self.bytes = Array(data)
    }

    package var remaining: Int { bytes.count - offset }

    package mutating func readUInt8() throws -> UInt8 {
        guard remaining >= 1 else { throw SFTPError.protocolViolation("数据包长度不足 1 字节") }
        let v = bytes[offset]
        offset += 1
        return v
    }

    package mutating func readUInt32() throws -> UInt32 {
        guard remaining >= 4 else { throw SFTPError.protocolViolation("数据包长度不足 4 字节") }
        let v = (UInt32(bytes[offset]) << 24)
            | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8)
            | UInt32(bytes[offset + 3])
        offset += 4
        return v
    }

    package mutating func readUInt64() throws -> UInt64 {
        let hi = try UInt64(readUInt32())
        let lo = try UInt64(readUInt32())
        return (hi << 32) | lo
    }

    package mutating func readData() throws -> Data {
        let len = Int(try readUInt32())
        guard len >= 0, len <= remaining else {
            throw SFTPError.protocolViolation("字符串或数据段长度越界")
        }
        let slice = Data(bytes[offset..<(offset + len)])
        offset += len
        return slice
    }

    package mutating func readString() throws -> String {
        let raw = try readData()
        return String(decoding: raw, as: UTF8.self)
    }

    package mutating func readAttributes() throws -> SFTPFileAttributes {
        let flags = try readUInt32()
        var attrs = SFTPFileAttributes()
        if (flags & SFTPFileAttributes.flagSize) != 0 {
            attrs.size = try readUInt64()
        }
        if (flags & SFTPFileAttributes.flagUIDGID) != 0 {
            attrs.uid = try readUInt32()
            attrs.gid = try readUInt32()
        }
        if (flags & SFTPFileAttributes.flagPermissions) != 0 {
            attrs.permissions = try readUInt32()
        }
        if (flags & SFTPFileAttributes.flagAcModTime) != 0 {
            let atime = try readUInt32()
            let mtime = try readUInt32()
            attrs.accessTime = Date(timeIntervalSince1970: TimeInterval(atime))
            attrs.modificationTime = Date(timeIntervalSince1970: TimeInterval(mtime))
        }
        if (flags & SFTPFileAttributes.flagExtended) != 0 {
            let extCount = try readUInt32()
            guard extCount <= 1_024 else {
                throw SFTPError.protocolViolation("扩展属性数量超出上限")
            }
            for _ in 0..<extCount {
                _ = try readData()
                _ = try readData()
            }
        }
        return attrs
    }
}
