import Foundation

/// Whose authentication material one write touches (B.21 K9-6).
public enum AirTTYMaterialOwner: Hashable, Sendable {
    case server(UUID)
    case jump(UUID)
    /// Every server and jump record bound to this identity profile.
    case identityProfile(UUID)

    public init(_ reference: AirTTYCredentialRef) {
        switch reference {
        case .server(let id): self = .server(id)
        case .jump(let id): self = .jump(id)
        }
    }
}

/// Synchronized live auth-identity registry for platform stores (iOS `FleetStore`, macOS `AppModel`, tests).
///
/// It is the single issuer of immutable authentication snapshots: every distinct snapshot key receives one random
/// `configVersion` that all business channels share. It also produces and maintains each saved record's K1
/// `credentialRevision` (B.21 K1-2): one random v4 per server / jump record, stable while the record's own
/// authentication identity (address, user, peer, auth source and policy, identity profile, material revision) is
/// unchanged and rotated with it; display-only edits keep it, a shared jump has one revision for every target. Any identity edit, credential revision, deletion, jump edit
/// or account switch retires the affected versions and notifies observers so the shared `ConnectionClient`
/// cancels matching provider requests and rejects late operations.
public final class AirTTYCredentialBindingRegistry: @unchecked Sendable {
    public static let localAccountScope = "local"

    struct ServerEntry {
        var identity: ServerIdentity
        var authRevision: UInt64
        var mutationRevision: UInt64
        /// K1 `credentialRevision` of this record's own authorization source.
        var sourceRevision: String
        var publishSeq = AirTTYPublicationSequence.shared.next()
        var declaration: AirTTYEndpointAuthDeclaration?
        var fields: [String: String]?
    }

    struct JumpEntry {
        var identity: JumpIdentity
        var authRevision: UInt64
        var mutationRevision: UInt64
        var sourceRevision: String
        var publishSeq = AirTTYPublicationSequence.shared.next()
        var declaration: AirTTYEndpointAuthDeclaration?
        var fields: [String: String]?
    }

    struct IssuedSnapshot: Equatable {
        let configVersion: String
        let revisions: AirTTYSourceRevisions
        let publishSeq: UInt64

        func matches(_ snapshot: AirTTYAuthSnapshot) -> Bool {
            publishSeq == snapshot.publishSeq && configVersion == snapshot.configVersion && revisions == snapshot.revisions
        }
    }

    let lock = NSLock()
    var configurationRevision: UInt64 = 0
    var observations: [AirTTYCredentialRef: (sequence: UInt64, declaration: AirTTYEndpointAuthDeclaration)] = [:]
    var retainFields: (@Sendable ([String: String]) -> any Sendable)?
    var servers: [UUID: ServerEntry] = [:]
    var jumps: [UUID: JumpEntry] = [:]
    var retiredServerRevisions: [UUID: UInt64] = [:]
    var retiredJumpRevisions: [UUID: UInt64] = [:]
    private(set) var accountScope = AirTTYCredentialBindingRegistry.localAccountScope
    private(set) var accountGeneration: UInt64 = 0
    private(set) var issuedVersions: [AirTTYCredentialIdentityBinding: IssuedSnapshot] = [:]
    /// Records whose legacy material the running `performMigration` moves into revisions (B.21 K9-9).
    // Only a verified missing read establishes absence. An unreadable store is not an empty store.
    private var missingPasswords: [AirTTYCredentialRef: (version: String, mutation: UInt64)] = [:]
    private var migrationScope: Set<AirTTYCredentialRef> = []
    /// Controlled replacement: a pre-migration snapshot key → the same snapshot with the migrated revisions.
    private var migratedKeys: [AirTTYCredentialIdentityBinding: AirTTYCredentialIdentityBinding] = [:]
    private var retirementObservers: [UUID: @Sendable (Set<String>) -> Void] = [:]

    typealias Publication = @Sendable (AirTTYConnectionTarget, AirTTYAuthSnapshot) -> Void
    private var publications: [UUID: Publication] = [:]
    private var resolveTarget: (@MainActor @Sendable (AirTTYCredentialRef) throws -> AirTTYConnectionTarget?)?

    public init() {}

    /// Resolve only changed records, after the platform has finished publishing the committed configuration.
    public func setRetirementTargetResolver(
        _ resolve: @escaping @MainActor @Sendable (AirTTYCredentialRef) throws -> AirTTYConnectionTarget?
    ) {
        lock.withLock { resolveTarget = resolve }
    }

    func observePublication(
        retire: @escaping Publication, invalidated: @escaping @Sendable (Set<String>) -> Void
    ) -> UUID {
        let id = UUID()
        lock.withLock {
            publications[id] = retire
            retirementObservers[id] = invalidated
        }
        return id
    }

    // MARK: Snapshots

    /// Issues the immutable snapshot for `target`. Equal identities share one random `configVersion` and the same
    /// declared revisions: saved records' registry revisions; an endpoint without a live record gets one fresh
    /// revision per issued snapshot.
    public func snapshot(for target: AirTTYConnectionTarget, oneTimeOverride: Bool = false) -> AirTTYAuthSnapshot {
        issue(target, oneTimeOverride: oneTimeOverride, published: false)
    }

    private func issue(_ target: AirTTYConnectionTarget, oneTimeOverride: Bool, published: Bool) -> AirTTYAuthSnapshot {
        var notify: [Publication] = []
        var transitChanges = Set<AirTTYCredentialRef>()
        let snapshot = mutate {
            var binding = makeBindingLocked(for: target)
            let saved = binding.credentialRef != nil && isLiveLocked(binding)
            if saved {
                guard acceptObservationsLocked(target, binding: binding, commit: !oneTimeOverride) else {
                    binding.superseded = true
                    return AirTTYAuthSnapshot(binding: binding, configVersion: UUID().uuidString.lowercased())
                }
            }
            if saved && !oneTimeOverride {
                // A certificate can change on disk while the record still names the same file.
                // Fence old reads and business write gates with the same generation as a config edit.
                let changed = registerDeclarationsLocked(binding, transitChanges: &transitChanges)
                if changed { binding = makeBindingLocked(for: target) }
                if published || changed { notify = Array(publications.values) }
            }
            if oneTimeOverride { binding.actionID = UUID() }
            let key = binding.snapshotKey
            let sequence: UInt64 = switch binding.credentialRef {
            case .server(let id): servers[id]?.publishSeq ?? 0
            case .jump(let id): jumps[id]?.publishSeq ?? 0
            case nil: 0
            }
            let issued = issuedVersions[key] ?? IssuedSnapshot(
                configVersion: UUID().uuidString.lowercased(),
                revisions: sourceRevisionsLocked(for: target, temporary: oneTimeOverride),
                publishSeq: sequence
            )
            issuedVersions[key] = issued
            var snapshot = AirTTYAuthSnapshot(binding: binding, configVersion: issued.configVersion,
                                              revisions: issued.revisions, publishSeq: issued.publishSeq)
            if let retainFields {
                let fields = storageFieldsLocked(binding)
                if !fields.isEmpty { snapshot.materialLease = retainFields(fields) }
            }
            return snapshot
        }
        notify.forEach { $0(target, snapshot) }
        publishChanges(transitChanges)
        return snapshot
    }

    /// Observers receive retired `configVersion`s after every committed change (outside the registry lock).
    @discardableResult
    public func addRetirementObserver(_ observer: @escaping @Sendable (Set<String>) -> Void) -> UUID {
        let id = UUID()
        lock.withLock { retirementObservers[id] = observer }
        return id
    }

    public func removeRetirementObserver(_ id: UUID) {
        lock.withLock {
            retirementObservers[id] = nil
            publications[id] = nil
        }
    }

    /// Account switch / sign-out: every snapshot of the previous account is retired.
    public func switchAccount(scope: String) {
        mutate {
            missingPasswords.removeAll()
            accountScope = scope
            accountGeneration &+= 1
        }
    }

    // MARK: Committed configuration

    private static func sourceRevision(_ stored: String?, previous: String? = nil) -> String {
        guard let stored, stored != previous, AirTTYSourceRevisions.isCanonical(stored) else {
            return AirTTYSourceRevisions.generate()
        }
        return stored
    }

    public func syncSnapshot(servers liveServers: [ServerDefinition], jumps liveJumps: [SSHJumpChannel]) {
        var changed: Set<AirTTYCredentialRef> = []
        mutate {
            var migrated: [AirTTYCredentialRef: String?] = [:]
            defer { replaceMigratedSnapshotsLocked(migrated) }
            let liveJumpIDs = Set(liveJumps.map(\.id))
            for id in Array(jumps.keys) where !liveJumpIDs.contains(id) {
                configurationRevision += 1
                retiredJumpRevisions[id] = configurationRevision
                jumps.removeValue(forKey: id)
                observations[.jump(id)] = nil
            }
            for jump in liveJumps {
                defer { jumps[jump.id]?.fields = Self.storageFields(jump.credentialFields, identityID: jump.identityID) }
                let next = Self.jumpIdentity(for: jump)
                if let existing = jumps[jump.id] {
                    if existing.identity != next, isMigrationLocked(.jump(jump.id), from: existing.identity, to: next) {
                        configurationRevision += 1
                        jumps[jump.id]?.identity = next
                        // Storage-only migration preserves the original authorized write binding.
                        migrated[.jump(jump.id)] = next.credentialRevision
                    } else if existing.identity != next {
                        changed.insert(.jump(jump.id))
                        configurationRevision += 1
                        jumps[jump.id] = JumpEntry(
                            identity: next, authRevision: configurationRevision, mutationRevision: configurationRevision,
                            sourceRevision: Self.sourceRevision(next.credentialRevision, previous: existing.identity.credentialRevision)
                        )
                        bumpAffectedServersLocked(jumpID: jump.id, revision: configurationRevision)
                    }
                } else {
                    let rev = max(configurationRevision + 1, (retiredJumpRevisions[jump.id] ?? 0) + 1)
                    configurationRevision = rev
                    jumps[jump.id] = JumpEntry(
                        identity: next, authRevision: rev, mutationRevision: rev,
                        sourceRevision: Self.sourceRevision(next.credentialRevision)
                    )
                }
            }

            let liveServerIDs = Set(liveServers.map(\.id))
            for id in Array(servers.keys) where !liveServerIDs.contains(id) {
                configurationRevision += 1
                retiredServerRevisions[id] = configurationRevision
                servers.removeValue(forKey: id)
                observations[.server(id)] = nil
            }
            for server in liveServers {
                defer { servers[server.id]?.fields = Self.storageFields(server.credentialFields, identityID: server.identityID) }
                let next = Self.serverIdentity(for: server)
                if let existing = servers[server.id] {
                    if existing.identity != next, isMigrationLocked(.server(server.id), from: existing.identity, to: next) {
                        configurationRevision += 1
                        servers[server.id]?.identity = next
                        // Storage-only migration preserves the original authorized write binding.
                        migrated[.server(server.id)] = next.credentialRevision
                    } else if existing.identity != next {
                        changed.insert(.server(server.id))
                        configurationRevision += 1
                        servers[server.id] = ServerEntry(
                            identity: next, authRevision: configurationRevision, mutationRevision: configurationRevision,
                            sourceRevision: Self.sourceRevision(next.credentialRevision, previous: existing.identity.credentialRevision)
                        )
                    }
                } else {
                    let rev = max(configurationRevision + 1, (retiredServerRevisions[server.id] ?? 0) + 1)
                    configurationRevision = rev
                    servers[server.id] = ServerEntry(
                        identity: next, authRevision: rev, mutationRevision: rev,
                        sourceRevision: Self.sourceRevision(next.credentialRevision)
                    )
                }
            }
        }
        publishChanges(changed)
    }

    private func publishChanges(_ changed: Set<AirTTYCredentialRef>) {
        guard !changed.isEmpty, let resolve = lock.withLock({ publications.isEmpty ? nil : resolveTarget }) else { return }
        Task { @MainActor [weak self] in
            for reference in changed {
                guard let target = try? resolve(reference), target.credentialRef == reference else { continue }
                _ = self?.issue(target, oneTimeOverride: false, published: true)
            }
        }
    }

    // MARK: Controlled migration replacement (B.21 K9-9)

    /// Runs a legacy-material migration of `references` (whose commit publishes through `syncSnapshot`). A record
    /// whose ONLY change is the migration's own revision — legacy (`nil`) to the revision that now holds the same
    /// material — keeps its authorization: its snapshots stay current, share their `configVersion` with the
    /// migrated snapshot, and read through the migrated revision. Any other change in the same publish retires
    /// as usual; outside this call a `nil` → revision change is an ordinary material write and retires.
    @discardableResult
    public func performMigration(_ references: Set<AirTTYCredentialRef>, _ migrate: () throws -> Bool) rethrows -> Bool {
        lock.withLock { migrationScope = references }
        defer { lock.withLock { migrationScope = [] } }
        return try migrate()
    }

    /// The binding a reader must use for `binding`: itself, or its controlled migration replacement.
    public func effectiveBinding(for binding: AirTTYCredentialIdentityBinding) -> AirTTYCredentialIdentityBinding {
        lock.withLock { effectiveBindingLocked(binding) }
    }

    private func effectiveBindingLocked(_ binding: AirTTYCredentialIdentityBinding) -> AirTTYCredentialIdentityBinding {
        guard let replacement = migratedKeys[binding.snapshotKey] else { return binding }
        var effective = binding
        effective.targetCredentialRevision = replacement.targetCredentialRevision
        effective.hopCredentialRevisions = replacement.hopCredentialRevisions
        return effective
    }

    private func isMigrationLocked(_ reference: AirTTYCredentialRef, from old: ServerIdentity, to next: ServerIdentity) -> Bool {
        guard migrationScope.contains(reference), old.credentialRevision == nil, next.credentialRevision != nil else { return false }
        var migrated = old
        migrated.credentialRevision = next.credentialRevision
        return migrated == next
    }

    private func isMigrationLocked(_ reference: AirTTYCredentialRef, from old: JumpIdentity, to next: JumpIdentity) -> Bool {
        guard migrationScope.contains(reference), old.credentialRevision == nil, next.credentialRevision != nil else { return false }
        var migrated = old
        migrated.credentialRevision = next.credentialRevision
        return migrated == next
    }

    /// Every issued snapshot that read a migrated record as legacy gets its migrated twin under the SAME issued
    /// `configVersion` and declared revisions: new operations of the record share the existing authentication revision.
    private func replaceMigratedSnapshotsLocked(_ migrated: [AirTTYCredentialRef: String?]) {
        guard !migrated.isEmpty else { return }
        for (key, issued) in issuedVersions {
            var replacement = key
            if let reference = key.credentialRef, key.targetCredentialRevision == nil, let revision = migrated[reference] {
                replacement.targetCredentialRevision = revision
            }
            for hop in key.jumpHops where key.hopCredentialRevisions[hop.id] == nil {
                if let reference = hop.credentialRef, let revision = migrated[reference] ?? nil {
                    replacement.hopCredentialRevisions[hop.id] = revision
                }
            }
            guard replacement != key else { continue }
            if issuedVersions[replacement] == nil { issuedVersions[replacement] = issued }
            migratedKeys[key] = replacement
        }
    }

    // MARK: Verified reads and late confirmations

    /// K9-2 window 4 — before a confirmed one-time password is saved: the operation's immutable snapshot is still
    /// the issued, live one (no identity edit, material write, deletion or account switch since it was fixed) and
    /// names `reference` at `jumpHop`.
    public func verifiesConfirmation(
        snapshot: AirTTYAuthSnapshot, target: AirTTYConnectionTarget, reference: AirTTYCredentialRef, jumpHop: Int? = nil
    ) -> Bool {
        lock.withLock { confirmationMatchesLocked(snapshot, target: target, reference: reference, jumpHop: jumpHop) }
    }

    /// First persistence of the authenticated candidate advances only the write version.
    /// Replacing a previous value, or a possibly partial write, invalidates old readers.
    @discardableResult
    public func writeConfirmedPassword(
        snapshot: AirTTYAuthSnapshot,
        target: AirTTYConnectionTarget,
        reference: AirTTYCredentialRef,
        jumpHop: Int? = nil,
        write: () throws -> Void
    ) rethrows -> AirTTYVerifiedCredentialWrite {
        try mutate {
            guard confirmationMatchesLocked(snapshot, target: target, reference: reference, jumpHop: jumpHop) else {
                return .discarded
            }
            let missing = missingPasswords.removeValue(forKey: reference)
            let missingAt = missing?.version == snapshot.configVersion ? missing?.mutation : nil
            do { try write() } catch {
                rotateMaterialLocked([AirTTYMaterialOwner(reference)])
                throw error
            }
            switch reference {
            case .server(let id) where missingAt != nil && missingAt == servers[id]?.mutationRevision:
                configurationRevision += 1
                servers[id]?.mutationRevision = configurationRevision
            case .jump(let id) where missingAt != nil && missingAt == jumps[id]?.mutationRevision:
                configurationRevision += 1
                jumps[id]?.mutationRevision = configurationRevision
            default:
                rotateMaterialLocked([AirTTYMaterialOwner(reference)])
            }
            return .written
        }
    }

    private func confirmationMatchesLocked(
        _ snapshot: AirTTYAuthSnapshot, target: AirTTYConnectionTarget, reference: AirTTYCredentialRef, jumpHop: Int?
    ) -> Bool {
        issuedVersions[snapshot.binding.snapshotKey]?.matches(snapshot) == true
            && matchesWriteBindingLocked(binding: snapshot.binding, target: target, reference: reference, jumpHop: jumpHop)
    }

    func observePasswordRead(_ present: Bool, snapshot: AirTTYAuthSnapshot, endpoint: AirTTYCredentialPrompt.Endpoint) {
        lock.withLock {
            let binding = snapshot.binding
            let reference: AirTTYCredentialRef?
            let revision: UInt64?
            if endpoint.role == "target" {
                reference = binding.credentialRef
                revision = binding.targetMutationRevision
            } else {
                guard binding.jumpHops.indices.contains(endpoint.index) else { return }
                let hop = binding.jumpHops[endpoint.index]
                reference = hop.credentialRef
                revision = binding.hopMutationRevisions[hop.id]
            }
            guard let reference, let revision, isLiveLocked(binding) else { return }
            missingPasswords[reference] = present ? nil : (snapshot.configVersion, revision)
        }
    }

    /// Verifies the immutable snapshot against live identities under the lock, then reads while holding it.
    public func readVerifiedCredentials<T>(
        binding: AirTTYCredentialIdentityBinding,
        target: AirTTYConnectionTarget,
        jumpOnly: Bool = false,
        readSecrets: (AirTTYCredentialIdentityBinding) throws -> T?
    ) rethrows -> AirTTYVerifiedCredentialRead<T> {
        try lock.withLock {
            guard binding.matchesTarget(target), isLiveLocked(binding, jumpOnly: jumpOnly) else { return .invalidated }
            // A migrated legacy snapshot reads the revision its migration produced (same material, K9-9).
            var read = effectiveBindingLocked(binding)
            read.verifiedFields = storageFieldsLocked(binding)
            return .verified(try readSecrets(read))
        }
    }

    // MARK: Private

    /// Applies `body` under the lock, then retires every issued snapshot it invalidated — also when `body` threw
    /// after changing state (a partial material write still rotated its revision, B.21 K9-6) — and notifies the
    /// retirement observers outside the lock.
    func mutate<T>(_ body: () throws -> T) rethrows -> T {
        var retired: Set<String> = []
        var observers: [@Sendable (Set<String>) -> Void] = []
        defer { if !retired.isEmpty { observers.forEach { $0(retired) } } }
        return try lock.withLock {
            defer {
                for (key, issued) in issuedVersions where !isLiveLocked(key) {
                    retired.insert(issued.configVersion)
                    issuedVersions.removeValue(forKey: key)
                    migratedKeys.removeValue(forKey: key)
                }
                observers = Array(retirementObservers.values)
            }
            return try body()
        }
    }
}
