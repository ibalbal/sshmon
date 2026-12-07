import Foundation
import Observation
import os
import SSHMonCore

/// Cross-device snippet mesh sync: pulls the server delta, LWW-merges via `SnippetSyncEngine.merge`,
/// pushes the merged set, and applies the result to `TerminalSnippetStore` without touching timestamps.
/// Tombstones + `lastServerCursorUnixMs` persist per account in an owner-only (`0o600`) file cleared on logout.
/// Never logs snippet titles or command content (counts only); offline usage is never blocked.
@MainActor
@Observable
final class MobileSnippetSyncService {
    struct PersistedState: Codable, Equatable, Sendable {
        var lastServerCursorUnixMs: Int64 = 0
        var tombstones: [SnippetSyncTombstone] = []
        var knownIDs: [String] = []
        var versions: [String: Int64] = [:]
    }

    struct SyncSummary: Equatable, Sendable {
        let pulled: Int
        let pushed: Int
        let acceptedCount: Int
        let conflictCount: Int
        let localCount: Int
    }

    static let shared = MobileSnippetSyncService()
    private static let logger = Logger(subsystem: "com.airtty.ios", category: "snippet-sync")

    private(set) var isSyncing = false
    private(set) var lastSyncedAt: Date?
    private(set) var lastSummary: SyncSummary?
    private(set) var lastErrorMessage: String?

    @ObservationIgnored private let store: TerminalSnippetStore
    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private let storageKey: String
    @ObservationIgnored private let stateDirectory: URL
    @ObservationIgnored private var inFlight: Task<SyncSummary?, Never>?

    init(
        store: TerminalSnippetStore = .shared,
        defaults: UserDefaults? = .standard,
        storageKey: String = TerminalSnippetStore.defaultStorageKey,
        stateDirectory: URL = MobileSecureJSONFile.applicationSupportDirectory(named: "SnippetSync")
    ) {
        self.store = store
        self.defaults = defaults
        self.storageKey = storageKey
        self.stateDirectory = stateDirectory
    }

    static func accountKey(for bundle: MobileAuthBundle) -> String {
        "\(bundle.serverUrl.lowercased())|\(bundle.user.id)"
    }

    /// Signed-in entry point for settings / snippet sheet sync buttons; silently no-ops when logged out.
    @discardableResult
    func syncNow(authBundle: MobileAuthBundle?, apiClient: MobileServerAPIClient) async -> SyncSummary? {
        guard let authBundle, !authBundle.accessToken.isEmpty else { return nil }
        let transport = MobileServerSnippetSyncTransport(
            apiClient: apiClient,
            serverURL: authBundle.serverUrl,
            accessToken: authBundle.accessToken
        )
        return await sync(accountKey: Self.accountKey(for: authBundle), transport: transport)
    }

    /// Concurrent callers join the in-flight round instead of racing two merges.
    @discardableResult
    func sync(
        accountKey: String,
        transport: any MobileSnippetSyncTransport,
        nowUnixMs: @escaping @Sendable () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1000).rounded()) }
    ) async -> SyncSummary? {
        if let inFlight { return await inFlight.value }
        let task = Task { [weak self] () -> SyncSummary? in
            guard let self else { return nil }
            return await self.performSync(accountKey: accountKey, transport: transport, nowUnixMs: nowUnixMs)
        }
        inFlight = task
        isSyncing = true
        let result = await task.value
        inFlight = nil
        isSyncing = false
        return result
    }

    /// Wipes persisted tombstones / cursors for every account (called from `logout()`).
    func clearForLogout() {
        inFlight?.cancel()
        try? FileManager.default.removeItem(at: stateDirectory)
        lastSyncedAt = nil
        lastSummary = nil
        lastErrorMessage = nil
    }

    // MARK: - Round

    private func performSync(
        accountKey: String,
        transport: any MobileSnippetSyncTransport,
        nowUnixMs: @Sendable () -> Int64
    ) async -> SyncSummary? {
        var state = loadState(accountKey: accountKey)
        let now = nowUnixMs()
        let localItems = store.snippets.map { snippet in
            let id = snippet.id.uuidString.lowercased()
            return SnippetSyncItem(from: snippet, version: state.versions[id] ?? 1)
        }
        let localIDs = Set(localItems.map(\.id))
        var tombstones = state.tombstones
        let tombstoned = Set(tombstones.map(\.id))
        for id in state.knownIDs where !localIDs.contains(id) && !tombstoned.contains(id) {
            let nextVersion = (state.versions[id] ?? 0) + 1
            tombstones.append(SnippetSyncTombstone(id: id, version: nextVersion, deletedAtUnixMs: now))
        }
        let cursor = state.lastServerCursorUnixMs > 0 ? state.lastServerCursorUnixMs : nil

        do {
            let remote = try await transport.fetchSnippets(sinceUnixMs: cursor)
            var merged = SnippetSyncEngine.merge(
                local: localItems,
                localTombstones: tombstones,
                remote: remote.items,
                remoteTombstones: remote.tombstones,
                nowUnixMs: now
            )
            var serverTime = remote.serverTimeUnixMs
            var accepted = 0
            var conflicts = merged.conflictCount
            let batch = SnippetSyncEngine.maxBatchSize
            let itemChunks = Self.chunk(merged.items, size: batch)
            let tombChunks = Self.chunk(merged.tombstones, size: batch)
            let roundCount = max(1, max(itemChunks.count, tombChunks.count))
            for index in 0..<roundCount {
                try Task.checkCancellation()
                let request = SnippetSyncRequest(
                    items: index < itemChunks.count ? itemChunks[index] : [],
                    tombstones: index < tombChunks.count ? tombChunks[index] : [],
                    sinceUnixMs: cursor
                )
                let response = try await transport.pushSnippets(request)
                accepted += response.acceptedCount ?? 0
                conflicts += response.conflictCount ?? 0
                serverTime = max(serverTime, response.serverTimeUnixMs)
                merged = SnippetSyncEngine.merge(
                    local: merged.items,
                    localTombstones: merged.tombstones,
                    remote: response.items,
                    remoteTombstones: response.tombstones,
                    nowUnixMs: now
                )
            }
            try Task.checkCancellation()
            let applied = apply(merged.items)
            state.lastServerCursorUnixMs = max(state.lastServerCursorUnixMs, serverTime)
            state.tombstones = merged.tombstones
            state.knownIDs = applied.sorted()
            state.versions = Dictionary(merged.items.map { ($0.id, $0.version) }, uniquingKeysWith: { max($0, $1) })
            saveState(state, accountKey: accountKey)

            let summary = SyncSummary(
                pulled: remote.items.count + remote.tombstones.count,
                pushed: merged.items.count,
                acceptedCount: accepted,
                conflictCount: conflicts,
                localCount: applied.count
            )
            lastSummary = summary
            lastSyncedAt = Date()
            lastErrorMessage = nil
            Self.logger.info("snippet sync ok items=\(summary.localCount, privacy: .public) conflicts=\(summary.conflictCount, privacy: .public)")
            return summary
        } catch {
            if !(error is CancellationError) {
                lastErrorMessage = (error as? LocalizedError)?.errorDescription ?? String(localized: "同步失败，请稍后重试")
            }
            Self.logger.error("snippet sync failed kind=\(String(describing: type(of: error)), privacy: .public)")
            return nil
        }
    }

    /// Writes merged snippets through the legacy `TerminalSnippetStore` JSON (preserving server timestamps)
    /// and reloads; returns the ids that are now present locally.
    private func apply(_ items: [SnippetSyncItem]) -> Set<String> {
        let currentOrder = store.snippets.map(\.id)
        let converted = items.compactMap { $0.toTerminalSnippet() }
        let byID = Dictionary(converted.map { ($0.id, $0) }, uniquingKeysWith: { lhs, _ in lhs })
        var ordered = currentOrder.compactMap { byID[$0] }
        let existing = Set(currentOrder)
        ordered.insert(contentsOf: converted.filter { !existing.contains($0.id) }, at: 0)
        if ordered != store.snippets, let data = try? SnippetSyncEngine.encodeLegacySnippets(ordered) {
            defaults?.set(data, forKey: storageKey)
            store.reload()
            NotificationCenter.default.post(name: TerminalSnippetStore.didChangeNotification, object: store)
        }
        return Set(store.snippets.map { $0.id.uuidString.lowercased() })
    }

    private static func chunk<T>(_ array: [T], size: Int) -> [[T]] {
        guard !array.isEmpty, size > 0 else { return [] }
        return stride(from: 0, to: array.count, by: size).map { Array(array[$0..<min($0 + size, array.count)]) }
    }

    // MARK: - State File

    private func stateURL(accountKey: String) -> URL {
        stateDirectory.appendingPathComponent("\(MobileSecureJSONFile.stableFileStem(accountKey)).json")
    }

    func loadState(accountKey: String) -> PersistedState {
        guard let data = MobileSecureJSONFile.read(stateURL(accountKey: accountKey)),
              let state = try? JSONDecoder().decode(PersistedState.self, from: data) else { return PersistedState() }
        return state
    }

    private func saveState(_ state: PersistedState, accountKey: String) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(state) else { return }
        try? MobileSecureJSONFile.write(data, to: stateURL(accountKey: accountKey))
    }
}
