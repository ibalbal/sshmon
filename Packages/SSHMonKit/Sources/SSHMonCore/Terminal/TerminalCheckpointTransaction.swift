import CryptoKit
import Darwin
import Foundation

enum CheckpointStep: Equatable, Sendable {
    case stageSync, backup(Int), intent, prepared, replace, victim(Int), marker, afterMarker, cleanup
    case rollback(Int), discardTarget, recovered, scan, partialCleanup
}

struct CheckpointIO: Sendable {
    var step: @Sendable (CheckpointStep) throws -> Void = { _ in }
    var rename: @Sendable (String, String) -> Int32 = { Darwin.rename($0, $1) }
    var remove: @Sendable (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }

    static func check(_ result: Int32) throws {
        if result < 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    static func protect(_ url: URL, directory: Bool = false) throws {
        var attrs: [FileAttributeKey: Any] = [.posixPermissions: directory ? 0o700 : 0o600]
        #if os(iOS)
        attrs[.protectionKey] = FileProtectionType.completeUntilFirstUserAuthentication
        #endif
        try FileManager.default.setAttributes(attrs, ofItemAtPath: url.path)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var destination = url
        try destination.setResourceValues(values)
    }

    static func sync(_ url: URL, directory: Bool = false) throws {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        try check(descriptor)
        defer { close(descriptor) }
        if fsync(descriptor) != 0, !(directory && errno == EINVAL) { try check(-1) }
    }

    static func write(_ data: Data, to url: URL) throws {
        let descriptor = open(url.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        try check(descriptor)
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try protect(url)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
    }

    static func digest(_ url: URL) throws -> Data {
        guard TerminalCheckpointStore.isRegularFile(atPath: url.path) else { throw POSIXError(.EINVAL) }
        let reader = try FileHandle(forReadingFrom: url)
        var hash = SHA256()
        while let chunk = try reader.read(upToCount: 256 * 1024), !chunk.isEmpty { hash.update(data: chunk) }
        try reader.close()
        return Data(hash.finalize())
    }

    static func exists(_ url: URL) throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) == 0 { return true }
        if errno == ENOENT { return false }
        try check(-1)
        return false
    }
}

/// The directory lease and serial executor enclose prepare, apply, marker, and recovery.
/// The only filesystem operation performed inside the authority is the marker rename.
struct CheckpointTransaction {
    struct Previous: Codable {
        let id: UUID
        let digest: Data
    }

    struct Intent: Codable {
        let target: UUID?
        let replacement: Data?
        let old: [Previous]
        let victims: [UUID]
    }

    let directory: URL
    let io: CheckpointIO
    private let fm = FileManager.default
    private var journal: URL { directory.appendingPathComponent(".airtty-transaction") }
    private func path(_ name: String) -> URL { journal.appendingPathComponent(name) }
    private func live(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString + ".checkpoint") }
    private func backup(_ id: UUID) -> String { id.uuidString + ".old" }
    private var scratch: URL { directory.appendingPathComponent(".airtty-work-" + UUID().uuidString) }

    private func prepare(target: UUID?, stage: URL?, victims: [UUID]) throws {
        let work = scratch
        try fm.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            try CheckpointIO.protect(work, directory: true)
            var ids = victims
            if let target, try CheckpointIO.exists(live(target)) { ids.insert(target, at: 0) }
            var old: [Previous] = []
            for (index, id) in ids.enumerated() {
                try io.step(.backup(index))
                let destination = work.appendingPathComponent(backup(id))
                let hash = try CheckpointIO.digest(live(id))
                try fm.copyItem(at: live(id), to: destination)
                try CheckpointIO.protect(destination)
                try CheckpointIO.sync(destination)
                guard try CheckpointIO.digest(destination) == hash else { throw POSIXError(.EIO) }
                old.append(Previous(id: id, digest: hash))
            }
            let intent = Intent(target: target, replacement: try stage.map(CheckpointIO.digest), old: old, victims: victims)
            let data = try JSONEncoder().encode(intent)
            try io.step(.intent)
            try CheckpointIO.write(data, to: work.appendingPathComponent("intent"))
            try io.step(.prepared)
            try CheckpointIO.write(Data(SHA256.hash(data: data)), to: work.appendingPathComponent("prepared"))
            try CheckpointIO.sync(work, directory: true)
            try CheckpointIO.check(Darwin.rename(work.path, journal.path))
            try CheckpointIO.sync(directory, directory: true)
        } catch {
            if fm.fileExists(atPath: work.path) { try fm.removeItem(at: work) }
            throw error
        }
    }

    func apply(target: UUID? = nil, stage: URL? = nil, victims: [UUID],
               commit: (_ switchMarker: () throws -> Void) throws -> Void) throws {
        guard (target == nil) == (stage == nil), Set(victims).count == victims.count,
              !victims.contains(where: { $0 == target }) else { throw POSIXError(.EINVAL) }
        try prepare(target: target, stage: stage, victims: victims)
        do {
            if let target, let stage {
                try io.step(.replace)
                try CheckpointIO.check(io.rename(stage.path, live(target).path))
            }
            for (i, id) in victims.enumerated() {
                try io.step(.victim(i))
                try io.remove(live(id))
            }
            try CheckpointIO.sync(directory, directory: true)
            try io.step(.marker)
            let before = path("prepared").path
            let after = path("committed").path
            var installed = false
            try commit {
                let result = Darwin.rename(before, after)
                if result != 0 {
                    let failure = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    // A rename can report an ambiguous I/O result. The exclusive lease and
                    // single prepared marker let us resolve it before publishing the ledger.
                    guard access(after, F_OK) == 0, access(before, F_OK) != 0, errno == ENOENT else {
                        throw failure
                    }
                }
                installed = true
            }
            guard installed else { throw TerminalCheckpointStoreError.staleWrite }
        } catch {
            try recover()
            throw error
        }
        // Once rename succeeds the old set may never be reported as the definitive outcome.
        do {
            try io.step(.afterMarker)
            try CheckpointIO.sync(journal, directory: true)
            try cleanup()
        } catch {
            TerminalCheckpointStore.report("committed-pending-cleanup", error)
        }
    }

    private func cleanup() throws {
        try io.step(.cleanup)
        let discarded = scratch
        try CheckpointIO.check(Darwin.rename(journal.path, discarded.path))
        try CheckpointIO.sync(directory, directory: true)
        if let backup = try fm.contentsOfDirectory(at: discarded, includingPropertiesForKeys: nil)
            .first(where: { $0.pathExtension == "old" }) {
            try fm.removeItem(at: backup)
            try io.step(.partialCleanup)
        }
        try fm.removeItem(at: discarded)
    }

    func recover() throws {
        guard try CheckpointIO.exists(journal) else { return }
        var st = stat()
        guard lstat(journal.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR else { throw POSIXError(.EINVAL) }
        let done = try CheckpointIO.exists(path("committed"))
        guard try CheckpointIO.exists(path("prepared")) != done else { throw POSIXError(.EINVAL) }
        let marker = path(done ? "committed" : "prepared")
        guard TerminalCheckpointStore.isRegularFile(atPath: marker.path),
              TerminalCheckpointStore.isRegularFile(atPath: path("intent").path) else { throw POSIXError(.EINVAL) }
        let bytes = try Data(contentsOf: path("intent"))
        guard try Data(contentsOf: marker) == Data(SHA256.hash(data: bytes)) else { throw POSIXError(.EIO) }
        let record = try JSONDecoder().decode(Intent.self, from: bytes)
        let ids = Set(record.old.map(\.id))
        guard ids.count == record.old.count, Set(record.victims).isSubset(of: ids),
              record.victims.allSatisfy({ $0 != record.target }),
              ids.subtracting(record.victims).allSatisfy({ $0 == record.target }),
              (record.target == nil) == (record.replacement == nil) else { throw POSIXError(.EINVAL) }

        if done {
            if let id = record.target, try CheckpointIO.digest(live(id)) != record.replacement {
                throw POSIXError(.EIO)
            }
            for id in record.victims where try CheckpointIO.exists(live(id)) { throw POSIXError(.EIO) }
            try CheckpointIO.sync(journal, directory: true)
        } else {
            for item in record.old {
                guard try CheckpointIO.digest(path(backup(item.id))) == item.digest else { throw POSIXError(.EIO) }
            }
            if let id = record.target, !ids.contains(id), try CheckpointIO.exists(live(id)) {
                guard try CheckpointIO.digest(live(id)) == record.replacement else { throw POSIXError(.EIO) }
                try io.step(.discardTarget)
                try fm.removeItem(at: live(id))
            }
            for (index, item) in record.old.enumerated() {
                let temp = path("restore")
                if try CheckpointIO.exists(temp) { try fm.removeItem(at: temp) }
                try fm.copyItem(at: path(backup(item.id)), to: temp)
                try CheckpointIO.sync(temp)
                try io.step(.rollback(index))
                try CheckpointIO.check(Darwin.rename(temp.path, live(item.id).path))
            }
            try CheckpointIO.sync(directory, directory: true)
            try io.step(.recovered)
        }
        try cleanup()
    }
}
