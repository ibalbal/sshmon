// P2-00 §6.2. All file operations are serialized, including cleanup of obsolete versions.
import Darwin
import Foundation
import OSLog

public actor TerminalCheckpointStore {
    private static let logger = Logger(subsystem: "com.airtty", category: "terminal-checkpoints")
    private static let fileExtension = "checkpoint"
    private let directory: URL
    private let writeState: @Sendable (FileHandle, Data) throws -> Void

    public init(directory: URL) {
        self.directory = directory
        writeState = { try $0.write(contentsOf: $1) }
    }

    // Allows a short write to be injected without changing the atomic commit path.
    init(directory: URL, writeState: @escaping @Sendable (FileHandle, Data) throws -> Void) {
        self.directory = directory
        self.writeState = writeState
    }

    public func save(_ checkpoint: TerminalCheckpoint) async throws {
        let header = try checkpoint.header()
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        try Self.excludeFromBackup(directory)
        let staging = directory.appendingPathComponent(".\(UUID()).tmp")
        var options: Data.WritingOptions = [.withoutOverwriting]
        #if os(iOS)
        options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        #endif
        try Data().write(to: staging, options: options)
        do {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staging.path)
            let handle = try FileHandle(forWritingTo: staging)
            do {
                try handle.write(contentsOf: header)
                try writeState(handle, checkpoint.state)
            } catch {
                do { try handle.close() } catch { Self.report("close", error) }
                throw error
            }
            try handle.close()
            try Self.excludeFromBackup(staging)
            // Both names are in the same directory. rename commits file contents and attributes
            // together, with no remove-then-create gap even when replacing an existing checkpoint.
            let destination = file(checkpoint.sessionID)
            guard rename(staging.path, destination.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            Self.delete(staging)
            throw error
        }
    }

    public func load(sessionID: UUID) async -> TerminalCheckpoint? {
        read(sessionID)
    }

    public func all() async -> [TerminalCheckpoint] {
        do {
            let urls = try FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
            )
            return urls.compactMap { url in
                guard url.pathExtension == Self.fileExtension,
                      let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent) else { return nil }
                return read(id)
            }
        } catch CocoaError.fileReadNoSuchFile {
            return []
        } catch {
            Self.report("list", error)
            return []
        }
    }

    public func remove(sessionID: UUID) async {
        Self.delete(file(sessionID))
    }

    private func file(_ sessionID: UUID) -> URL {
        directory.appendingPathComponent(sessionID.uuidString).appendingPathExtension(Self.fileExtension)
    }

    private func read(_ id: UUID) -> TerminalCheckpoint? {
        let url = file(id)
        do {
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            let checkpoint = try TerminalCheckpoint.decode(data, sessionID: id)
            if checkpoint == nil { Self.delete(url) }
            return checkpoint
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        } catch {
            Self.report("read", error)
            return nil
        }
    }

    private static func excludeFromBackup(_ url: URL) throws {
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var target = url
        try target.setResourceValues(values)
    }

    private static func delete(_ url: URL) {
        do {
            try FileManager.default.removeItem(at: url)
        } catch CocoaError.fileNoSuchFile {
            return
        } catch {
            report("remove", error)
        }
    }

    private static func report(_ operation: String, _ error: Error) {
        // Avoid logging paths and any metadata copied from the terminal.
        logger.error("Checkpoint \(operation, privacy: .public) failed, code \((error as NSError).code)")
    }
}
