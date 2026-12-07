import Foundation
import Observation
import SSHMonCore

/// Wire transport for `GET /api/v1/snippets?sinceUnixMs=` and `PUT /api/v1/snippets/sync`.
protocol SnippetSyncTransport: Sendable {
    func fetchSnippets(sinceUnixMs: Int64?) async throws -> SnippetSyncResponse
    func pushSnippets(_ request: SnippetSyncRequest) async throws -> SnippetSyncResponse
}

enum SnippetSyncTransportError: Error, LocalizedError, Equatable, Sendable {
    case insecureBaseURL
    case httpStatus(Int)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .insecureBaseURL: return "Snippet sync requires an https:// (or loopback) base URL."
        case .httpStatus(let code): return "Snippet sync failed with HTTP \(code)."
        case .invalidResponse: return "Snippet sync returned an invalid response."
        }
    }
}

/// `URLSession` transport (injectable session + bearer token provider). Never logs payloads.
struct URLSessionSnippetSyncTransport: SnippetSyncTransport {
    let baseURL: URL
    let session: URLSession
    let tokenProvider: @Sendable () async -> String?

    init(baseURL: URL, session: URLSession = .shared, tokenProvider: @escaping @Sendable () async -> String? = { nil }) {
        self.baseURL = baseURL
        self.session = session
        self.tokenProvider = tokenProvider
    }

    static func isAllowedBaseURL(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased()
        if scheme == "https" { return url.host?.isEmpty == false }
        let host = url.host?.lowercased() ?? ""
        return scheme == "http" && (host == "127.0.0.1" || host == "localhost" || host == "::1")
    }

    func fetchSnippets(sinceUnixMs: Int64?) async throws -> SnippetSyncResponse {
        var components = URLComponents(url: endpoint("api/v1/snippets"), resolvingAgainstBaseURL: false)
        if let sinceUnixMs { components?.queryItems = [URLQueryItem(name: "sinceUnixMs", value: String(sinceUnixMs))] }
        guard let url = components?.url else { throw SnippetSyncTransportError.invalidResponse }
        return try await send(URLRequest(url: url), method: "GET", body: nil)
    }

    func pushSnippets(_ request: SnippetSyncRequest) async throws -> SnippetSyncResponse {
        let body = try JSONEncoder().encode(request)
        return try await send(URLRequest(url: endpoint("api/v1/snippets/sync")), method: "PUT", body: body)
    }

    private func endpoint(_ path: String) -> URL { baseURL.appendingPathComponent(path) }

    private func send(_ base: URLRequest, method: String, body: Data?) async throws -> SnippetSyncResponse {
        guard Self.isAllowedBaseURL(baseURL) else { throw SnippetSyncTransportError.insecureBaseURL }
        var request = base
        request.httpMethod = method
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let token = await tokenProvider(), !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw SnippetSyncTransportError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else { throw SnippetSyncTransportError.httpStatus(http.statusCode) }
        return try JSONDecoder().decode(SnippetSyncResponse.self, from: data)
    }
}

/// Pure `@Observable` cross-device snippet sync: bridges `TerminalSnippetStore` with the mesh
/// snippet API through `SnippetSyncEngine` LWW merge, persisting tombstones, the last server
/// cursor and per-item synced fingerprints under `airtty.snippets.sync.*`. Concurrent `sync()`
/// calls coalesce onto one in-flight pass. Snippet command content is never logged.
@MainActor
@Observable
final class SnippetMeshSyncService {
    static let defaultsPrefix = "airtty.snippets.sync."
    static let tombstonesKey = defaultsPrefix + "tombstones"
    static let cursorKey = defaultsPrefix + "lastServerCursorUnixMs"
    static let syncedStateKey = defaultsPrefix + "syncedState"

    struct SyncedEntry: Codable, Equatable, Sendable {
        var updatedAtUnixMs: Int64
        var version: Int64
    }

    private(set) var isSyncing = false
    private(set) var lastSyncAt: Date?
    private(set) var lastError: String?
    private(set) var lastConflictCount = 0
    private(set) var lastPushedCount = 0
    private(set) var tombstones: [SnippetSyncTombstone]
    private(set) var lastServerCursorUnixMs: Int64?

    @ObservationIgnored private let store: TerminalSnippetStore
    @ObservationIgnored private let transport: any SnippetSyncTransport
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let storageKey: String
    @ObservationIgnored private let nowUnixMs: @Sendable () -> Int64
    @ObservationIgnored private var syncedState: [String: SyncedEntry]
    @ObservationIgnored private var inFlight: Task<Bool, Never>?

    init(
        store: TerminalSnippetStore,
        transport: any SnippetSyncTransport,
        defaults: UserDefaults = .standard,
        storageKey: String = TerminalSnippetStore.defaultStorageKey,
        nowUnixMs: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
    ) {
        self.store = store
        self.transport = transport
        self.defaults = defaults
        self.storageKey = storageKey
        self.nowUnixMs = nowUnixMs
        let decoder = JSONDecoder()
        self.tombstones = defaults.data(forKey: Self.tombstonesKey)
            .flatMap { try? decoder.decode([SnippetSyncTombstone].self, from: $0) } ?? []
        self.syncedState = defaults.data(forKey: Self.syncedStateKey)
            .flatMap { try? decoder.decode([String: SyncedEntry].self, from: $0) } ?? [:]
        self.lastServerCursorUnixMs = (defaults.object(forKey: Self.cursorKey) as? NSNumber)?.int64Value
    }

    /// Records an explicit local deletion immediately (also inferred automatically at sync time).
    func recordLocalDeletion(id: UUID) {
        let key = id.uuidString.lowercased()
        guard !tombstones.contains(where: { $0.id == key }) else { return }
        let version = (syncedState[key]?.version ?? 0) + 1
        tombstones.append(SnippetSyncTombstone(id: key, version: version, deletedAtUnixMs: nowUnixMs()))
        persistTombstones()
    }

    /// Runs one LWW sync pass; concurrent callers await the same in-flight pass.
    @discardableResult
    func sync() async -> Bool {
        if let inFlight { return await inFlight.value }
        let task = Task { @MainActor [weak self] () -> Bool in
            guard let self else { return false }
            return await self.performSync()
        }
        inFlight = task
        let result = await task.value
        inFlight = nil
        return result
    }

    private func performSync() async -> Bool {
        isSyncing = true
        defer { isSyncing = false }
        let now = nowUnixMs()
        let localItems = store.snippets.filter { !$0.isBuiltIn }.map { snippet -> SnippetSyncItem in
            let key = snippet.id.uuidString.lowercased()
            var item = SnippetSyncItem(from: snippet)
            if let synced = syncedState[key] {
                item.version = synced.version + (synced.updatedAtUnixMs == item.updatedAtUnixMs ? 0 : 1)
            }
            return item
        }
        let localIDs = Set(localItems.map(\.id))
        var localTombstones = tombstones
        for (id, entry) in syncedState where !localIDs.contains(id) && !localTombstones.contains(where: { $0.id == id }) {
            localTombstones.append(SnippetSyncTombstone(id: id, version: entry.version + 1, deletedAtUnixMs: now))
        }

        do {
            let cursor = lastServerCursorUnixMs
            let remote = try await transport.fetchSnippets(sinceUnixMs: cursor)
            let firstPass = SnippetSyncEngine.merge(
                local: localItems, localTombstones: localTombstones,
                remote: remote.items, remoteTombstones: remote.tombstones, nowUnixMs: now
            )
            let remoteItems = Dictionary(remote.items.map { ($0.id, $0) }, uniquingKeysWith: { lhs, _ in lhs })
            let remoteTombs = Dictionary(remote.tombstones.map { ($0.id, $0) }, uniquingKeysWith: { lhs, _ in lhs })
            let dirtyItems = firstPass.items.filter { item in
                remoteItems[item.id] != item && syncedState[item.id] != SyncedEntry(updatedAtUnixMs: item.updatedAtUnixMs, version: item.version)
            }
            let pushItems = Array(dirtyItems.prefix(SnippetSyncEngine.maxBatchSize))
            let pushTombstones = Array(firstPass.tombstones.filter { remoteTombs[$0.id] != $0 }.prefix(SnippetSyncEngine.maxBatchSize))
            let response = try await transport.pushSnippets(
                SnippetSyncRequest(items: pushItems, tombstones: pushTombstones, sinceUnixMs: cursor)
            )
            let finalPass = SnippetSyncEngine.merge(
                local: firstPass.items, localTombstones: firstPass.tombstones,
                remote: response.items, remoteTombstones: response.tombstones, nowUnixMs: now
            )
            applyToStore(finalPass.items)

            let pushedIDs = Set(pushItems.map(\.id))
            let serverEchoIDs = Set(remote.items.map(\.id)).union(response.items.map(\.id))
            var nextState: [String: SyncedEntry] = [:]
            for item in finalPass.items {
                let inSync = pushedIDs.contains(item.id) || serverEchoIDs.contains(item.id) || !dirtyItems.contains(where: { $0.id == item.id })
                if inSync {
                    nextState[item.id] = SyncedEntry(updatedAtUnixMs: item.updatedAtUnixMs, version: item.version)
                } else if let previous = syncedState[item.id] {
                    nextState[item.id] = previous
                }
            }
            syncedState = nextState
            tombstones = SnippetSyncEngine.pruneTombstones(finalPass.tombstones, nowUnixMs: now)
            lastServerCursorUnixMs = response.serverTimeUnixMs
            lastConflictCount = firstPass.conflictCount + finalPass.conflictCount
            lastPushedCount = pushItems.count + pushTombstones.count
            lastSyncAt = Date()
            lastError = nil
            persistState()
            return true
        } catch {
            tombstones = localTombstones
            persistTombstones()
            lastError = (error as? LocalizedError)?.errorDescription ?? "Snippet sync failed."
            return false
        }
    }

    /// Replaces user snippets with merged winners while keeping built-ins and local ordering.
    private func applyToStore(_ merged: [SnippetSyncItem]) {
        let current = store.snippets
        let winners = merged.filter { !$0.isBuiltIn }.compactMap { $0.toTerminalSnippet() }
        let winnerByID = Dictionary(winners.map { ($0.id, $0) }, uniquingKeysWith: { lhs, _ in lhs })
        var next: [TerminalSnippet] = []
        var placed = Set<UUID>()
        let newcomers = winners.filter { candidate in !current.contains(where: { $0.id == candidate.id }) }
        next.append(contentsOf: newcomers)
        placed.formUnion(newcomers.map(\.id))
        for snippet in current {
            if snippet.isBuiltIn {
                next.append(snippet)
            } else if let winner = winnerByID[snippet.id], placed.insert(winner.id).inserted {
                next.append(winner)
            }
        }
        guard next != current, let data = try? SnippetSyncEngine.encodeLegacySnippets(next) else { return }
        defaults.set(data, forKey: storageKey)
        store.reload()
        NotificationCenter.default.post(name: TerminalSnippetStore.didChangeNotification, object: store)
    }

    private func persistTombstones() {
        if let data = try? JSONEncoder().encode(tombstones) { defaults.set(data, forKey: Self.tombstonesKey) }
    }

    private func persistState() {
        persistTombstones()
        if let data = try? JSONEncoder().encode(syncedState) { defaults.set(data, forKey: Self.syncedStateKey) }
        if let cursor = lastServerCursorUnixMs { defaults.set(NSNumber(value: cursor), forKey: Self.cursorKey) }
    }
}
