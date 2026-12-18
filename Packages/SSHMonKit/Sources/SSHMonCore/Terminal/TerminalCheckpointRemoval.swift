import CryptoKit
import Foundation

extension TerminalCheckpointCoordinator {
    private func tombstone(_ account: String) -> URL {
        let digest = SHA256.hash(data: Data(account.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(".revoked-" + digest)
    }

    func isBlocked(_ account: String) -> Bool {
        if authority.lock.withLock({ authority.quarantine[account] != nil }) { return true }
        do { return try CheckpointIO.exists(tombstone(account)) }
        catch { TerminalCheckpointStore.report("check-quarantine", error); return true }
    }

    func remove(_ permit: AirTTYCheckpointRemovalPermit, io: CheckpointIO) throws -> AirTTYTerminalStartPermit? {
        let request = permit.request
        let id = request.binding.identity.session
        do {
            return try view(io: io) { transaction in
                try verify([id])
                let current = catalog[id]?.file
                guard request.original != nil, current == request.original else {
                    return try authority.commitRemoval(permit, observed: current) { preconditionFailure() }
                }
                var fallback: AirTTYTerminalStartPermit?
                try transaction.apply(victims: [id]) { marker in
                    fallback = try authority.commitRemoval(permit, observed: current, switchMarker: marker)
                }
                catalog[id] = nil
                return fallback
            }
        } catch {
            authority.failRemoval(permit)
            throw error
        }
    }

    func removeAll(account: String, access: AirTTYCheckpointAccess, io: CheckpointIO) throws {
        guard access.login.account == account else { throw TerminalCheckpointStoreError.staleWrite }
        let retry = authority.lock.withLock { authority.quarantine[account] }
        guard let cleanup = retry ?? authority.revoke(access), cleanup.login == access.login else {
            throw TerminalCheckpointStoreError.staleWrite
        }
        let notify = lock.withLock {
            controllers.values.filter { $0.login == cleanup.login }.map(\.onAccountInvalidated)
        }
        for invalidate in notify { invalidate() }
        let marker = tombstone(account)
        try disk.withLock {
            try openDirectory()
            guard authority.lock.withLock({ authority.quarantine[account] == cleanup }) else {
                throw TerminalCheckpointStoreError.staleWrite
            }
            if try !CheckpointIO.exists(marker) {
                // A restart must not expand the original account cleanup to newly discovered files.
                let targets = catalog.values.filter { $0.file.identity.account == account }
                let versions = Dictionary(uniqueKeysWithValues: targets.map { ($0.id, $0.file.version) })
                try CheckpointIO.write(JSONEncoder().encode(versions), to: marker)
                try CheckpointIO.sync(directory, directory: true)
            }
        }
        try view(io: io, initialize: true) { transaction in
            let versions = try JSONDecoder().decode([UUID: UUID].self, from: Data(contentsOf: marker))
            let targets = catalog.values.filter { $0.file.identity.account == account }
            guard targets.allSatisfy({ versions[$0.id] == $0.file.version }) else {
                throw TerminalCheckpointStoreError.staleWrite
            }
            let ids = targets.map(\.id)
            try verify(ids)
            try transaction.apply(victims: ids) { marker in
                try authority.commitCleanup(cleanup, files: Set(ids), switchMarker: marker)
            }
            for id in ids { catalog[id] = nil }
            try FileManager.default.removeItem(at: marker)
            try CheckpointIO.sync(directory, directory: true)
        }
    }
}

/// Pin an inaccessible file without trusting its contents. Retry still requires a full
/// catalog scan and an exact account, node and PTY match.
struct CheckpointPhysicalVersion: Sendable, Equatable {
    let url: URL
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let seconds: Int
    let nanos: Int

    init?(_ url: URL) {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        self.url = url
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        seconds = info.st_mtimespec.tv_sec
        nanos = info.st_mtimespec.tv_nsec
    }

    func matchesCurrentFile() -> Bool { Self(url) == self }
}
