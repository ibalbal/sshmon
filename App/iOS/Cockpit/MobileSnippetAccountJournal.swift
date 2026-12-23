import SSHMonShared
import Foundation
import SSHMonCore

/// Owns each account's content and records mutations synchronously at the store notification.
/// The guest vault is never uploaded implicitly; importing it requires an explicit caller choice.
@MainActor
final class MobileSnippetAccountJournal {
    struct Vault: Codable {
        var snippets: [TerminalSnippet] = []
        var state = MobileSnippetSyncService.PersistedState()
    }

    private let store: TerminalSnippetStore
    private let defaults: AirTTYPreferences?
    private let storageKey: String
    private let directory: URL
    private let ownerKey: String
    private final class ObservationToken: @unchecked Sendable {
        let value: NSObjectProtocol
        init(_ value: NSObjectProtocol) { self.value = value }
        deinit { NotificationCenter.default.removeObserver(value) }
    }
    private var observer: ObservationToken?
    private var replacing = false
    private(set) var owner: String
    private(set) var vault: Vault
    private(set) var generation = 0
    private(set) var mutations: [String: Int] = [:]

    init(store: TerminalSnippetStore, defaults: AirTTYPreferences?, storageKey: String, directory: URL) {
        self.store = store
        self.defaults = defaults
        self.storageKey = storageKey
        self.directory = directory
        ownerKey = storageKey + ".syncOwner"
        let savedOwner = defaults?.string(forKey: ownerKey)
        owner = savedOwner ?? "guest"
        vault = Vault(snippets: savedOwner == nil ? store.snippets : [])
        if let data = MobileSecureJSONFile.read(Self.url(directory, owner), maxBytes: MobileServerAPIClient.maxSnippetResponseBytes),
           let saved = try? JSONDecoder().decode(Vault.self, from: data) {
            vault = saved
        }
        if savedOwner == nil {
            // Legacy local content stays in the guest vault until the user chooses import.
            vault.snippets = store.snippets
        } else {
            // Account vaults are authoritative: two AirTTYPreferences keys cannot change atomically.
            // A crash between content and owner updates must never relabel another account's data.
            do { try replace(vault.snippets) } catch { persistenceFailure = error }
        }
        observer = ObservationToken(NotificationCenter.default.addObserver(
            forName: TerminalSnippetStore.didChangeNotification, object: nil, queue: nil
        ) { [weak self] notification in
            let changedStore = notification.object as? TerminalSnippetStore
            MainActor.assumeIsolated {
                guard let self, changedStore === self.store else { return }
                self.recordMutation()
            }
        })
    }

    func activate(_ account: String, importLocalSnippets: Bool = false) throws {
        guard owner != account else { return }
        try save()
        let guest = owner == "guest" && importLocalSnippets ? vault : nil
        let loaded = load(account)
        var initial = Vault()
        if account != "guest" {
            let builtInIDs = Set(TerminalSnippetStore.builtInSnippets().map { $0.id.uuidString.lowercased() })
            // Only stock built-in deletions carry into a fresh vault; custom local content requires opt-in.
            initial.state.tombstones = owner == "guest"
                ? vault.state.tombstones.filter { builtInIDs.contains($0.id) } : []
            let deleted = Set(initial.state.tombstones.map(\.id))
            initial.snippets = TerminalSnippetStore.builtInSnippets().filter { !deleted.contains($0.id.uuidString.lowercased()) }
        }
        let next = loaded ?? guest ?? initial
        try saveVault(next, owner: account)
        try replace(next.snippets)
        owner = account
        vault = next
        defaults?.set(owner, forKey: ownerKey)
        generation += 1
        mutations.removeAll()
        try save()
    }

    func importGuestSnippets() throws {
        guard owner != "guest", let guest = load("guest") else { return }
        for snippet in guest.snippets where !snippet.isBuiltIn && store.snippet(for: snippet.id) == nil {
            store.upsert(snippet)
        }
        try save()
    }

    func load(_ account: String) -> Vault? {
        guard let data = MobileSecureJSONFile.read(Self.url(directory, account), maxBytes: MobileServerAPIClient.maxSnippetResponseBytes),
              let decoded = try? JSONDecoder().decode(Vault.self, from: data) else { return nil }
        return decoded
    }

    func commit(items: [SnippetSyncItem], tombstones: [SnippetSyncTombstone], cursor: Int64,
                since generation: Int) throws {
        let changed = Set(mutations.filter { $0.value > generation }.map(\.key))
        // Overlay the actual journal, not an LWW guess based on a pre-await snapshot.
        let current = vault.snippets.map { SnippetSyncItem(from: $0, version: vault.state.versions[$0.id.uuidString.lowercased()] ?? 1) }
        let finalItems = items.filter { !changed.contains($0.id) } + current.filter { changed.contains($0.id) }
        let finalTombs = tombstones.filter { !changed.contains($0.id) }
            + vault.state.tombstones.filter { changed.contains($0.id) }
        let snippets = finalItems.compactMap { $0.toTerminalSnippet() }
        try replace(snippets)
        vault.snippets = snippets
        vault.state.lastServerCursorUnixMs = cursor
        vault.state.tombstones = finalTombs
        vault.state.knownIDs = finalItems.map(\.id).sorted()
        vault.state.versions = Dictionary(finalItems.map { ($0.id, $0.version) } + finalTombs.map { ($0.id, $0.version) },
                                          uniquingKeysWith: max)
        try save()
    }

    private func recordMutation() {
        guard !replacing else { return }
        let old = Dictionary(vault.snippets.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let next = Dictionary(store.snippets.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let now = MobileDiffReviewStore.nowUnixMs()
        for id in Set(old.keys).union(next.keys) where old[id] != next[id] {
            generation += 1
            let key = id.uuidString.lowercased()
            mutations[key] = generation
            let version = min(vault.state.versions[key] ?? 0, Int64.max - 1) + 1
            vault.state.versions[key] = version
            vault.state.tombstones.removeAll { $0.id == key }
            if next[id] == nil {
                vault.state.tombstones.append(.init(id: key, version: version, deletedAtUnixMs: now))
            }
        }
        vault.snippets = store.snippets
        do { try save() } catch { persistenceFailure = error }
    }

    private(set) var persistenceFailure: Error?

    func save() throws {
        try saveVault(vault, owner: owner)
        persistenceFailure = nil
    }

    private func saveVault(_ vault: Vault, owner: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try MobileSecureJSONFile.write(try encoder.encode(vault), to: Self.url(directory, owner),
                                       maxBytes: MobileServerAPIClient.maxSnippetResponseBytes)
    }

    private func replace(_ snippets: [TerminalSnippet]) throws {
        let data = try SnippetSyncEngine.encodeLegacySnippets(snippets)
        replacing = true
        defer { replacing = false }
        defaults?.set(data, forKey: storageKey)
        store.reload()
        NotificationCenter.default.post(name: TerminalSnippetStore.didChangeNotification, object: store)
    }

    private static func url(_ directory: URL, _ account: String) -> URL {
        directory.appendingPathComponent("\(MobileSecureJSONFile.stableFileStem(account)).json")
    }
}
