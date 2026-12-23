// P2-00 §6.2. Directory-coordinated atomic checkpoint store with capacity eviction,
// display protection, late-write invalidation, and file security attributes.
import Darwin
import CryptoKit
import Foundation
import OSLog

public struct AirTTYCheckpointRead: Sendable {
    let value: TerminalCheckpoint
    let file: CheckpointFile
    let grant: CheckpointGrant
    let authority: TerminalCheckpointAuthority

    /// Restore may narrow a read into a verified Core binding, never refresh its version or fence.
    func restorationGrant(for binding: CheckpointBinding) -> CheckpointGrant? {
        authority.lock.withLock {
            guard authority.validReadLocked(grant), binding.identity == file.identity,
                  binding.login == grant.binding.login, authority.sessionLocked(binding) != nil else { return nil }
            grant.consumed = true
            return CheckpointGrant(binding, fence: grant.fence, slot: grant.slot, expected: file,
                                   operation: .publish, order: grant.order)
        }
    }

    public var checkpoint: TerminalCheckpoint? {
        authority.lock.withLock { authority.validReadLocked(grant) ? value : nil }
    }
}

public actor TerminalCheckpointStore {
    private static let logger = Logger(subsystem: "com.airtty", category: "terminal-checkpoints")

    private let directory: URL
    private let effectiveCapacity: Int
    nonisolated let coordinator: TerminalCheckpointCoordinator
    private let writeState: @Sendable (FileHandle, Data) throws -> Void
    nonisolated let io: CheckpointIO
    nonisolated var authority: TerminalCheckpointAuthority { coordinator.authority }
    private let beforeCommit: (@Sendable (TerminalCheckpoint, AirTTYCheckpointSavePermit) async -> Void)?
    private let beforeRemoveIfMatching: (@Sendable () async -> Void)?

    /// The authenticated platform captures this once at sign-in, before scheduling session work.
    public nonisolated func signIn(account: String) -> CheckpointLogin? {
        authority.signIn(account: account)
    }

    public nonisolated func access(for context: TerminalCheckpointContext) -> AirTTYCheckpointAccess? {
        authority.access(context)
    }

    public init(directory: URL, capacity: Int = 256 << 20) {
        self.init(
            directory: directory,
            capacity: capacity,
            writeState: nil,
            renameFile: nil,
            removeFile: nil,
            beforeCommit: nil,
            beforeRemoveIfMatching: nil
        )
    }

    init(
        directory: URL,
        capacity: Int = 256 << 20,
        writeState: (@Sendable (FileHandle, Data) throws -> Void)? = nil,
        renameFile: (@Sendable (String, String) -> Int32)? = nil,
        removeFile: (@Sendable (URL) throws -> Void)? = nil,
        beforeCommit: (@Sendable (TerminalCheckpoint, AirTTYCheckpointSavePermit) async -> Void)? = nil,
        beforeRemoveIfMatching: (@Sendable () async -> Void)? = nil,
        step: @escaping @Sendable (CheckpointStep) throws -> Void = { _ in }
    ) {
        self.directory = directory
        self.effectiveCapacity = max(0, capacity)
        let sharedCoordinator = TerminalCheckpointCoordinator.shared(for: directory)
        self.coordinator = sharedCoordinator
        let effectiveRemoveFile: @Sendable (URL) throws -> Void = removeFile ?? { try FileManager.default.removeItem(at: $0) }
        self.writeState = writeState ?? { try $0.write(contentsOf: $1) }
        self.io = CheckpointIO(step: step, rename: renameFile ?? { Darwin.rename($0, $1) }, remove: effectiveRemoveFile)
        self.beforeCommit = beforeCommit
        self.beforeRemoveIfMatching = beforeRemoveIfMatching
        sharedCoordinator.initialize(capacity: self.effectiveCapacity, io: self.io)
    }

    public func save(_ checkpoint: TerminalCheckpoint, using permit: AirTTYCheckpointSavePermit) async throws {
        let key = permit.grant.binding.identity
        guard authority.permitsSave(permit, serverID: checkpoint.serverID),
              key.session == checkpoint.sessionID,
              key.account == checkpoint.accountID, key.node == checkpoint.hostNodeID else {
            throw TerminalCheckpointStoreError.staleWrite
        }
        defer { authority.lock.withLock { permit.grant.consumed = true } }
        let header = try checkpoint.header()
        let name = ".\(UUID().uuidString).tmp"
        let url = directory.appendingPathComponent(name)
        try coordinator.view(io: io) { _ in
            _ = coordinator.lock.withLock { coordinator.activeStagingNames.insert(name) }
        }
        defer {
            Self.deleteStagingFile(url)
            _ = coordinator.lock.withLock { coordinator.activeStagingNames.remove(name) }
        }
        try CheckpointIO.write(header, to: url)
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try writeState(handle, checkpoint.state)
        try io.step(.stageSync)
        try handle.synchronize()
        try handle.close()
        guard try CheckpointIO.digest(url) == Self.digest(header, checkpoint.state) else { throw POSIXError(.EIO) }
        if let beforeCommit { await beforeCommit(checkpoint, permit) }
        try coordinator.save(url, permit: permit, capacity: effectiveCapacity, io: io)
    }

    private static func digest(_ header: Data, _ state: Data) -> Data {
        var hash = SHA256()
        hash.update(data: header)
        hash.update(data: state)
        return Data(hash.finalize())
    }

    func rescanForRemoval() throws { try coordinator.view(io: io) { _ in } }

    public func remove(sessionID: UUID, using permit: AirTTYCheckpointRemovalPermit) async throws {
        guard permit.request.binding.identity.session == sessionID,
              permit.request.operation == .remove || permit.request.operation == .forget else { throw TerminalCheckpointStoreError.staleWrite }
        _ = try coordinator.remove(permit, io: io)
    }

    func removeCorrupt(using permit: AirTTYCheckpointRemovalPermit) throws -> AirTTYTerminalStartPermit? {
        guard case .corrupt = permit.request.operation else { throw TerminalCheckpointStoreError.staleWrite }
        defer { authority.releaseCorruptAttempt(permit) }
        return try coordinator.remove(permit, io: io)
    }

    public func removeAll(for login: CheckpointLogin) async throws {
        try coordinator.removeAll(for: login, io: io)
    }

    /// Local history only. The platform detaches its connections without killing the host PTY.
    public func removeAll(accountID: String, serverID: String) async throws {
        guard !serverID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let login = authority.lock.withLock({ authority.accounts[accountID] }) else {
            throw TerminalCheckpointStoreError.staleWrite
        }
        // Close registration to late attachments before retiring the existing bindings.
        coordinator.lock.withLock {
            for (id, controller) in coordinator.controllers
                where controller.access?.login == login && controller.access?.context.serverID == serverID {
                coordinator.controllers[id]?.forgotten = true
            }
        }
        try authority.revokeWrites(for: login, serverID: serverID)

        try coordinator.view(io: io) { transaction in
            guard authority.isCurrent(login) else { throw TerminalCheckpointStoreError.staleWrite }
            var plan: [CheckpointEviction] = []
            for entry in coordinator.catalog.values where entry.file.identity.account == accountID {
                guard let metadata = try TerminalCheckpoint.decodeMetadataSummary(
                    fromFileAt: coordinator.fileURL(for: entry.id), sessionID: entry.id, fileSize: entry.bytes
                ) else { throw TerminalCheckpointStoreError.invalidCheckpoint }
                guard metadata.serverID == serverID else { continue }
                guard let permit = authority.eviction(entry.file) else { throw TerminalCheckpointStoreError.staleWrite }
                plan.append(permit)
            }
            guard !plan.isEmpty else { return }
            let ids = plan.map { $0.file.identity.session }
            try coordinator.verify(ids)
            // Reuse the catalog's atomic eviction commit. Only the prepared marker rename
            // crosses the final authority check, so a stale version rolls back the whole batch.
            try transaction.apply(victims: ids) { marker in
                try authority.commitEvictions(plan, marker: marker)
            }
            for id in ids { coordinator.catalog[id] = nil }
        }
    }

    public func load(sessionID: UUID, using access: AirTTYCheckpointAccess) async throws -> AirTTYCheckpointRead? {
        try reads(sessionID, using: access).first
    }

    public func all(using access: AirTTYCheckpointAccess) async throws -> [AirTTYCheckpointRead] {
        try reads(nil, using: access)
    }

    public func all(for login: CheckpointLogin) async throws -> [AirTTYCheckpointRead] {
        try reads(nil, login: login, hostNodeID: nil)
    }

    private func reads(_ id: UUID?, using access: AirTTYCheckpointAccess) throws -> [AirTTYCheckpointRead] {
        guard authority.isCurrent(access) else { throw TerminalCheckpointStoreError.staleWrite }
        return try reads(id, login: access.login, hostNodeID: access.context.hostNodeID)
    }

    private func reads(_ id: UUID?, login: CheckpointLogin, hostNodeID: String?) throws -> [AirTTYCheckpointRead] {
        guard authority.isCurrent(login) else { throw TerminalCheckpointStoreError.staleWrite }
        return try coordinator.view(io: io) { _ in
            let entries = coordinator.catalog.values.sorted(by: TerminalCheckpointCoordinator.Entry.older).reversed()
            var results: [AirTTYCheckpointRead] = []
            for entry in entries {
                guard id == nil || id == entry.id else { continue }
                guard let grant = authority.readGrant(login: login, hostNodeID: hostNodeID, file: entry.file) else {
                    continue
                }
                guard let value = try coordinator.read(entry), authority.isValidRead(grant) else {
                    authority.consumeGrant(grant)
                    continue
                }
                results.append(AirTTYCheckpointRead(value: value, file: entry.file, grant: grant, authority: authority))
            }
            guard authority.isCurrent(login) else { throw TerminalCheckpointStoreError.staleWrite }
            return results
        }
    }

    nonisolated func controllerSnapshot(id: UUID) -> TerminalCheckpointControllerSnapshot {
        coordinator.controllerSnapshot(id: id)
    }

    nonisolated func invalidateController(id: UUID, forgotten: Bool, historyOnly: Bool, shutdown: Bool) {
        coordinator.invalidateController(id: id, forgotten: forgotten, historyOnly: historyOnly, shutdown: shutdown)
    }

    func removeCorrupt(_ read: CheckpointGrant, fallback: AirTTYTerminalOpenIntent) async throws -> AirTTYTerminalStartPermit? {
        await beforeRemoveIfMatching?()
        guard let permit = authority.cleanCorrupt(read, fallback: fallback) else {
            throw TerminalCheckpointStoreError.staleWrite
        }
        return try removeCorrupt(using: permit)
    }

    static func isRegularFile(atPath path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG
    }

    static func isOwnedStagingFilename(_ name: String) -> Bool {
        guard name.count == 41, name.hasPrefix("."), name.hasSuffix(".tmp") else {
            return false
        }
        let stem = name.dropFirst(1).dropLast(4)
        return stem.count == 36 && UUID(uuidString: String(stem)) != nil
    }

    static func deleteStagingFile(_ url: URL) {
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            if !isNotFoundError(error) {
                report("remove-staging", error)
            }
        }
    }

    static func isNotFoundError(_ error: Error) -> Bool {
        if let cocoa = error as? CocoaError,
           cocoa.code == .fileNoSuchFile || cocoa.code == .fileReadNoSuchFile {
            return true
        }
        if let posix = error as? POSIXError, posix.code == .ENOENT {
            return true
        }
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain,
           nsError.code == NSFileNoSuchFileError || nsError.code == NSFileReadNoSuchFileError {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain, nsError.code == Int(ENOENT) {
            return true
        }
        return false
    }

    static func report(_ operation: String, _ error: Error) {
        // Never log paths, identifiers, accounts, hosts, or terminal content.
        logger.error("Checkpoint \(operation, privacy: .public) failed, code \((error as NSError).code)")
    }

}
