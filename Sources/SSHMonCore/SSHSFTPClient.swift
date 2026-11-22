import Foundation
import Darwin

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

/// Pure-Swift SFTP v3 binary client operating over standard input/output pipes
/// (such as `/usr/bin/ssh ... -s sftp` or `/usr/libexec/sftp-server`).
public final class SSHSFTPClient: @unchecked Sendable {
    public static let maxPacketLength: UInt32 = 4 * 1_024 * 1_024
    public static let transferChunkSize: Int = 65_536
    public static let readChunkSize: Int = 32_768
    public static let maxPipelineDepth: Int = 8
    public static let maxEditableTextBytes: UInt64 = 512 * 1_024

    private static let openRead: UInt32 = 0x0000_0001
    private static let openWrite: UInt32 = 0x0000_0002
    private static let openCreate: UInt32 = 0x0000_0008
    private static let openTruncate: UInt32 = 0x0000_0010

    private let writeHandle: FileHandle
    private let readHandle: FileHandle
    private let errorHandle: FileHandle?
    private let process: Process?
    private let ownedConnection: SSHInteractiveConnection?

    private let lock = NSLock()
    private let writeLock = NSLock()
    private var nextRequestID: UInt32 = 1
    private var closed = false
    private var handshakeCompleted = false
    private var supportsPosixRename = false
    private var handshakeWaiter: CheckedContinuation<(UInt8, Data), Error>?
    private var pendingRequests: [UInt32: CheckedContinuation<(UInt8, Data), Error>] = [:]

    public init(
        writeHandle: FileHandle,
        readHandle: FileHandle,
        errorHandle: FileHandle? = nil,
        process: Process? = nil,
        ownedConnection: SSHInteractiveConnection? = nil
    ) {
        self.writeHandle = writeHandle
        self.readHandle = readHandle
        self.errorHandle = errorHandle
        self.process = process
        self.ownedConnection = ownedConnection
        _ = fcntl(writeHandle.fileDescriptor, F_SETNOSIGPIPE, 1)
        startReaderLoop()
    }

    public static func connect(
        configuration: SSHConnectionConfiguration,
        helperURL: URL,
        credentialStore: any CredentialsStoring = CredentialsStore(),
        interaction: @escaping SSHInteraction
    ) async throws -> (client: SSHSFTPClient, credentialWarning: Bool) {
        let transport = try SSHInteractiveConnection(
            configuration: configuration,
            helperURL: helperURL,
            credentialStore: credentialStore,
            needsLocaleNegotiation: false,
            interaction: interaction
        )
        do {
            let launch = try await transport.connect()
            let (proc, input, output, err) = try transport.makeSFTPSubsystemProcess()
            do {
                try proc.run()
            } catch {
                try? input.fileHandleForReading.close(); try? input.fileHandleForWriting.close()
                try? output.fileHandleForReading.close(); try? output.fileHandleForWriting.close()
                try? err.fileHandleForReading.close(); try? err.fileHandleForWriting.close()
                throw SSHError.localPreparationFailed(error.localizedDescription)
            }
            try? input.fileHandleForReading.close()
            try? output.fileHandleForWriting.close()
            try? err.fileHandleForWriting.close()
            // Drain stderr asynchronously so stderr pipe never fills up.
            let errRead = err.fileHandleForReading
            DispatchQueue.global(qos: .utility).async {
                defer { try? errRead.close() }
                while SSHStreamPipe.readChunk(from: errRead, maxBytes: 4_096) != nil {}
            }
            let client = SSHSFTPClient(
                writeHandle: input.fileHandleForWriting,
                readHandle: output.fileHandleForReading,
                errorHandle: nil,
                process: proc,
                ownedConnection: transport
            )
            try await client.performHandshake()
            return (client, launch.credentialWarning)
        } catch {
            transport.cancel()
            throw error
        }
    }

    /// Attaches a fresh SFTP subsystem stream onto an already-authenticated terminal
    /// ControlMaster without taking ownership of its lifecycle (avoiding duplicate 2FA prompts).
    public static func connectReusing(existingConnection: SSHInteractiveConnection) async throws -> SSHSFTPClient {
        guard await existingConnection.checkAlive() else {
            throw SSHError.connectionFailed
        }
        let (proc, input, output, err) = try existingConnection.makeSFTPSubsystemProcess()
        do {
            try proc.run()
        } catch {
            try? input.fileHandleForReading.close(); try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close(); try? output.fileHandleForWriting.close()
            try? err.fileHandleForReading.close(); try? err.fileHandleForWriting.close()
            throw SSHError.localPreparationFailed(error.localizedDescription)
        }
        try? input.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
        try? err.fileHandleForWriting.close()
        let errRead = err.fileHandleForReading
        DispatchQueue.global(qos: .utility).async {
            defer { try? errRead.close() }
            while SSHStreamPipe.readChunk(from: errRead, maxBytes: 4_096) != nil {}
        }
        let client = SSHSFTPClient(
            writeHandle: input.fileHandleForWriting,
            readHandle: output.fileHandleForReading,
            errorHandle: nil,
            process: proc,
            ownedConnection: nil
        )
        do {
            try await client.performHandshake()
            return client
        } catch {
            client.close()
            throw error
        }
    }

    public static func connectPeerDirect(
        peerNodeID: String,
        netdURL: URL,
        controlSocket: String
    ) async throws -> SSHSFTPClient {
        guard MeshNodeIDValidator.isValid(peerNodeID) else {
            throw SSHError.invalidConfiguration("组网节点标识格式无效。")
        }
        guard !controlSocket.isEmpty,
              !controlSocket.contains(where: { $0 == "\0" || $0 == "\n" || $0 == "\r" }) else {
            throw SSHError.invalidConfiguration("本地组网控制套接字路径无效。")
        }
        guard FileManager.default.isExecutableFile(atPath: netdURL.path) else {
            throw SSHError.localPreparationFailed("找不到组网辅助组件 sshmon-netd。")
        }

        let proc = Process()
        proc.executableURL = netdURL
        proc.arguments = [
            "attach-sftp",
            "--control-socket", controlSocket,
            "--peer", peerNodeID
        ]
        var env = ProcessInfo.processInfo.environment
        env["LC_ALL"] = "C"
        env["SSH_ASKPASS_REQUIRE"] = "never"
        env.removeValue(forKey: "SSH_ASKPASS")
        env.removeValue(forKey: "SSHMON_ASKPASS_TOKEN")
        env.removeValue(forKey: "SSHMON_ASKPASS_SOCKET")
        proc.environment = env

        let input = Pipe()
        let output = Pipe()
        let err = Pipe()
        proc.standardInput = input
        proc.standardOutput = output
        proc.standardError = err

        do {
            try proc.run()
        } catch {
            try? input.fileHandleForReading.close(); try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close(); try? output.fileHandleForWriting.close()
            try? err.fileHandleForReading.close(); try? err.fileHandleForWriting.close()
            throw SSHError.localPreparationFailed(error.localizedDescription)
        }
        try? input.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
        try? err.fileHandleForWriting.close()

        let stderrCollector = PeerSFTPStderrCollector()
        let errRead = err.fileHandleForReading
        DispatchQueue.global(qos: .utility).async {
            defer {
                try? errRead.close()
                stderrCollector.markFinished()
            }
            while let chunk = SSHStreamPipe.readChunk(from: errRead, maxBytes: 4_096) {
                stderrCollector.append(chunk)
            }
        }

        let client = SSHSFTPClient(
            writeHandle: input.fileHandleForWriting,
            readHandle: output.fileHandleForReading,
            errorHandle: nil,
            process: proc,
            ownedConnection: nil
        )

        do {
            try await client.performHandshake()
            return client
        } catch {
            if error is CancellationError {
                client.close()
                throw SFTPError.cancelled
            }
            for _ in 0..<8 {
                if stderrCollector.isFinished { break }
                try? await Task.sleep(for: .milliseconds(20))
            }
            let capturedStderr = stderrCollector.string
            client.close()
            throw Self.classifyPeerDirectFailure(stderr: capturedStderr, fallback: error)
        }
    }

    public static func classifyPeerDirectFailure(stderr: String, fallback: Error) -> SFTPError {
        let cleaned = SSHOutputSanitizer.clean(stderr)
            .replacingOccurrences(of: "sshmon-netd attach-sftp:", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = cleaned.lowercased()
        if lower.contains("http 404") || lower.contains("404 page not found") {
            return .localMeshDaemonOutdated
        }
        if lower.contains("unsupported stream kind") || lower.contains("unknown stream kind") || lower.contains("unknown subcommand") {
            return .peerDirectFailed("对端或本机组件版本较旧，升级 SSH Mon 后即可使用直连 SFTP。")
        }
        if lower.contains("self-policy") || lower.contains("host pty") {
            return .peerDirectFailed("对端未开启本机终端 / SFTP 访问权限（请在组网设置或分享权限中开启终端访问）。")
        }
        if lower.contains("grantticket") || lower.contains("unauthorized") || lower.contains("revoked") {
            return .peerDirectFailed("组网访问授权无效或已被撤销，无法建立直连 SFTP。")
        }
        if lower.contains("maxsessions") || lower.contains("session limit") || lower.contains("max sessions") {
            return .peerDirectFailed("已达到该分享授权的最大并发会话数上限。")
        }
        if lower.contains("control socket") {
            return .peerDirectFailed("本地组网守护进程（sshmon-netd）尚未就绪。")
        }
        if !cleaned.isEmpty {
            return .peerDirectFailed("直连 SFTP 连接失败：\(cleaned)")
        }
        if let sftpErr = fallback as? SFTPError {
            return sftpErr
        }
        return .peerDirectFailed(SSHOutputSanitizer.clean(fallback.localizedDescription))
    }

    public var isConnected: Bool {
        lock.lock()
        let active = !closed && handshakeCompleted
        lock.unlock()
        if let process, !process.isRunning { return false }
        return active
    }

    public func performHandshake() async throws {
        var initWriter = SFTPBufferWriter()
        initWriter.writeUInt32(3)
        let packet = initWriter.framedPacket(type: .initialize)

        let (respType, payload): (UInt8, Data) = try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if closed {
                lock.unlock()
                continuation.resume(throwing: SFTPError.disconnected)
                return
            }
            handshakeWaiter = continuation
            lock.unlock()
            do {
                try writeRaw(packet)
            } catch {
                lock.lock()
                let waiter = handshakeWaiter
                handshakeWaiter = nil
                lock.unlock()
                waiter?.resume(throwing: error)
            }
        }

        guard respType == SFTPPacketType.version.rawValue else {
            throw SFTPError.protocolViolation("握手响应类型无效 (\(respType))")
        }
        var reader = SFTPBufferReader(payload)
        let serverVersion = try reader.readUInt32()
        guard serverVersion >= 3 else {
            throw SFTPError.protocolViolation("不支持的远端 SFTP 协议版本 (v\(serverVersion))")
        }
        var posixRename = false
        while reader.remaining > 0 {
            guard let extName = try? reader.readString(), let extData = try? reader.readString() else { break }
            if extName == "posix-rename@openssh.com" && extData == "1" {
                posixRename = true
            }
        }
        lock.withLock {
            handshakeCompleted = true
            supportsPosixRename = posixRename
        }
    }

    public func realPath(_ path: String) async throws -> String {
        let reqID = allocateRequestID()
        var writer = SFTPBufferWriter()
        writer.writeUInt32(reqID)
        writer.writeString(path)
        let (type, payload) = try await sendRequest(id: reqID, data: writer.framedPacket(type: .realpath))
        if type == SFTPPacketType.status.rawValue {
            throw try decodeStatusError(payload)
        }
        guard type == SFTPPacketType.name.rawValue else {
            throw SFTPError.protocolViolation("REALPATH 返回意外包类型 (\(type))")
        }
        var reader = SFTPBufferReader(payload)
        _ = try reader.readUInt32() // id
        let count = try reader.readUInt32()
        guard count >= 1 else { throw SFTPError.protocolViolation("REALPATH 未返回路径") }
        let resolved = try reader.readString()
        return SFTPPath.normalize(resolved)
    }

    public func stat(_ path: String, followSymlinks: Bool = true) async throws -> SFTPFileAttributes {
        let reqID = allocateRequestID()
        var writer = SFTPBufferWriter()
        writer.writeUInt32(reqID)
        writer.writeString(path)
        let ptype: SFTPPacketType = followSymlinks ? .stat : .lstat
        let (type, payload) = try await sendRequest(id: reqID, data: writer.framedPacket(type: ptype))
        if type == SFTPPacketType.status.rawValue {
            throw try decodeStatusError(payload)
        }
        guard type == SFTPPacketType.attrs.rawValue else {
            throw SFTPError.protocolViolation("STAT 返回意外包类型 (\(type))")
        }
        var reader = SFTPBufferReader(payload)
        _ = try reader.readUInt32() // id
        return try reader.readAttributes()
    }

    public func listDirectory(_ directoryPath: String) async throws -> [SFTPDirectoryEntry] {
        let normalizedDir = SFTPPath.normalize(directoryPath)
        let dirHandle = try await openDirectory(normalizedDir)
        var rawEntries: [(name: String, attrs: SFTPFileAttributes)] = []
        do {
            while true {
                try Task.checkCancellation()
                let batch = try await readDirectoryBatch(handle: dirHandle)
                if batch.isEmpty { break }
                rawEntries.append(contentsOf: batch)
                if rawEntries.count > 20_000 { break }
            }
            try? await closeHandle(dirHandle)
        } catch {
            try? await closeHandle(dirHandle)
            throw error
        }

        // Resolve symlink targets concurrently in bounded batches (up to 12 in flight)
        // so directories like /usr/bin with hundreds of symlinks load in milliseconds.
        let filteredRaw = rawEntries.filter { $0.name != "." && $0.name != ".." && !$0.name.isEmpty }
        var symlinkResolutions: [Int: (isDir: Bool, size: UInt64?)] = [:]
        let symlinkIndices = filteredRaw.enumerated().compactMap { index, item in
            item.attrs.isSymlink ? index : nil
        }

        if !symlinkIndices.isEmpty {
            let batchSize = 12
            var cursor = 0
            while cursor < symlinkIndices.count {
                try Task.checkCancellation()
                let end = min(cursor + batchSize, symlinkIndices.count)
                let slice = symlinkIndices[cursor..<end]
                await withTaskGroup(of: (Int, Bool, UInt64?)?.self) { group in
                    for idx in slice {
                        let fullPath = SFTPPath.join(normalizedDir, filteredRaw[idx].name)
                        group.addTask { [self] in
                            guard let targetAttrs = try? await self.stat(fullPath, followSymlinks: true) else {
                                return nil
                            }
                            return (idx, targetAttrs.isDirectory, targetAttrs.isDirectory ? nil : targetAttrs.size)
                        }
                    }
                    for await resolved in group {
                        if let (idx, isDir, sz) = resolved {
                            symlinkResolutions[idx] = (isDir, sz)
                        }
                    }
                }
                cursor = end
            }
        }

        var entries: [SFTPDirectoryEntry] = []
        entries.reserveCapacity(filteredRaw.count)
        for (index, item) in filteredRaw.enumerated() {
            let (name, attrs) = item
            let fullPath = SFTPPath.join(normalizedDir, name)
            let kind: SFTPDirectoryEntry.Kind
            if attrs.isDirectory {
                kind = .directory
            } else if attrs.isSymlink {
                kind = .symlink
            } else if attrs.isRegularFile || attrs.permissions == nil {
                kind = .regularFile
            } else {
                kind = .other
            }
            let targetIsDir = symlinkResolutions[index]?.isDir ?? false
            let resolvedSize = symlinkResolutions[index]?.size ?? attrs.size
            entries.append(SFTPDirectoryEntry(
                name: name,
                path: fullPath,
                kind: kind,
                targetIsDirectory: targetIsDir,
                size: resolvedSize,
                permissions: attrs.permissions,
                modifiedAt: attrs.modificationTime
            ))
        }
        return entries
    }

    public func makeDirectory(_ path: String, permissions: UInt32 = 0o755) async throws {
        let reqID = allocateRequestID()
        var writer = SFTPBufferWriter()
        writer.writeUInt32(reqID)
        writer.writeString(path)
        writer.writeAttributes(SFTPFileAttributes(permissions: permissions))
        let (type, payload) = try await sendRequest(id: reqID, data: writer.framedPacket(type: .mkdir))
        try verifyOKStatus(type: type, payload: payload)
    }

    public func rename(from oldPath: String, to newPath: String, overwrite: Bool = false) async throws {
        let canPosix = lock.withLock { supportsPosixRename }
        let reqID = allocateRequestID()
        var writer = SFTPBufferWriter()
        writer.writeUInt32(reqID)
        if overwrite && canPosix {
            writer.writeString("posix-rename@openssh.com")
            writer.writeString(oldPath)
            writer.writeString(newPath)
            let (type, payload) = try await sendRequest(id: reqID, data: writer.framedPacket(type: .extended))
            try verifyOKStatus(type: type, payload: payload)
        } else {
            writer.writeString(oldPath)
            writer.writeString(newPath)
            let (type, payload) = try await sendRequest(id: reqID, data: writer.framedPacket(type: .rename))
            try verifyOKStatus(type: type, payload: payload)
        }
    }

    public func removeFile(_ path: String) async throws {
        let reqID = allocateRequestID()
        var writer = SFTPBufferWriter()
        writer.writeUInt32(reqID)
        writer.writeString(path)
        let (type, payload) = try await sendRequest(id: reqID, data: writer.framedPacket(type: .remove))
        try verifyOKStatus(type: type, payload: payload)
    }

    public func removeDirectoryRecursive(_ path: String, maxDepth: Int = 32) async throws {
        guard maxDepth >= 0 else {
            throw SFTPError.remoteStatus(code: SFTPError.statusFailure, message: "目录层级过深，已中止递归删除。")
        }
        try Task.checkCancellation()
        let children = try await listDirectory(path)
        for child in children {
            try Task.checkCancellation()
            // Never follow symlinks when deleting recursively!
            if child.kind == .directory {
                try await removeDirectoryRecursive(child.path, maxDepth: maxDepth - 1)
            } else {
                try await removeFile(child.path)
            }
        }
        let reqID = allocateRequestID()
        var writer = SFTPBufferWriter()
        writer.writeUInt32(reqID)
        writer.writeString(path)
        let (type, payload) = try await sendRequest(id: reqID, data: writer.framedPacket(type: .rmdir))
        try verifyOKStatus(type: type, payload: payload)
    }

    public func setPermissions(_ path: String, permissions: UInt32) async throws {
        let reqID = allocateRequestID()
        var writer = SFTPBufferWriter()
        writer.writeUInt32(reqID)
        writer.writeString(path)
        writer.writeAttributes(SFTPFileAttributes(permissions: permissions & 0o7777))
        let (type, payload) = try await sendRequest(id: reqID, data: writer.framedPacket(type: .setstat))
        try verifyOKStatus(type: type, payload: payload)
    }

    public func readTextFile(
        _ remotePath: String,
        maxBytes: UInt64 = maxEditableTextBytes
    ) async throws -> (text: String, permissions: UInt32?) {
        try Task.checkCancellation()
        let attrs = try await stat(remotePath, followSymlinks: true)
        if let size = attrs.size, size > maxBytes {
            throw SFTPError.fileTooLargeForEditor(maxBytes)
        }
        let handle = try await openFile(remotePath, pflags: Self.openRead, attrs: SFTPFileAttributes())
        var collected = Data()
        if let size = attrs.size, size > 0 {
            collected.reserveCapacity(Int(min(size, maxBytes)))
        }
        do {
            var offset: UInt64 = 0
            while true {
                try Task.checkCancellation()
                let chunk = try await readChunk(handle: handle, offset: offset, length: UInt32(Self.readChunkSize))
                if chunk.isEmpty { break }
                if UInt64(collected.count + chunk.count) > maxBytes {
                    throw SFTPError.fileTooLargeForEditor(maxBytes)
                }
                if chunk.contains(0) {
                    throw SFTPError.binaryFileNotEditable
                }
                collected.append(chunk)
                offset += UInt64(chunk.count)
            }
            try await closeHandle(handle)
        } catch {
            try? await closeHandle(handle)
            throw error
        }
        guard let decoded = String(data: collected, encoding: .utf8) else {
            throw SFTPError.binaryFileNotEditable
        }
        return (decoded, attrs.permissions)
    }

    public func writeTextFile(
        _ text: String,
        to remotePath: String,
        permissions: UInt32? = nil
    ) async throws {
        try Task.checkCancellation()
        let payload = Data(text.utf8)
        let resolvedPerms = ((permissions ?? 0o644) & 0o7777)
        let canPosix = lock.withLock { supportsPosixRename }

        if canPosix {
            let parent = SFTPPath.parent(of: remotePath)
            let baseName = (remotePath as NSString).lastPathComponent
            let tempRemote = SFTPPath.join(parent, ".\(baseName).sshmon-tmp-\(UUID().uuidString.prefix(8))")
            do {
                try await writeInMemoryBuffer(payload, to: tempRemote, permissions: resolvedPerms)
                try await rename(from: tempRemote, to: remotePath, overwrite: true)
                return
            } catch {
                try? await removeFile(tempRemote)
                if error is CancellationError { throw SFTPError.cancelled }
                if case SFTPError.cancelled = error { throw error }
                // Fall back to direct in-place write (e.g. bind-mounted file or restricted parent directory)
            }
        }
        try await writeInMemoryBuffer(payload, to: remotePath, permissions: resolvedPerms)
    }

    private func writeInMemoryBuffer(_ payload: Data, to remotePath: String, permissions: UInt32) async throws {
        let handle = try await openFile(
            remotePath,
            pflags: Self.openWrite | Self.openCreate | Self.openTruncate,
            attrs: SFTPFileAttributes(permissions: permissions)
        )
        do {
            var offset = 0
            while offset < payload.count {
                try Task.checkCancellation()
                let end = min(offset + Self.transferChunkSize, payload.count)
                let slice = Data(payload[offset..<end])
                try await writeChunk(handle: handle, offset: UInt64(offset), data: slice)
                offset = end
            }
            try await closeHandle(handle)
        } catch {
            try? await closeHandle(handle)
            throw error
        }
    }

    public func uploadFile(
        localURL: URL,
        remotePath: String,
        progress: (@Sendable (UInt64, UInt64) -> Void)? = nil
    ) async throws {
        try Task.checkCancellation()
        let localAttrs: [FileAttributeKey: Any]
        let readFile: FileHandle
        do {
            localAttrs = try FileManager.default.attributesOfItem(atPath: localURL.path)
            readFile = try FileHandle(forReadingFrom: localURL)
        } catch {
            throw SFTPError.localFileError(error.localizedDescription)
        }
        defer { try? readFile.close() }

        let totalBytes = (localAttrs[.size] as? NSNumber)?.uint64Value ?? 0
        let posixPerms = ((localAttrs[.posixPermissions] as? NSNumber)?.uint32Value ?? 0o644) & 0o777
        let handle = try await openFile(
            remotePath,
            pflags: Self.openWrite | Self.openCreate | Self.openTruncate,
            attrs: SFTPFileAttributes(permissions: posixPerms)
        )

        var offset: UInt64 = 0
        var inFlight: [Task<Void, Error>] = []
        progress?(0, totalBytes)

        do {
            while true {
                if Task.isCancelled { throw SFTPError.cancelled }
                let chunkData = try readLocalChunk(from: readFile, length: Self.transferChunkSize)
                if chunkData.isEmpty { break }
                let writeOffset = offset
                let chunkLen = UInt64(chunkData.count)
                offset += chunkLen

                let writeTask = Task {
                    try await self.writeChunk(handle: handle, offset: writeOffset, data: chunkData)
                }
                inFlight.append(writeTask)

                if inFlight.count >= Self.maxPipelineDepth {
                    let oldest = inFlight.removeFirst()
                    try await oldest.value
                    progress?(min(offset, totalBytes > 0 ? max(offset, totalBytes) : offset), max(offset, totalBytes))
                }
            }
            for task in inFlight {
                try await task.value
            }
            progress?(offset, max(offset, totalBytes))
            try await closeHandle(handle)
        } catch {
            for task in inFlight { task.cancel() }
            try? await closeHandle(handle)
            if error is CancellationError {
                throw SFTPError.cancelled
            }
            throw error
        }
    }

    public func uploadItem(
        localURL: URL,
        remoteParentDirectory: String,
        overrideName: String? = nil,
        progress: (@Sendable (UInt64, UInt64) -> Void)? = nil
    ) async throws {
        let totalBytes = Self.computeLocalTotalSize(at: localURL)
        let counter = TransferByteAccumulator(total: totalBytes, callback: progress)
        try await uploadItemRecursive(
            localURL: localURL,
            remoteParentDirectory: remoteParentDirectory,
            overrideName: overrideName,
            accumulator: counter,
            depth: 0
        )
    }

    private func uploadItemRecursive(
        localURL: URL,
        remoteParentDirectory: String,
        overrideName: String? = nil,
        accumulator: TransferByteAccumulator,
        depth: Int
    ) async throws {
        guard depth <= 32 else {
            throw SFTPError.localFileError("本地文件夹层级过深。")
        }
        if Task.isCancelled { throw SFTPError.cancelled }
        let rawName = (depth == 0 ? overrideName : nil) ?? localURL.lastPathComponent
        let name = try SFTPPath.validateSingleName(rawName)
        let remoteTarget = SFTPPath.join(remoteParentDirectory, name)
        let values = try localURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        if values.isSymbolicLink == true {
            return
        }
        if values.isDirectory == true {
            if (try? await stat(remoteTarget, followSymlinks: true)) == nil {
                try await makeDirectory(remoteTarget, permissions: 0o755)
            }
            let children = try FileManager.default.contentsOfDirectory(
                at: localURL,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey],
                options: []
            )
            for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                try await uploadItemRecursive(
                    localURL: child,
                    remoteParentDirectory: remoteTarget,
                    accumulator: accumulator,
                    depth: depth + 1
                )
            }
        } else {
            let reporter = accumulator.makeFileProgressHandler()
            try await uploadFile(localURL: localURL, remotePath: remoteTarget) { current, _ in
                reporter(current)
            }
        }
    }

    public func downloadFile(
        remotePath: String,
        expectedSize: UInt64? = nil,
        localURL: URL,
        progress: (@Sendable (UInt64, UInt64?) -> Void)? = nil
    ) async throws {
        if Task.isCancelled { throw SFTPError.cancelled }
        let resolvedTotal: UInt64?
        if let expectedSize {
            resolvedTotal = expectedSize
        } else {
            resolvedTotal = (try? await stat(remotePath, followSymlinks: true))?.size
        }

        let handle = try await openFile(remotePath, pflags: Self.openRead, attrs: SFTPFileAttributes())
        let parentDir = localURL.deletingLastPathComponent()
        let tempURL = parentDir.appendingPathComponent(".\(localURL.lastPathComponent).sshmon-part-\(UUID().uuidString.prefix(8))")
        do {
            try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: tempURL.path, contents: nil, attributes: [.posixPermissions: 0o644])
        } catch {
            try? await closeHandle(handle)
            throw SFTPError.localFileError(error.localizedDescription)
        }

        let localWrite: FileHandle
        do {
            localWrite = try FileHandle(forWritingTo: tempURL)
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            try? await closeHandle(handle)
            throw SFTPError.localFileError(error.localizedDescription)
        }

        var offset: UInt64 = 0
        progress?(0, resolvedTotal)

        do {
            if let expectedTotal = resolvedTotal, expectedTotal > UInt64(Self.readChunkSize) {
                // High-throughput sliding-window pipelined reads (up to 8 in-flight chunks = 256 KiB window).
                var requestedOffset: UInt64 = 0
                var inFlight: [Task<Data, Error>] = []

                func enqueueNextIfAvailable() {
                    guard requestedOffset < expectedTotal else { return }
                    let remaining = expectedTotal - requestedOffset
                    let reqLen = UInt32(min(UInt64(Self.readChunkSize), remaining))
                    let slotOffset = requestedOffset
                    requestedOffset += UInt64(reqLen)
                    let readTask = Task {
                        try await self.readExactOrEOF(handle: handle, offset: slotOffset, length: reqLen)
                    }
                    inFlight.append(readTask)
                }

                while inFlight.count < Self.maxPipelineDepth && requestedOffset < expectedTotal {
                    enqueueNextIfAvailable()
                }

                do {
                    while !inFlight.isEmpty {
                        if Task.isCancelled { throw SFTPError.cancelled }
                        let oldest = inFlight.removeFirst()
                        let chunk = try await oldest.value
                        if !chunk.isEmpty {
                            do {
                                try localWrite.write(contentsOf: chunk)
                            } catch {
                                throw SFTPError.localFileError(error.localizedDescription)
                            }
                            offset += UInt64(chunk.count)
                            progress?(offset, expectedTotal)
                        }
                        if chunk.count < Self.readChunkSize && offset < expectedTotal {
                            // File truncated concurrently on server; cancel speculative reads and finish tail sequentially.
                            for task in inFlight { task.cancel() }
                            inFlight.removeAll()
                            break
                        }
                        enqueueNextIfAvailable()
                    }
                    // Drain any extra bytes if the file grew on the server during download.
                    while true {
                        if Task.isCancelled { throw SFTPError.cancelled }
                        let tail = try await readChunk(handle: handle, offset: offset, length: UInt32(Self.readChunkSize))
                        if tail.isEmpty { break }
                        do {
                            try localWrite.write(contentsOf: tail)
                        } catch {
                            throw SFTPError.localFileError(error.localizedDescription)
                        }
                        offset += UInt64(tail.count)
                        progress?(offset, max(offset, expectedTotal))
                    }
                } catch {
                    for task in inFlight { task.cancel() }
                    throw error
                }
            } else {
                while true {
                    if Task.isCancelled { throw SFTPError.cancelled }
                    let chunk = try await readChunk(handle: handle, offset: offset, length: UInt32(Self.readChunkSize))
                    if chunk.isEmpty { break }
                    do {
                        try localWrite.write(contentsOf: chunk)
                    } catch {
                        throw SFTPError.localFileError(error.localizedDescription)
                    }
                    offset += UInt64(chunk.count)
                    progress?(offset, resolvedTotal)
                }
            }
            try? localWrite.close()
            try await closeHandle(handle)
            if FileManager.default.fileExists(atPath: localURL.path) {
                _ = try FileManager.default.replaceItemAt(localURL, withItemAt: tempURL)
            } else {
                try FileManager.default.moveItem(at: tempURL, to: localURL)
            }
        } catch {
            try? localWrite.close()
            try? FileManager.default.removeItem(at: tempURL)
            try? await closeHandle(handle)
            if error is CancellationError {
                throw SFTPError.cancelled
            }
            throw error
        }
    }

    private func readExactOrEOF(handle: Data, offset: UInt64, length: UInt32) async throws -> Data {
        var collected = Data()
        collected.reserveCapacity(Int(length))
        while collected.count < Int(length) {
            try Task.checkCancellation()
            let piece = try await readChunk(
                handle: handle,
                offset: offset + UInt64(collected.count),
                length: length - UInt32(collected.count)
            )
            if piece.isEmpty { break }
            collected.append(piece)
        }
        return collected
    }

    private struct DirectoryDownloadNode: Sendable {
        let localDirectoryURL: URL
        let files: [(remotePath: String, localURL: URL, size: UInt64)]
        let subdirectories: [DirectoryDownloadNode]
    }

    private func buildDirectoryDownloadPlan(
        remotePath: String,
        localDirectoryURL: URL,
        depth: Int
    ) async throws -> (plan: DirectoryDownloadNode, totalBytes: UInt64) {
        guard depth <= 32 else {
            throw SFTPError.localFileError("远端目录层级过深。")
        }
        try Task.checkCancellation()
        let entries = try await listDirectory(remotePath)
        var files: [(remotePath: String, localURL: URL, size: UInt64)] = []
        var subdirs: [DirectoryDownloadNode] = []
        var total: UInt64 = 0
        for entry in entries {
            try Task.checkCancellation()
            let childLocal = localDirectoryURL.appendingPathComponent(entry.name, isDirectory: entry.kind == .directory)
            if entry.kind == .directory {
                let (subPlan, subTotal) = try await buildDirectoryDownloadPlan(
                    remotePath: entry.path,
                    localDirectoryURL: childLocal,
                    depth: depth + 1
                )
                subdirs.append(subPlan)
                total += subTotal
            } else if entry.kind == .regularFile {
                let sz = entry.size ?? 0
                files.append((entry.path, childLocal, sz))
                total += sz
            }
        }
        return (DirectoryDownloadNode(localDirectoryURL: localDirectoryURL, files: files, subdirectories: subdirs), total)
    }

    private func executeDirectoryDownloadPlan(
        _ node: DirectoryDownloadNode,
        accumulator: TransferByteAccumulator
    ) async throws {
        if Task.isCancelled { throw SFTPError.cancelled }
        do {
            try FileManager.default.createDirectory(at: node.localDirectoryURL, withIntermediateDirectories: true)
        } catch {
            throw SFTPError.localFileError(error.localizedDescription)
        }
        for file in node.files {
            if Task.isCancelled { throw SFTPError.cancelled }
            let reporter = accumulator.makeFileProgressHandler()
            try await downloadFile(remotePath: file.remotePath, expectedSize: file.size, localURL: file.localURL) { current, _ in
                reporter(current)
            }
        }
        for sub in node.subdirectories {
            try await executeDirectoryDownloadPlan(sub, accumulator: accumulator)
        }
    }

    public func downloadDirectory(
        remotePath: String,
        localDirectoryURL: URL,
        progress: (@Sendable (UInt64, UInt64?) -> Void)? = nil,
        depth: Int = 0
    ) async throws {
        guard depth <= 32 else {
            throw SFTPError.localFileError("远端目录层级过深。")
        }
        let (plan, totalBytes) = try await buildDirectoryDownloadPlan(
            remotePath: remotePath,
            localDirectoryURL: localDirectoryURL,
            depth: depth
        )
        progress?(0, totalBytes)
        let accumulator = TransferByteAccumulator(total: totalBytes, optionalCallback: progress)
        try await executeDirectoryDownloadPlan(plan, accumulator: accumulator)
        progress?(totalBytes, totalBytes)
    }

    public func close() {
        failAllPending(with: SFTPError.disconnected)
        try? writeHandle.close()
        try? readHandle.close()
        try? errorHandle?.close()
        if let process, process.isRunning {
            process.terminate()
        }
        ownedConnection?.cancel()
    }

    deinit {
        close()
    }

    // MARK: - Low-level SFTP Operations

    private func openDirectory(_ path: String) async throws -> Data {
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

    private func readDirectoryBatch(handle: Data) async throws -> [(name: String, attrs: SFTPFileAttributes)] {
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
        _ = try reader.readUInt32() // id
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

    private func openFile(_ path: String, pflags: UInt32, attrs: SFTPFileAttributes) async throws -> Data {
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

    private func closeHandle(_ handle: Data) async throws {
        let reqID = allocateRequestID()
        var writer = SFTPBufferWriter()
        writer.writeUInt32(reqID)
        writer.writeData(handle)
        let (type, payload) = try await sendRequest(id: reqID, data: writer.framedPacket(type: .close))
        try verifyOKStatus(type: type, payload: payload)
    }

    private func readChunk(handle: Data, offset: UInt64, length: UInt32) async throws -> Data {
        let reqID = allocateRequestID()
        var writer = SFTPBufferWriter()
        writer.writeUInt32(reqID)
        writer.writeData(handle)
        writer.writeUInt64(offset)
        writer.writeUInt32(length)
        let (type, payload) = try await sendRequest(id: reqID, data: writer.framedPacket(type: .read))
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

    private func writeChunk(handle: Data, offset: UInt64, data: Data) async throws {
        let reqID = allocateRequestID()
        var writer = SFTPBufferWriter()
        writer.writeUInt32(reqID)
        writer.writeData(handle)
        writer.writeUInt64(offset)
        writer.writeData(data)
        let (type, payload) = try await sendRequest(id: reqID, data: writer.framedPacket(type: .write))
        try verifyOKStatus(type: type, payload: payload)
    }

    private func verifyOKStatus(type: UInt8, payload: Data) throws {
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

    private func decodeStatusError(_ payload: Data) throws -> SFTPError {
        var reader = SFTPBufferReader(payload)
        _ = try reader.readUInt32()
        let code = try reader.readUInt32()
        let message = (try? reader.readString()) ?? ""
        return .remoteStatus(code: code, message: message)
    }

    private func allocateRequestID() -> UInt32 {
        lock.lock()
        defer { lock.unlock() }
        let id = nextRequestID
        nextRequestID = nextRequestID == .max ? 1 : nextRequestID + 1
        return id
    }

    private func sendRequest(id: UInt32, data: Data) async throws -> (UInt8, Data) {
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

    private func writeRaw(_ data: Data) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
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

    private func startReaderLoop() {
        let handle = readHandle
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var buffer = Data()
            while let chunk = SSHStreamPipe.readChunk(from: handle, maxBytes: 65_536) {
                guard let self else { return }
                buffer.append(chunk)
                do {
                    while buffer.count >= 4 {
                        let start = buffer.startIndex
                        let packetLength = (UInt32(buffer[start]) << 24)
                            | (UInt32(buffer[start + 1]) << 16)
                            | (UInt32(buffer[start + 2]) << 8)
                            | UInt32(buffer[start + 3])
                        guard packetLength >= 1, packetLength <= Self.maxPacketLength else {
                            throw SFTPError.protocolViolation("SFTP 帧长度无效 (\(packetLength))")
                        }
                        let totalFrame = 4 + Int(packetLength)
                        guard buffer.count >= totalFrame else { break }
                        let packetType = buffer[start + 4]
                        let payload = Data(buffer[(start + 5)..<(start + totalFrame)])
                        buffer.removeFirst(totalFrame)
                        if buffer.isEmpty { buffer = Data() }
                        self.dispatchInboundPacket(type: packetType, payload: payload)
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
        let start = payload.startIndex
        let reqID = (UInt32(payload[start]) << 24)
            | (UInt32(payload[start + 1]) << 16)
            | (UInt32(payload[start + 2]) << 8)
            | UInt32(payload[start + 3])
        lock.lock()
        let waiter = pendingRequests.removeValue(forKey: reqID)
        lock.unlock()
        waiter?.resume(returning: (type, payload))
    }

    private func failAllPending(with error: Error) {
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

    private func readLocalChunk(from handle: FileHandle, length: Int) throws -> Data {
        do {
            return try handle.read(upToCount: length) ?? Data()
        } catch {
            throw SFTPError.localFileError(error.localizedDescription)
        }
    }

    private static func computeLocalTotalSize(at url: URL) -> UInt64 {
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

private final class TransferByteAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var transferred: UInt64 = 0
    private let total: UInt64?
    private let callback: (@Sendable (UInt64, UInt64) -> Void)?
    private let optionalCallback: (@Sendable (UInt64, UInt64?) -> Void)?

    init(total: UInt64, callback: (@Sendable (UInt64, UInt64) -> Void)?) {
        self.total = total
        self.callback = callback
        self.optionalCallback = nil
    }

    init(total: UInt64?, optionalCallback: (@Sendable (UInt64, UInt64?) -> Void)?) {
        self.total = total
        self.callback = nil
        self.optionalCallback = optionalCallback
    }

    func add(_ delta: UInt64) {
        lock.lock()
        transferred += delta
        let current = transferred
        lock.unlock()
        if let callback, let total {
            callback(current, max(current, total))
        }
        optionalCallback?(current, total)
    }

    func makeFileProgressHandler() -> @Sendable (UInt64) -> Void {
        final class FileDeltaBox: @unchecked Sendable {
            let lock = NSLock()
            var lastReported: UInt64 = 0
        }
        let box = FileDeltaBox()
        return { [self] current in
            let delta: UInt64 = box.lock.withLock {
                guard current > box.lastReported else { return 0 }
                let d = current - box.lastReported
                box.lastReported = current
                return d
            }
            if delta > 0 {
                self.add(delta)
            }
        }
    }
}

private final class PeerSFTPStderrCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private var finished = false

    func append(_ chunk: Data) {
        lock.lock()
        defer { lock.unlock() }
        let remaining = 16_384 - data.count
        guard remaining > 0 else { return }
        data.append(chunk.prefix(remaining))
    }

    func markFinished() {
        lock.lock()
        finished = true
        lock.unlock()
    }

    var isFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return finished
    }

    var string: String {
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self)
    }
}
