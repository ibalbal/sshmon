import Foundation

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
