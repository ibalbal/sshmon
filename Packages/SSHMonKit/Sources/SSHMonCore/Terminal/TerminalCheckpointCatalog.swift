import CryptoKit
import Darwin
import Foundation

extension TerminalCheckpointAuthority {
    /// Import only verified physical file versions. No login, session or permission is minted here.
    func observe(_ id: UUID, file: CheckpointFile?) throws {
        try lock.withLock {
            guard slots[id]?.file != file else { return }
            guard let version = nextLocked() else { throw TerminalCheckpointStoreError.staleWrite }
            if let previous = slots[id]?.file, pending[previous.identity] == nil {
                fences[previous.identity] = version
            }
            slots[id] = Slot(version: version, file: file)
        }
    }

    func commitEvictions(_ items: [CheckpointEviction], marker: () throws -> Void) throws {
        try lock.withLock {
            for item in items {
                let key = item.file.identity
                guard issuer == item.issuer, let slot = slots[key.session], slot.version == item.slot,
                      slot.file == item.file, slot.displayed.isEmpty, pending[key] == nil,
                      quarantine[key.account] == nil, item.fence == fences[key, default: 0]
                else { throw TerminalCheckpointStoreError.staleWrite }
            }
            guard let version = nextLocked() else { throw TerminalCheckpointStoreError.staleWrite }
            try marker()
            for item in items {
                fences[item.file.identity] = version
                slots[item.file.identity.session] = Slot(version: version)
            }
        }
    }
}

extension TerminalCheckpointCoordinator {
    struct Entry {
        let file: CheckpointFile
        let bytes: Int
        let modified: timespec
        let digest: Data
        var id: UUID { file.identity.session }

        static func older(_ a: Entry, _ b: Entry) -> Bool {
            (a.modified.tv_sec, a.modified.tv_nsec, a.id.uuidString) <
                (b.modified.tv_sec, b.modified.tv_nsec, b.id.uuidString)
        }
    }

    func fileURL(for id: UUID) -> URL { directory.appendingPathComponent(id.uuidString + ".checkpoint") }

    func openDirectory() throws {
        if lease >= 0 { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        try CheckpointIO.check(fd)
        do {
            try CheckpointIO.check(flock(fd, LOCK_EX | LOCK_NB))
            try CheckpointIO.protect(directory, directory: true)
            lease = fd
        } catch {
            close(fd)
            throw error
        }
    }

    func view<T>(io: CheckpointIO, initialize: Bool = false, _ body: (CheckpointTransaction) throws -> T) throws -> T {
        try disk.withLock {
            try openDirectory()
            let transaction = CheckpointTransaction(directory: directory, io: io)
            try transaction.recover()
            if !scanned || initialize {
                try io.step(.scan)
                scanned = true
                do { try scan() }
                catch { scanned = false; throw error }
            }
            return try body(transaction)
        }
    }

    func initialize(capacity: Int, io: CheckpointIO) {
        do {
            try view(io: io, initialize: true) { transaction in
                let plan = try victims(excluding: nil, incoming: 0, capacity: capacity)
                if !plan.isEmpty {
                    let ids = plan.map { $0.file.identity.session }
                    try verify(ids)
                    try transaction.apply(victims: ids) { marker in
                        try authority.commitEvictions(plan, marker: marker)
                    }
                    for id in ids { catalog[id] = nil }
                }
                for url in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                    where TerminalCheckpointStore.isOwnedStagingFilename(url.lastPathComponent)
                        && TerminalCheckpointStore.isRegularFile(atPath: url.path) {
                    try lock.withLock {
                        if !activeStagingNames.contains(url.lastPathComponent) {
                            try FileManager.default.removeItem(at: url)
                        }
                    }
                }
            }
        } catch { TerminalCheckpointStore.report("initialize", error) }
    }

    private func scan() throws {
        let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        var entries = [UUID: Entry]()
        for url in urls where url.pathExtension == Self.fileExtension {
            guard let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
                  url.lastPathComponent == fileURL(for: id).lastPathComponent,
                  TerminalCheckpointStore.isRegularFile(atPath: url.path) else { continue }
            let handle = try FileHandle(forReadingFrom: url)
            let prefix = try handle.read(upToCount: 10) ?? Data()
            try handle.close()
            if try quarantineIncompatible(prefix, url: url) { continue }
            do {
                let entry = try inspect(url, id: id)
                entries[id] = entry
            } catch let error as CocoaError where error.code == .fileReadCorruptFile {
                TerminalCheckpointStore.report("quarantined-metadata", error)
            }
        }
        for id in Set(catalog.keys).union(entries.keys) { try authority.observe(id, file: entries[id]?.file) }
        catalog = entries
    }

    func inspect(_ url: URL, id: UUID) throws -> Entry {
        var st = stat()
        try CheckpointIO.check(lstat(url.path, &st))
        guard st.st_mode & S_IFMT == S_IFREG,
              let metadata = try TerminalCheckpoint.decodeMetadataSummary(fromFileAt: url, sessionID: id,
                                                                            fileSize: Int(st.st_size)) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        // This is a disk label only. The verified hosting resolver must independently match it.
        guard let key = CheckpointIdentity(account: metadata.accountID, node: metadata.hostNodeID, session: id,
                                           hosting: metadata.ptySessionID == nil ? .inProcess : .localDaemon,
                                           pty: metadata.ptySessionID, target: .unspecified) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let digest = try CheckpointIO.digest(url)
        var hash = SHA256()
        hash.update(data: digest)
        hash.update(data: Data("\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec)".utf8))
        let version = Data(hash.finalize()).withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
        return Entry(file: CheckpointFile(identity: key, version: version), bytes: Int(st.st_size),
                     modified: st.st_mtimespec, digest: digest)
    }

    func victims(excluding id: UUID?, incoming: Int, capacity: Int) throws -> [CheckpointEviction] {
        guard incoming <= capacity else { throw TerminalCheckpointStoreError.capacityExceeded }
        let candidates = catalog.values.filter { $0.id != id }.sorted(by: Entry.older)
        var excess = candidates.reduce(incoming) { $0 + $1.bytes } - capacity
        var result = [CheckpointEviction]()
        for entry in candidates where excess > 0 {
            guard !isBlocked(entry.file.identity.account), let item = authority.eviction(entry.file) else { continue }
            result.append(item)
            excess -= entry.bytes
        }
        guard excess <= 0 else { throw TerminalCheckpointStoreError.capacityExceeded }
        return result
    }

    func verify(_ ids: [UUID]) throws {
        for id in ids {
            let url = fileURL(for: id)
            let observed = try CheckpointIO.exists(url) ? inspect(url, id: id).file : nil
            guard observed == catalog[id]?.file else {
                scanned = false
                throw TerminalCheckpointStoreError.staleWrite
            }
        }
    }

    func save(_ stage: URL, permit: AirTTYCheckpointSavePermit, capacity: Int, io: CheckpointIO) throws {
        try view(io: io) { transaction in
            let key = permit.grant.binding.identity
            let id = key.session
            guard !isBlocked(key.account), authority.isCurrent(permit),
                  permit.grant.expected == catalog[id]?.file else { throw TerminalCheckpointStoreError.staleWrite }
            if let latest = catalog.values.max(by: Entry.older)?.modified {
                var st = stat()
                try CheckpointIO.check(lstat(stage.path, &st))
                if (latest.tv_sec, latest.tv_nsec) >= (st.st_mtimespec.tv_sec, st.st_mtimespec.tv_nsec) {
                    var time = latest
                    time.tv_nsec += 1000
                    if time.tv_nsec >= 1_000_000_000 { time.tv_nsec -= 1_000_000_000; time.tv_sec += 1 }
                    try CheckpointIO.check(utimensat(AT_FDCWD, stage.path, [time, time], 0))
                }
            }
            try CheckpointIO.sync(stage)
            let entry = try inspect(stage, id: id)
            guard entry.file.identity == key else { throw TerminalCheckpointStoreError.staleWrite }
            let plan = try victims(excluding: id, incoming: entry.bytes, capacity: capacity)
            let ids = plan.map { $0.file.identity.session }
            try verify([id] + ids)
            try transaction.apply(target: id, stage: stage, victims: ids) { marker in
                try authority.commitSave(permit, file: entry.file, evicting: plan, switchMarker: marker)
            }
            for victim in ids { catalog[victim] = nil }
            catalog[id] = entry
        }
    }

    // Incompatible envelopes cannot attest an owner. Isolate without destroying the bytes.
    private func quarantineIncompatible(_ data: Data, url: URL) throws -> Bool {
        guard TerminalCheckpoint.hasIncompatibleVersionHeader(data) else { return false }
        let isolated = directory.appendingPathComponent(".incompatible-" + UUID().uuidString)
        try CheckpointIO.check(Darwin.rename(url.path, isolated.path))
        try CheckpointIO.sync(directory, directory: true)
        scanned = false
        return true
    }

    func read(_ entry: Entry) throws -> TerminalCheckpoint? {
        guard !isBlocked(entry.file.identity.account) else { return nil }
        let url = fileURL(for: entry.id)
        guard TerminalCheckpointStore.isRegularFile(atPath: url.path) else { return nil }
        let bytes = try Data(contentsOf: url)
        if try quarantineIncompatible(bytes, url: url) { return nil }
        var info = stat()
        try CheckpointIO.check(lstat(url.path, &info))
        guard info.st_mtimespec.tv_sec == entry.modified.tv_sec,
              info.st_mtimespec.tv_nsec == entry.modified.tv_nsec,
              Data(SHA256.hash(data: bytes)) == entry.digest else {
            scanned = false
            return nil
        }
        return try TerminalCheckpoint.decode(bytes, sessionID: entry.id)
    }
}

extension TerminalCheckpointAuthority {
    /// A directory read is not a Core binding. It can never authorize a write or start.
    /// Issues a read grant bound to the committed full identity `(account, hostNodeID, session, host)`
    /// under fence, slot, version, quarantine, and pending-removal validation.
    func readGrant(login: CheckpointLogin, hostNodeID: String?, file: CheckpointFile) -> CheckpointGrant? {
        lock.withLock {
            let key = file.identity
            guard liveLocked(login),
                  quarantine[key.account] == nil,
                  key.account == login.account,
                  !key.node.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  hostNodeID == nil || key.node == hostNodeID,
                  pending[key] == nil,
                  let slot = slots[key.session],
                  slot.file == file,
                  let order = nextLocked() else { return nil }
            return CheckpointGrant(.init(login: login, identity: key, serial: order),
                                   fence: fences[key] ?? 0, slot: slot.version,
                                   expected: file, operation: .publish, order: order)
        }
    }

    func isValidRead(_ grant: CheckpointGrant) -> Bool {
        lock.withLock { validReadLocked(grant) }
    }

    func consumeGrant(_ grant: CheckpointGrant) {
        lock.withLock { grant.consumed = true }
    }

    func validReadLocked(_ grant: CheckpointGrant) -> Bool {
        let key = grant.binding.identity
        return liveLocked(grant.binding.login) && !grant.consumed && grant.operation == .publish &&
            grant.fence == fences[key, default: 0] && slots[key.session]?.version == grant.slot &&
            slots[key.session]?.file == grant.expected && pending[key] == nil
    }
}
