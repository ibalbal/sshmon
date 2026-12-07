import Foundation
import Observation
import os
import SSHMonCore

/// Cross-device snippet mesh sync: pulls the server delta, LWW-merges via `SnippetSyncEngine.merge`,
/// pushes the merged set, and applies the result to `TerminalSnippetStore` without touching timestamps.
/// Content, tombstones and cursors persist in isolated owner-only account vaults across logout.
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

    @ObservationIgnored private let journal: MobileSnippetAccountJournal
    @ObservationIgnored private var inFlight: Task<SyncSummary?, Never>?
    @ObservationIgnored private var inFlightAccount: String?
    @ObservationIgnored private var inFlightID: UUID?

    init(
        store: TerminalSnippetStore = .shared,
        defaults: UserDefaults? = .standard,
        storageKey: String = TerminalSnippetStore.defaultStorageKey,
        stateDirectory: URL = MobileSecureJSONFile.applicationSupportDirectory(named: "SnippetSync")
    ) {
        journal = MobileSnippetAccountJournal(store: store, defaults: defaults, storageKey: storageKey, directory: stateDirectory)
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
        while let previous = inFlight {
            if inFlightAccount == accountKey { return await previous.value }
            previous.cancel()
            _ = await previous.value
            // The owner of the old task performs cleanup before a new round is installed.
            if inFlight != nil { await Task.yield() }
        }
        let roundID = UUID()
        let task = Task { [weak self] () -> SyncSummary? in
            guard let self else { return nil }
            return await self.performSync(accountKey: accountKey, transport: transport, nowUnixMs: nowUnixMs)
        }
        inFlight = task
        inFlightID = roundID
        inFlightAccount = accountKey
        isSyncing = true
        let result = await task.value
        if inFlightID == roundID {
            inFlight = nil
            inFlightID = nil
            inFlightAccount = nil
            isSyncing = false
        }
        return result
    }

    /// Switches content before account UI becomes interactive. Local guest content stays local.
    func activateAccount(_ accountKey: String, importLocalSnippets: Bool = false) {
        if journal.owner != accountKey { inFlight?.cancel() }
        do { try journal.activate(accountKey, importLocalSnippets: importLocalSnippets) }
        catch { lastErrorMessage = String(localized: "同步失败，请稍后重试") }
    }

    /// Explicit user-confirmed migration; ordinary login and sync never import guest commands.
    func importLocalSnippets(authBundle: MobileAuthBundle?) {
        guard let authBundle, !isSyncing else { return }
        do {
            try journal.activate(Self.accountKey(for: authBundle))
            try journal.importGuestSnippets()
            lastSummary = nil
            lastSyncedAt = nil
            lastErrorMessage = nil
        } catch { lastErrorMessage = String(localized: "同步失败，请稍后重试") }
    }

    /// Preserve account-owned tombstones/content, restore only the separate guest vault.
    func clearForLogout() {
        activateAccount("guest")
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
        do {
            try Task.checkCancellation()
            try journal.activate(accountKey)
            try journal.save()
            let state = journal.vault.state
            let generation = journal.generation
            let now = nowUnixMs()
            let localItems = journal.vault.snippets.map {
                SnippetSyncItem(from: $0, version: state.versions[$0.id.uuidString.lowercased()] ?? 1)
            }
            let cursor = state.lastServerCursorUnixMs > 0 ? state.lastServerCursorUnixMs : nil
            let remote = try await transport.fetchSnippets(sinceUnixMs: cursor)
            var merged = SnippetSyncEngine.merge(
                local: localItems,
                localTombstones: state.tombstones,
                remote: remote.items,
                remoteTombstones: remote.tombstones,
                nowUnixMs: now
            )
            var serverTime = remote.serverTimeUnixMs
            var accepted = 0
            var conflicts = merged.conflictCount
            let requests = try MobileSnippetSyncBatcher.requests(items: merged.items, tombstones: merged.tombstones, cursor: cursor)
            for request in requests {
                try Task.checkCancellation()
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
            guard journal.owner == accountKey else { throw CancellationError() }
            try journal.commit(items: merged.items, tombstones: merged.tombstones,
                               cursor: max(state.lastServerCursorUnixMs, serverTime), since: generation)

            let summary = SyncSummary(
                pulled: remote.items.count + remote.tombstones.count,
                pushed: merged.items.count,
                acceptedCount: accepted,
                conflictCount: conflicts,
                localCount: journal.vault.snippets.count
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

    func loadState(accountKey: String) -> PersistedState {
        journal.load(accountKey)?.state ?? PersistedState()
    }
}
