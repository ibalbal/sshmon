import Foundation
import SSHMonCore
import SSHMonPersistence
import SSHMonShared

/// SQLite and filesystem setup always run on this background actor.
actor PersistenceBackend {
    private let directory: URL
    private let snapshotDirectory: URL
    private var history: HistoryStore?
    private var snapshots: AtomicSnapshotStore?
    private var lastMaintenance: Date?

    init(directory: URL, sharedDirectory: URL?) {
        self.directory = directory
        snapshotDirectory = sharedDirectory ?? directory.appendingPathComponent("Snapshots", isDirectory: true)
    }

    private func prepareHistory() async throws {
        if history == nil {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            history = try HistoryStore(url: directory.appendingPathComponent("history.sqlite3"))
        }
        let now = Date()
        if lastMaintenance.map({ now.timeIntervalSince($0) >= 60 || now < $0 }) ?? true {
            try await history?.cleanup(now: now)
            lastMaintenance = now
        }
    }

    private func prepareSnapshots() throws {
        if snapshots == nil {
            snapshots = try AtomicSnapshotStore(directory: snapshotDirectory)
        }
    }

    func write(samples: [BasicHistorySample], snapshots values: [HostSnapshot]) async throws {
        if !samples.isEmpty {
            try await prepareHistory()
            try await history?.append(samples: samples)
        }
        if !values.isEmpty {
            try prepareSnapshots()
            for value in values {
                try await snapshots?.write(value)
            }
        }
    }

    func query(hostID: UUID, since: Date, until: Date, resolution: HistoryResolution) async throws -> [BasicHistorySample] {
        try await prepareHistory()
        return try await history?.query(hostID: hostID, since: since, until: until, resolution: resolution) ?? []
    }

    func removeSnapshot(hostID: UUID) async throws {
        try prepareSnapshots()
        try await snapshots?.remove(hostID: hostID)
    }

    func maintain() async throws {
        try await prepareHistory()
    }

    func close() async throws {
        try await history?.close()
        history = nil
    }
}
