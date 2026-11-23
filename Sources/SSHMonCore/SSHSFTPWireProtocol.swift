import Foundation

public enum SFTPError: Error, LocalizedError, Equatable, Sendable {
    case disconnected
    case protocolViolation(String)
    case remoteStatus(code: UInt32, message: String)
    case localFileError(String)
    case invalidFileName(String)
    case unsupportedPeerDirect
    case localMeshDaemonOutdated
    case peerDirectFailed(String)
    case fileTooLargeForEditor(UInt64)
    case binaryFileNotEditable
    case cancelled

    public static let statusOK: UInt32 = 0
    public static let statusEOF: UInt32 = 1
    public static let statusNoSuchFile: UInt32 = 2
    public static let statusPermissionDenied: UInt32 = 3
    public static let statusFailure: UInt32 = 4

    public var errorDescription: String? {
        switch self {
        case .disconnected:
            return "SFTP 连接已断开。"
        case .protocolViolation(let detail):
            return "SFTP 协议解析异常：\(detail)"
        case .remoteStatus(let code, let message):
            let trimmed = SSHOutputSanitizer.clean(message).trimmingCharacters(in: .whitespacesAndNewlines)
            switch code {
            case Self.statusNoSuchFile:
                return "远端路径或文件不存在。"
            case Self.statusPermissionDenied:
                return "权限不足，服务器拒绝了此文件操作。"
            default:
                return trimmed.isEmpty ? "远端文件操作失败（状态码 \(code)）。" : "远端文件操作失败：\(trimmed)"
            }
        case .localFileError(let detail):
            return "本地文件读写失败：\(detail)"
        case .invalidFileName(let reason):
            return reason
        case .unsupportedPeerDirect:
            return "当前节点暂不支持 SFTP 文件通道。"
        case .localMeshDaemonOutdated:
            return "本地组网守护进程版本较旧（缺少 SFTP 桥接接口），请重启 SSH Mon 自动升级组件后再试。"
        case .peerDirectFailed(let detail):
            return detail
        case .fileTooLargeForEditor(let limit):
            return "文件超过在线快速编辑上限（\(limit / 1024) KiB），请下载到本地编辑。"
        case .binaryFileNotEditable:
            return "该文件为二进制或非 UTF-8 文本格式，暂不支持在线文本编辑，请直接下载查看。"
        case .cancelled:
            return "传输已取消。"
        }
    }
}

public enum SFTPPath {
    private static func normalizeWindowsDriveInput(_ trimmed: String) -> String {
        let bytes = Array(trimmed.utf8)
        if bytes.count >= 2,
           ((bytes[0] >= 65 && bytes[0] <= 90) || (bytes[0] >= 97 && bytes[0] <= 122)),
           bytes[1] == 58,
           (bytes.count == 2 || bytes[2] == 47 || bytes[2] == 92) {
            return "/" + trimmed.replacingOccurrences(of: "\\", with: "/")
        }
        if bytes.count >= 3,
           bytes[0] == 47,
           ((bytes[1] >= 65 && bytes[1] <= 90) || (bytes[1] >= 97 && bytes[1] <= 122)),
           bytes[2] == 58 {
            return trimmed.replacingOccurrences(of: "\\", with: "/")
        }
        return trimmed
    }

    public static func normalize(_ raw: String) -> String {
        let trimmed = normalizeWindowsDriveInput(raw.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !trimmed.isEmpty else { return "/" }
        guard trimmed.hasPrefix("/") else { return trimmed }
        var parts: [String] = []
        for component in trimmed.split(separator: "/", omittingEmptySubsequences: true) {
            if component == "." { continue }
            if component == ".." {
                if !parts.isEmpty { parts.removeLast() }
            } else {
                parts.append(String(component))
            }
        }
        return parts.isEmpty ? "/" : "/" + parts.joined(separator: "/")
    }

    public static func join(_ directory: String, _ name: String) -> String {
        let base = normalize(directory)
        let cleanName = name.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !cleanName.isEmpty else { return base }
        return base == "/" ? "/\(cleanName)" : "\(base)/\(cleanName)"
    }

    public static func parent(of path: String) -> String {
        let norm = normalize(path)
        guard norm != "/", norm.hasPrefix("/") else { return "/" }
        guard let slash = norm.lastIndex(of: "/"), slash != norm.startIndex else { return "/" }
        return String(norm[..<slash])
    }

    public static func breadcrumbs(for path: String) -> [(title: String, path: String)] {
        let norm = normalize(path)
        var crumbs: [(title: String, path: String)] = [("/", "/")]
        guard norm != "/" else { return crumbs }
        var running = ""
        for part in norm.split(separator: "/", omittingEmptySubsequences: true) {
            let segment = String(part)
            running += "/\(segment)"
            crumbs.append((segment, running))
        }
        return crumbs
    }

    public static func validateSingleName(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw SFTPError.invalidFileName("请输入文件或文件夹名称。")
        }
        guard trimmed != "." && trimmed != ".." else {
            throw SFTPError.invalidFileName("名称不能为「.」或「..」。")
        }
        guard !trimmed.contains("/"), !trimmed.contains("\0") else {
            throw SFTPError.invalidFileName("名称不能包含斜杠「/」或空字符。")
        }
        guard trimmed.utf8.count <= 255 else {
            throw SFTPError.invalidFileName("名称长度不能超过 255 字节。")
        }
        return trimmed
    }
}

public struct SFTPFileAttributes: Equatable, Sendable {
    public static let flagSize: UInt32 = 0x0000_0001
    public static let flagUIDGID: UInt32 = 0x0000_0002
    public static let flagPermissions: UInt32 = 0x0000_0004
    public static let flagAcModTime: UInt32 = 0x0000_0008
    public static let flagExtended: UInt32 = 0x8000_0000

    public var size: UInt64?
    public var uid: UInt32?
    public var gid: UInt32?
    public var permissions: UInt32?
    public var accessTime: Date?
    public var modificationTime: Date?

    public init(
        size: UInt64? = nil,
        uid: UInt32? = nil,
        gid: UInt32? = nil,
        permissions: UInt32? = nil,
        accessTime: Date? = nil,
        modificationTime: Date? = nil
    ) {
        self.size = size
        self.uid = uid
        self.gid = gid
        self.permissions = permissions
        self.accessTime = accessTime
        self.modificationTime = modificationTime
    }

    public var isDirectory: Bool {
        guard let permissions else { return false }
        return (permissions & 0o170000) == 0o040000
    }

    public var isSymlink: Bool {
        guard let permissions else { return false }
        return (permissions & 0o170000) == 0o120000
    }

    public var isRegularFile: Bool {
        guard let permissions else { return false }
        return (permissions & 0o170000) == 0o100000
    }
}

public struct SFTPDirectoryEntry: Identifiable, Equatable, Sendable {
    public enum Kind: String, Codable, Equatable, Sendable {
        case directory
        case regularFile
        case symlink
        case other
    }

    public var id: String { path }
    public let name: String
    public let path: String
    public let kind: Kind
    public let targetIsDirectory: Bool
    public let size: UInt64?
    public let permissions: UInt32?
    public let modifiedAt: Date?

    public init(
        name: String,
        path: String,
        kind: Kind,
        targetIsDirectory: Bool = false,
        size: UInt64? = nil,
        permissions: UInt32? = nil,
        modifiedAt: Date? = nil
    ) {
        self.name = name
        self.path = path
        self.kind = kind
        self.targetIsDirectory = targetIsDirectory
        self.size = size
        self.permissions = permissions
        self.modifiedAt = modifiedAt
    }

    public var isHidden: Bool { name.hasPrefix(".") }
    public var navigatesAsDirectory: Bool { kind == .directory || targetIsDirectory }

    public var permissionText: String {
        guard let mode = permissions else {
            return kind == .directory ? "drwxr-xr-x" : "-rw-r--r--"
        }
        let typeChar: Character
        switch mode & 0o170000 {
        case 0o040000: typeChar = "d"
        case 0o120000: typeChar = "l"
        default: typeChar = "-"
        }
        var chars: [Character] = [typeChar]
        let rwx: [(UInt32, Character)] = [
            (0o400, "r"), (0o200, "w"), (0o100, "x"),
            (0o040, "r"), (0o020, "w"), (0o010, "x"),
            (0o004, "r"), (0o002, "w"), (0o001, "x")
        ]
        for (bit, ch) in rwx {
            chars.append((mode & bit) != 0 ? ch : "-")
        }
        return String(chars)
    }

    public var octalPermissions: String {
        let low = (permissions ?? (kind == .directory ? 0o755 : 0o644)) & 0o7777
        if low > 0o777 {
            return String(format: "%04o", low)
        }
        return String(format: "%03o", low)
    }

    public static func parseOctalPermissions(_ raw: String) -> UInt32? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (3...4).contains(trimmed.count),
              trimmed.unicodeScalars.allSatisfy({ $0.value >= 0x30 && $0.value <= 0x37 }),
              let value = UInt32(trimmed, radix: 8),
              value <= 0o7777 else {
            return nil
        }
        return value
    }

    public static func uniqueNonConflictingName(_ originalName: String, existingNames: Set<String>) -> String {
        guard existingNames.contains(originalName) else { return originalName }
        let ns = originalName as NSString
        let ext = ns.pathExtension
        let stem: String
        let suffixDot: String
        if !ext.isEmpty && originalName != ".\(ext)" {
            stem = ns.deletingPathExtension
            suffixDot = ".\(ext)"
        } else {
            stem = originalName
            suffixDot = ""
        }
        for index in 2...999 {
            let candidate = "\(stem)-\(index)\(suffixDot)"
            if !existingNames.contains(candidate) {
                return candidate
            }
        }
        return "\(stem)-\(UUID().uuidString.prefix(6))\(suffixDot)"
    }
}

// MARK: - SFTP v3 Binary Wire Codec

enum SFTPPacketType: UInt8, Sendable {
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
}

struct SFTPBufferWriter {
    private(set) var data = Data()

    mutating func writeUInt8(_ value: UInt8) {
        data.append(value)
    }

    mutating func writeUInt32(_ value: UInt32) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
    }

    mutating func writeUInt64(_ value: UInt64) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
    }

    mutating func writeData(_ bytes: Data) {
        writeUInt32(UInt32(bytes.count))
        data.append(bytes)
    }

    mutating func writeString(_ text: String) {
        writeData(Data(text.utf8))
    }

    mutating func writeAttributes(_ attrs: SFTPFileAttributes) {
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

    func framedPacket(type: SFTPPacketType) -> Data {
        var out = Data(capacity: 5 + data.count)
        var lenBig = UInt32(1 + data.count).bigEndian
        withUnsafeBytes(of: &lenBig) { out.append(contentsOf: $0) }
        out.append(type.rawValue)
        out.append(data)
        return out
    }
}

struct SFTPBufferReader {
    private let bytes: [UInt8]
    private(set) var offset = 0

    init(_ data: Data) {
        self.bytes = Array(data)
    }

    var remaining: Int { bytes.count - offset }

    mutating func readUInt8() throws -> UInt8 {
        guard remaining >= 1 else { throw SFTPError.protocolViolation("数据包长度不足 1 字节") }
        let v = bytes[offset]
        offset += 1
        return v
    }

    mutating func readUInt32() throws -> UInt32 {
        guard remaining >= 4 else { throw SFTPError.protocolViolation("数据包长度不足 4 字节") }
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
        guard len >= 0, len <= remaining else {
            throw SFTPError.protocolViolation("字符串或数据段长度越界")
        }
        let slice = Data(bytes[offset..<(offset + len)])
        offset += len
        return slice
    }

    mutating func readString() throws -> String {
        let raw = try readData()
        return String(decoding: raw, as: UTF8.self)
    }

    mutating func readAttributes() throws -> SFTPFileAttributes {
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
