import Darwin
import Foundation
import SSHMonShared

/// Serializable snapshot of an active or detached 12h persistent remote PTY session
/// so iOS can seamlessly reattach after a cold relaunch.
public struct PersistentPTYSessionRecord: Codable, Equatable, Identifiable, Sendable {
    public var sessionID: UUID
    public var ptySessionID: String
    public var hostID: UUID?
    public var nodeID: String?
    public var workspaceID: String?
    public var title: String
    public var subtitle: String
    public var receivedBytes: UInt64
    public var detachedAt: Date?
    public var updatedAt: Date

    public var id: UUID { sessionID }

    public init(
        sessionID: UUID,
        ptySessionID: String,
        hostID: UUID? = nil,
        nodeID: String? = nil,
        workspaceID: String? = nil,
        title: String = "",
        subtitle: String = "",
        receivedBytes: UInt64 = 0,
        detachedAt: Date? = nil,
        updatedAt: Date = Date()
    ) {
        self.sessionID = sessionID
        self.ptySessionID = ptySessionID
        self.hostID = hostID
        self.nodeID = nodeID
        self.workspaceID = workspaceID
        self.title = title
        self.subtitle = subtitle
        self.receivedBytes = receivedBytes
        self.detachedAt = detachedAt
        self.updatedAt = updatedAt
    }

    public func isExpired(
        relativeTo now: Date = Date(),
        ttl: TimeInterval = PersistentPTYSessionStore.defaultPTYDetachedTTL
    ) -> Bool {
        let anchor = detachedAt ?? updatedAt
        return now.timeIntervalSince(anchor) > ttl
    }

    public func remainingTTL(
        relativeTo now: Date = Date(),
        ttl: TimeInterval = PersistentPTYSessionStore.defaultPTYDetachedTTL
    ) -> TimeInterval {
        let anchor = detachedAt ?? updatedAt
        return max(0, ttl - now.timeIntervalSince(anchor))
    }
}

/// Atomically persists active remote `PEER_PTY` session identifiers and byte offsets to an
/// App Support / App Group JSON file (`O_CREAT | O_EXCL | O_NOFOLLOW`, mode `0o600`, `fsync`, `rename`,
/// `FileProtectionType.completeUntilFirstUserAuthentication`), pruning entries older than 12 hours.
@MainActor
public final class PersistentPTYSessionStore {
    public nonisolated static let defaultPTYDetachedTTL: TimeInterval = 12 * 60 * 60
    public nonisolated static let fileName = "airtty-persistent-pty-sessions-v1.json"
    private static let maxStoredRecords = 64
    private static let maxFileBytes = 1_048_576
    private static let maxTitleScalars = 256
    private static let maxIdentifierScalars = 128

    public static let shared = PersistentPTYSessionStore()

    public let fileURL: URL
    public let ttl: TimeInterval

    private struct Envelope: Codable {
        var version: Int = 1
        var records: [PersistentPTYSessionRecord]
    }

    private enum StoreIOError: Error {
        case unsafeParentDirectory
        case openFailed(Int32)
        case writeFailed(Int32)
        case syncFailed(Int32)
        case renameFailed(Int32)
        case payloadTooLarge
    }

    public init(
        fileURL: URL? = nil,
        ttl: TimeInterval = PersistentPTYSessionStore.defaultPTYDetachedTTL
    ) {
        self.fileURL = fileURL ?? Self.defaultFileURL()
        self.ttl = max(60, ttl)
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

    /// Returns all non-expired records sorted newest-first, removing expired entries from disk when found.
    public func activeRecords(now: Date = Date()) -> [PersistentPTYSessionRecord] {
        let loaded = readRawRecords()
        let fresh = loaded
            .filter { !$0.ptySessionID.isEmpty && !$0.isExpired(relativeTo: now, ttl: ttl) }
            .sorted { $0.updatedAt > $1.updatedAt }
        if fresh.count != loaded.count {
            try? writeRecordsAtomically(fresh)
        }
        return fresh
    }

    /// Finds the most recent non-expired record matching `workspaceID` (if provided), `hostID`, or `nodeID`.
    public func restoreRecord(
        hostID: UUID?,
        nodeID: String?,
        workspaceID: String? = nil,
        now: Date = Date()
    ) -> PersistentPTYSessionRecord? {
        let records = activeRecords(now: now)
        if let ws = normalizedNonEmpty(workspaceID),
           let match = records.first(where: { normalizedNonEmpty($0.workspaceID) == ws }) {
            return match
        }
        if let hostID,
           let match = records.first(where: { $0.hostID == hostID }) {
            return match
        }
        if let nid = normalizedNonEmpty(nodeID),
           let match = records.first(where: { normalizedNonEmpty($0.nodeID) == nid }) {
            return match
        }
        return nil
    }

    /// Inserts or replaces a session record and prunes expired records atomically.
    public func upsert(_ record: PersistentPTYSessionRecord, now: Date = Date()) {
        let trimmedPTY = truncate(record.ptySessionID.trimmingCharacters(in: .whitespacesAndNewlines), maxScalars: Self.maxIdentifierScalars)
        guard !trimmedPTY.isEmpty else { return }

        var next = readRawRecords().filter { existing in
            !existing.ptySessionID.isEmpty
                && !existing.isExpired(relativeTo: now, ttl: ttl)
                && existing.sessionID != record.sessionID
                && existing.ptySessionID != trimmedPTY
        }
        var sanitized = sanitizeRecord(record)
        sanitized.ptySessionID = trimmedPTY
        if !sanitized.isExpired(relativeTo: now, ttl: ttl) {
            next.append(sanitized)
        }
        next.sort { $0.updatedAt > $1.updatedAt }
        if next.count > Self.maxStoredRecords {
            next = Array(next.prefix(Self.maxStoredRecords))
        }
        try? writeRecordsAtomically(next)
    }

    public func remove(sessionID: UUID, now: Date = Date()) {
        let current = readRawRecords()
        let filtered = current.filter {
            $0.sessionID != sessionID && !$0.isExpired(relativeTo: now, ttl: ttl)
        }
        guard filtered.count != current.count else { return }
        try? writeRecordsAtomically(filtered)
    }

    public func remove(ptySessionID: String, now: Date = Date()) {
        let trimmed = ptySessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let current = readRawRecords()
        let filtered = current.filter {
            $0.ptySessionID != trimmed && !$0.isExpired(relativeTo: now, ttl: ttl)
        }
        guard filtered.count != current.count else { return }
        try? writeRecordsAtomically(filtered)
    }

    @discardableResult
    public func pruneExpired(now: Date = Date()) -> Int {
        let current = readRawRecords()
        let fresh = current.filter { !$0.ptySessionID.isEmpty && !$0.isExpired(relativeTo: now, ttl: ttl) }
        let removed = current.count - fresh.count
        if removed > 0 {
            try? writeRecordsAtomically(fresh)
        }
        return removed
    }

    public func clearAll() {
        _ = Darwin.unlink(fileURL.path)
    }

    private func readRawRecords() -> [PersistentPTYSessionRecord] {
        guard let data = try? DeviceNodeIdentityLoader.readRegularFileNoFollow(
            path: fileURL.path,
            maxBytes: Self.maxFileBytes
        ), !data.isEmpty else {
            return []
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        if let env = try? decoder.decode(Envelope.self, from: data) {
            return env.records
        }
        return (try? decoder.decode([PersistentPTYSessionRecord].self, from: data)) ?? []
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
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.sortedKeys]

        var bounded = records.map(sanitizeRecord)
        var data = try encoder.encode(Envelope(version: 1, records: bounded))
        while data.count > Self.maxFileBytes && !bounded.isEmpty {
            bounded.removeLast()
            data = try encoder.encode(Envelope(version: 1, records: bounded))
        }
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

        try? FileManager.default.setAttributes(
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
        copy.ptySessionID = truncate(record.ptySessionID.trimmingCharacters(in: .whitespacesAndNewlines), maxScalars: Self.maxIdentifierScalars)
        copy.nodeID = record.nodeID.map { truncate($0.trimmingCharacters(in: .whitespacesAndNewlines), maxScalars: Self.maxIdentifierScalars) }
        copy.workspaceID = record.workspaceID.map { truncate($0.trimmingCharacters(in: .whitespacesAndNewlines), maxScalars: Self.maxIdentifierScalars) }
        copy.title = truncate(record.title, maxScalars: Self.maxTitleScalars)
        copy.subtitle = truncate(record.subtitle, maxScalars: Self.maxTitleScalars)
        return copy
    }

    private func truncate(_ s: String, maxScalars: Int) -> String {
        guard s.unicodeScalars.count > maxScalars else { return s }
        return String(s.unicodeScalars.prefix(maxScalars))
    }

    private func normalizedNonEmpty(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
