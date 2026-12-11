import Darwin
import Foundation
import os
import SSHMonShared

/// The Go-owned PTY identifier and the information needed to show it after a cold launch.
public struct PersistentPTYSessionRecord: Codable, Equatable, Identifiable, Sendable {
    public var sessionID: UUID
    public var ptySessionID: String
    public var hostID: UUID?
    public var nodeID: String?
    public var workspaceID: String?
    public var title: String
    public var subtitle: String

    public var id: String { ptySessionID }

    public init(
        sessionID: UUID,
        ptySessionID: String,
        hostID: UUID? = nil,
        nodeID: String? = nil,
        workspaceID: String? = nil,
        title: String = "",
        subtitle: String = ""
    ) {
        self.sessionID = sessionID
        self.ptySessionID = ptySessionID
        self.hostID = hostID
        self.nodeID = nodeID
        self.workspaceID = workspaceID
        self.title = title
        self.subtitle = subtitle
    }
}

/// An atomic, bounded history of managed PTYs. The host decides which sessions can still attach.
@MainActor
public final class PersistentPTYSessionStore {
    public nonisolated static let fileName = "airtty-persistent-pty-sessions-v2.json"
    private static let maxStoredRecords = 64
    private static let maxFileBytes = 1_048_576
    private static let maxTitleScalars = 256
    private static let logger = Logger(subsystem: "com.airtty", category: "terminal-history")

    public static let shared = PersistentPTYSessionStore()
    public let fileURL: URL

    private enum StoreIOError: Error {
        case unsafeParentDirectory
        case openFailed(Int32)
        case writeFailed(Int32)
        case syncFailed(Int32)
        case renameFailed(Int32)
        case removeFailed(Int32)
        case payloadTooLarge
    }

    public init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? Self.defaultFileURL()
    }

    public static func defaultFileURL() -> URL {
        if let container = MobileAppGroupCache.containerDirectory(allowLocalFallback: true) {
            return container.appendingPathComponent(fileName)
        }
        let fallbackDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return fallbackDir
            .appendingPathComponent(BrandConstants.appSupportDirName, isDirectory: true)
            .appendingPathComponent(fileName)
    }

    public func activeRecords() -> [PersistentPTYSessionRecord] {
        do {
            return try readRecords()
        } catch {
            Self.logger.error("Could not read terminal history: \(error.localizedDescription)")
            return []
        }
    }

    public func upsert(_ record: PersistentPTYSessionRecord) throws {
        var records = try readRecords()
        records.removeAll { $0.ptySessionID == record.ptySessionID }
        records.insert(record, at: 0)
        try writeRecordsAtomically(Array(records.prefix(Self.maxStoredRecords)))
    }

    public func remove(ptySessionID: String) throws {
        let records = try readRecords()
        let remaining = records.filter { $0.ptySessionID != ptySessionID }
        if remaining.count != records.count { try writeRecordsAtomically(remaining) }
    }

    public func clearAll() throws {
        if Darwin.unlink(fileURL.path) != 0, errno != ENOENT {
            throw StoreIOError.removeFailed(errno)
        }
    }

    private func readRecords() throws -> [PersistentPTYSessionRecord] {
        do {
            let data = try DeviceNodeIdentityLoader.readRegularFileNoFollow(path: fileURL.path, maxBytes: Self.maxFileBytes)
            return try JSONDecoder().decode([PersistentPTYSessionRecord].self, from: data)
        } catch DeviceIdentityLoadError.fileMissing {
            return []
        }
    }

    private func writeRecordsAtomically(_ records: [PersistentPTYSessionRecord]) throws {
        let parent = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: parent,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: 0o700)]
        )
        var parentStat = stat()
        guard Darwin.lstat(parent.path, &parentStat) == 0,
              (parentStat.st_mode & S_IFMT) == S_IFDIR else {
            throw StoreIOError.unsafeParentDirectory
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(records.map(sanitizeRecord))
        guard data.count <= Self.maxFileBytes else {
            throw StoreIOError.payloadTooLarge
        }

        let tmpURL = parent.appendingPathComponent(".\(fileURL.lastPathComponent).tmp.\(UUID().uuidString)")
        let tmpPath = tmpURL.path
        let fd = Darwin.open(tmpPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw StoreIOError.openFailed(errno) }

        var fdOpen = true
        var renamed = false
        defer {
            if fdOpen { _ = Darwin.close(fd) }
            if !renamed { _ = Darwin.unlink(tmpPath) }
        }

        _ = Darwin.fchmod(fd, 0o600)
        try writeAllBytes(data, to: fd)
        guard Darwin.fsync(fd) == 0 else {
            throw StoreIOError.syncFailed(errno)
        }
        _ = Darwin.close(fd)
        fdOpen = false

        try FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: tmpPath
        )
        guard Darwin.rename(tmpPath, fileURL.path) == 0 else {
            throw StoreIOError.renameFailed(errno)
        }
        renamed = true
    }

    private func writeAllBytes(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var written = 0
            while written < rawBuf.count {
                let n = Darwin.write(fd, base.advanced(by: written), rawBuf.count - written)
                if n > 0 {
                    written += n
                } else if errno == EINTR {
                    continue
                } else {
                    throw StoreIOError.writeFailed(errno)
                }
            }
        }
    }

    private func sanitizeRecord(_ record: PersistentPTYSessionRecord) -> PersistentPTYSessionRecord {
        var copy = record
        copy.title = truncate(record.title, maxScalars: Self.maxTitleScalars)
        copy.subtitle = truncate(record.subtitle, maxScalars: Self.maxTitleScalars)
        return copy
    }

    private func truncate(_ s: String, maxScalars: Int) -> String {
        guard s.unicodeScalars.count > maxScalars else { return s }
        return String(s.unicodeScalars.prefix(maxScalars))
    }

}
