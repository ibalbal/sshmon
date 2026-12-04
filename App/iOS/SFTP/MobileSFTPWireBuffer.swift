import Foundation
import SSHMonCore

// MARK: - Internal SFTP v3 Binary Buffer Reader & Writer

struct WireWriter {
    var data = Data()

    mutating func writeUInt32(_ v: UInt32) {
        var big = v.bigEndian
        withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
    }

    mutating func writeUInt64(_ v: UInt64) {
        var big = v.bigEndian
        withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
    }

    mutating func writeData(_ d: Data) {
        writeUInt32(UInt32(d.count))
        data.append(d)
    }

    mutating func writeString(_ s: String) {
        writeData(Data(s.utf8))
    }

    mutating func writeAttributes(_ attrs: SFTPFileAttributes) {
        var flags: UInt32 = 0
        if attrs.size != nil { flags |= SFTPFileAttributes.flagSize }
        if attrs.permissions != nil { flags |= SFTPFileAttributes.flagPermissions }
        writeUInt32(flags)
        if let size = attrs.size { writeUInt64(size) }
        if let perms = attrs.permissions { writeUInt32(perms) }
    }
}

struct WireReader {
    let bytes: [UInt8]
    var offset = 0

    init(_ d: Data) {
        self.bytes = Array(d)
    }

    var remaining: Int { bytes.count - offset }

    mutating func readUInt32() throws -> UInt32 {
        guard remaining >= 4 else { throw SFTPError.protocolViolation("短包 < 4B") }
        let v = (UInt32(bytes[offset]) << 24)
            | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8)
            | UInt32(bytes[offset + 3])
        offset += 4
        return v
    }

    mutating func readUInt64() throws -> UInt64 {
        let hi = try UInt64(readUInt32())
        let lo = try UInt64(readUInt32())
        return (hi << 32) | lo
    }

    mutating func readData() throws -> Data {
        let len = Int(try readUInt32())
        guard len >= 0, len <= remaining else { throw SFTPError.protocolViolation("数据段越界") }
        let out = Data(bytes[offset..<(offset + len)])
        offset += len
        return out
    }

    mutating func readString() throws -> String {
        String(decoding: try readData(), as: UTF8.self)
    }

    mutating func readAttributes() throws -> SFTPFileAttributes {
        let flags = try readUInt32()
        var attrs = SFTPFileAttributes()
        if (flags & SFTPFileAttributes.flagSize) != 0 { attrs.size = try readUInt64() }
        if (flags & SFTPFileAttributes.flagUIDGID) != 0 {
            attrs.uid = try readUInt32()
            attrs.gid = try readUInt32()
        }
        if (flags & SFTPFileAttributes.flagPermissions) != 0 { attrs.permissions = try readUInt32() }
        if (flags & SFTPFileAttributes.flagAcModTime) != 0 {
            let at = try readUInt32()
            let mt = try readUInt32()
            attrs.accessTime = Date(timeIntervalSince1970: TimeInterval(at))
            attrs.modificationTime = Date(timeIntervalSince1970: TimeInterval(mt))
        }
        if (flags & SFTPFileAttributes.flagExtended) != 0 {
            let extCount = try readUInt32()
            for _ in 0..<min(extCount, 1024) {
                _ = try readData()
                _ = try readData()
            }
        }
        return attrs
    }
}
