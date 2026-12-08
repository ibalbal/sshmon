import Darwin
import Foundation

/// Envelope persisted on disk inside `workbench_bots.json` for forward-compatible schema evolution.
public struct WorkbenchBotSnapshotEnvelope: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 2

    public var schemaVersion: Int
    public var savedAtUnixMs: Int64
    public var bots: [WorkbenchBot]

    public init(
        schemaVersion: Int = WorkbenchBotSnapshotEnvelope.currentSchemaVersion,
        savedAtUnixMs: Int64 = WorkbenchBot.nowUnixMs(),
        bots: [WorkbenchBot]
    ) {
        self.schemaVersion = schemaVersion
        self.savedAtUnixMs = savedAtUnixMs
        self.bots = bots
    }
}

/// Errors thrown by `WorkbenchBotPersistence` when atomic `0600` persistence cannot proceed safely.
public enum WorkbenchBotPersistenceError: Error, LocalizedError, Equatable, Sendable {
    case symlinkParentOrTarget(String)
    case writeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .symlinkParentOrTarget(let path):
            return "Refusing to read or write Bot store through symbolic link: \(path)"
        case .writeFailed(let detail):
            return "Failed to atomically persist Bot store: \(detail)"
        }
    }
}

/// Atomic `0600` JSON file persistence for `WorkbenchBot` state (`workbench_bots.json`).
/// Supports custom injectable `fileURL` for deterministic unit tests and refuses symlink writes.
public struct WorkbenchBotPersistence: Sendable {
    public static let defaultFileName = "workbench_bots.json"
    public static let maxFileBytes = 16 * 1024 * 1024

    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public static func defaultURL() -> URL? {
        guard let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            return nil
        }
        return appSupport
            .appendingPathComponent("AirTTY", isDirectory: true)
            .appendingPathComponent(defaultFileName, isDirectory: false)
    }

    /// Loads persisted Bots; returns `[]` when the file does not exist yet.
    public func load() throws -> [WorkbenchBot] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path) else { return [] }
        if isSymbolicLink(atPath: fileURL.path) {
            throw WorkbenchBotPersistenceError.symlinkParentOrTarget(fileURL.path)
        }
        let attrs = try fm.attributesOfItem(atPath: fileURL.path)
        if let size = attrs[.size] as? NSNumber, size.intValue > Self.maxFileBytes {
            throw WorkbenchBotPersistenceError.writeFailed("Store exceeds \(Self.maxFileBytes)-byte ceiling.")
        }
        let data = try Data(contentsOf: fileURL)
        guard !data.isEmpty else { return [] }
        let decoder = JSONDecoder()
        let decoded: [WorkbenchBot]
        if let envelope = try? decoder.decode(WorkbenchBotSnapshotEnvelope.self, from: data) {
            decoded = envelope.bots
        } else {
            decoded = try decoder.decode([WorkbenchBot].self, from: data)
        }
        return decoded.map { bot in
            var copy = bot
            copy.clearTransientStreamingState()
            return copy
        }
    }

    /// Atomically writes `bots` with `0600` file permissions inside a `0700` parent directory.
    public func save(_ bots: [WorkbenchBot], now: Date = Date()) throws {
        let fm = FileManager.default
        let dirURL = fileURL.deletingLastPathComponent()
        if fm.fileExists(atPath: dirURL.path) {
            if isSymbolicLink(atPath: dirURL.path) {
                throw WorkbenchBotPersistenceError.symlinkParentOrTarget(dirURL.path)
            }
        } else {
            try fm.createDirectory(
                at: dirURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
            )
        }
        if fm.fileExists(atPath: fileURL.path), isSymbolicLink(atPath: fileURL.path) {
            throw WorkbenchBotPersistenceError.symlinkParentOrTarget(fileURL.path)
        }

        let sanitizedBots = bots.map { bot in
            var copy = bot
            copy.clearTransientStreamingState()
            return copy
        }
        let envelope = WorkbenchBotSnapshotEnvelope(
            savedAtUnixMs: WorkbenchBot.nowUnixMs(now),
            bots: sanitizedBots
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let payload = try encoder.encode(envelope)

        let tempName = ".\(fileURL.lastPathComponent).tmp-\(UUID().uuidString)"
        let tempURL = dirURL.appendingPathComponent(tempName, isDirectory: false)
        let fd = open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else {
            throw WorkbenchBotPersistenceError.writeFailed("open() failed with errno \(errno)")
        }
        var closed = false
        defer {
            if !closed { close(fd) }
        }
        do {
            try payload.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return }
                var written = 0
                while written < rawBuffer.count {
                    let count = write(fd, base.advanced(by: written), rawBuffer.count - written)
                    if count < 0 {
                        if errno == EINTR { continue }
                        throw WorkbenchBotPersistenceError.writeFailed("write() failed with errno \(errno)")
                    }
                    written += count
                }
            }
            _ = fchmod(fd, mode_t(0o600))
            _ = fsync(fd)
            close(fd)
            closed = true

            if rename(tempURL.path, fileURL.path) != 0 {
                let err = errno
                _ = unlink(tempURL.path)
                throw WorkbenchBotPersistenceError.writeFailed("rename() failed with errno \(err)")
            }
        } catch {
            if !closed {
                close(fd)
                closed = true
            }
            _ = unlink(tempURL.path)
            throw error
        }
    }

    private func isSymbolicLink(atPath path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFLNK
    }
}
