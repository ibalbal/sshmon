import SSHMonShared
import CryptoKit
import Foundation
import Observation
import SSHMonCore

/// Account-scoped vault and sync coordinator. Authentication owners must call `configure`
/// on logout/account changes and supply a transport with credentials fixed to that session.
/// Legacy unscoped commands are deliberately never imported into an authenticated account.
@MainActor
@Observable
final class SnippetMeshSyncService {
    struct SyncedEntry: Codable, Equatable {
        let fingerprint: String
        let version: Int64
        init(_ item: SnippetSyncItem) {
            fingerprint = "\(item.updatedAtUnixMs):\(item.canonicalSHA256())"
            version = item.version
        }
    }

    private(set) var store: TerminalSnippetStore
    private(set) var accountID: String?
    private(set) var isSyncing = false
    private(set) var lastSyncAt: Date?
    private(set) var lastError: String?
    private(set) var lastConflictCount = 0
    private(set) var lastPushedCount = 0
    private(set) var tombstones: [SnippetSyncTombstone] = []
    private(set) var lastServerCursorUnixMs: Int64?

    @ObservationIgnored private var transport: any SnippetSyncTransport
    @ObservationIgnored private let defaults: AirTTYPreferences
    @ObservationIgnored private let nowUnixMs: @Sendable () -> Int64
    @ObservationIgnored private var prefix: String
    @ObservationIgnored private var syncedState: [String: SyncedEntry] = [:]
    @ObservationIgnored private var inFlight: Task<Bool, Never>?
    @ObservationIgnored private var generation: UInt64 = 0

    init(
        accountID: String,
        transport: any SnippetSyncTransport,
        defaults: AirTTYPreferences,
        nowUnixMs: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
    ) {
        self.defaults = defaults
        self.transport = transport
        self.nowUnixMs = nowUnixMs
        self.accountID = accountID
        prefix = Self.prefix(for: accountID)
        store = TerminalSnippetStore(defaults: defaults, storageKey: prefix + "snippets", seedDefaultsIfEmpty: false)
        loadState()
    }

    /// Also invalidates suspended completions when the same account reauthenticates.
    func configure(accountID: String?, transport: any SnippetSyncTransport) {
        generation &+= 1
        inFlight?.cancel()
        inFlight = nil
        isSyncing = false
        self.accountID = accountID
        self.transport = transport
        prefix = Self.prefix(for: accountID)
        store = TerminalSnippetStore(defaults: defaults, storageKey: prefix + "snippets", seedDefaultsIfEmpty: false)
        loadState()
        lastError = nil
        lastSyncAt = nil
        lastConflictCount = 0
        lastPushedCount = 0
    }

    private static func prefix(for accountID: String?) -> String {
        let digest = SHA256.hash(data: Data((accountID ?? "").utf8)).map { String(format: "%02x", $0) }.joined()
        return "airtty.snippets.account.\(digest)."
    }

    private func loadState() {
        let decoder = JSONDecoder()
        tombstones = defaults.data(forKey: prefix + "tombstones")
            .flatMap { try? decoder.decode([SnippetSyncTombstone].self, from: $0) } ?? []
        syncedState = defaults.data(forKey: prefix + "syncedState")
            .flatMap { try? decoder.decode([String: SyncedEntry].self, from: $0) } ?? [:]
        lastServerCursorUnixMs = (defaults.object(forKey: prefix + "cursor") as? NSNumber)?.int64Value
    }

    func recordLocalDeletion(id: UUID) {
        let key = id.uuidString.lowercased()
        tombstones.removeAll { $0.id == key }
        tombstones.append(SnippetSyncTombstone(id: key, version: (syncedState[key]?.version ?? 0) + 1,
                                             deletedAtUnixMs: nowUnixMs()))
        persistState()
    }

    @discardableResult
    func sync() async -> Bool {
        guard let accountID, !accountID.isEmpty else { return false }
        if let inFlight { return await inFlight.value }
        let gen = generation
        let task = Task { @MainActor [weak self] in
            guard let self else { return false }
            return await self.performSync(generation: gen)
        }
        inFlight = task
        let result = await task.value
        if gen == generation { inFlight = nil }
        return result
    }

    private func localItems() -> [SnippetSyncItem] {
        store.snippets.filter { !$0.isBuiltIn }.map { snippet in
            var item = SnippetSyncItem(from: snippet)
            if let synced = syncedState[item.id] {
                let same = synced.fingerprint == SyncedEntry(item).fingerprint
                item.version = synced.version + (same ? 0 : 1)
            }
            return item
        }
    }

    private func performSync(generation gen: UInt64) async -> Bool {
        guard gen == generation else { return false }
        isSyncing = true
        defer { if gen == generation { isSyncing = false } }
        // Capture the transport and identity before any await. No credential provider may
        // silently retarget either HTTP request to a different logged-in account.
        let transport = self.transport
        let now = nowUnixMs()
        let snapshot = store.snippets
        let local = localItems()
        let ids = Set(local.map(\.id))
        for (id, entry) in syncedState where !ids.contains(id) && !tombstones.contains(where: { $0.id == id }) {
            tombstones.append(SnippetSyncTombstone(id: id, version: entry.version + 1, deletedAtUnixMs: now))
        }
        persistState()
        let initialTombs = tombstones
        do {
            let cursor = lastServerCursorUnixMs
            let remote = try await transport.fetchSnippets(sinceUnixMs: cursor)
            guard gen == generation, !Task.isCancelled else { return false }
            var merged = SnippetSyncEngine.merge(local: local, localTombstones: initialTombs,
                remote: remote.items, remoteTombstones: remote.tombstones, nowUnixMs: now)
            let dirty = merged.items.filter { item in
                !remote.items.contains(item) && syncedState[item.id] != SyncedEntry(item)
            }
            let dirtyTombs = merged.tombstones.filter { !remote.tombstones.contains($0) }
            let batches = try SnippetSyncBatching.requests(items: dirty, tombstones: dirtyTombs, cursor: cursor)
            var echoes = Set(remote.items)
            var serverTime = remote.serverTimeUnixMs
            var pushed = 0
            var conflicts = merged.conflictCount
            for batch in batches {
                let response = try await transport.pushSnippets(batch)
                guard gen == generation, !Task.isCancelled else { return false }
                echoes.formUnion(response.items)
                merged = SnippetSyncEngine.merge(local: merged.items, localTombstones: merged.tombstones,
                    remote: response.items, remoteTombstones: response.tombstones, nowUnixMs: now)
                conflicts += merged.conflictCount
                serverTime = response.serverTimeUnixMs
                pushed += batch.items.count + batch.tombstones.count
            }
            // Local edits made during either await always remain dirty for the next pass.
            let reconciled = reconcile(merged, snapshot: snapshot, initialTombs: initialTombs)
            let next = reconciled.items
            var nextState: [String: SyncedEntry] = [:]
            for item in next {
                if !reconciled.changedIDs.contains(item.id), echoes.contains(item) { nextState[item.id] = SyncedEntry(item) }
                else if let old = syncedState[item.id] { nextState[item.id] = old }
            }
            applyToStore(next)
            syncedState = nextState
            tombstones = SnippetSyncEngine.pruneTombstones(reconciled.tombstones, nowUnixMs: now)
            lastServerCursorUnixMs = serverTime
            lastPushedCount = pushed
            lastConflictCount = conflicts
            lastSyncAt = Date()
            lastError = nil
            persistState()
            return true
        } catch {
            guard gen == generation else { return false }
            // Never restore an old snapshot of tombstones on error.
            persistState()
            lastError = (error as? LocalizedError)?.errorDescription ?? "Snippet sync failed."
            return false
        }
    }

    private func reconcile(_ merged: SnippetSyncMergeResult, snapshot: [TerminalSnippet],
                           initialTombs: [SnippetSyncTombstone])
        -> (items: [SnippetSyncItem], tombstones: [SnippetSyncTombstone], changedIDs: Set<String>) {
        let before = Dictionary(uniqueKeysWithValues: snapshot.filter { !$0.isBuiltIn }.map { ($0.id, $0) })
        let current = Dictionary(uniqueKeysWithValues: store.snippets.filter { !$0.isBuiltIn }.map { ($0.id, $0) })
        let changed = Set(before.keys).union(current.keys).filter { before[$0] != current[$0] }
        let changedIDs = Set(changed.map { $0.uuidString.lowercased() })
        var items = merged.items.filter { !changedIDs.contains($0.id) }
        var tombs = merged.tombstones
        for id in changed {
            let key = id.uuidString.lowercased()
            tombs.removeAll { $0.id == key }
            if let snippet = current[id] {
                items.append(SnippetSyncItem(from: snippet, version: (syncedState[key]?.version ?? 0) + 1))
            } else {
                let remoteTime = merged.items.first { $0.id == key }?.updatedAtUnixMs ?? 0
                tombs.append(SnippetSyncTombstone(id: key, version: (syncedState[key]?.version ?? 0) + 1,
                                                deletedAtUnixMs: max(nowUnixMs(), remoteTime)))
            }
        }
        // Explicit deletion records made during the pass must also survive, even if the
        // caller removed the snippet before this pass took its snapshot.
        for tomb in tombstones where !initialTombs.contains(tomb) {
            tombs.removeAll { $0.id == tomb.id }
            tombs.append(tomb)
            items.removeAll { $0.id == tomb.id }
        }
        return (items, tombs, changedIDs)
    }

    private func applyToStore(_ merged: [SnippetSyncItem]) {
        let current = store.snippets
        let winners = merged.filter { !$0.isBuiltIn }.compactMap { $0.toTerminalSnippet() }
        let byID = Dictionary(winners.map { ($0.id, $0) }, uniquingKeysWith: { lhs, _ in lhs })
        let currentIDs = Set(current.map(\.id))
        var next = winners.filter { !currentIDs.contains($0.id) }
        next += current.compactMap { $0.isBuiltIn ? $0 : byID[$0.id] }
        guard next != current, let data = try? SnippetSyncEngine.encodeLegacySnippets(next) else { return }
        defaults.set(data, forKey: prefix + "snippets")
        store.reload()
        NotificationCenter.default.post(name: TerminalSnippetStore.didChangeNotification, object: store)
    }

    private func persistState() {
        if let data = try? JSONEncoder().encode(tombstones) { defaults.set(data, forKey: prefix + "tombstones") }
        if let data = try? JSONEncoder().encode(syncedState) { defaults.set(data, forKey: prefix + "syncedState") }
        if let cursor = lastServerCursorUnixMs { defaults.set(NSNumber(value: cursor), forKey: prefix + "cursor") }
    }
}
