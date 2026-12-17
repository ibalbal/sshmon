import Foundation
import SSHMonCore

/// iOS immutable credential-revision transaction (P2-09 R2 §5.4 / §5.5) and manifest load state machine
/// (P2-09 返工 1 · P0-4).
///
/// Load states and what each permits (`permits(_:)`):
///
/// | state | publish | commit | GC |
/// |---|---|---|---|
/// | `.committed` — trusted committed manifest | ✓ | ✓ | ✓ |
/// | `.firstInitialization` — manifest and pre-revision files confirmed absent, never loaded a commit | ✓ (empty) | ✓ (first atomic commit) | ✗ until the first trusted commit |
/// | `.legacy` — complete pre-revision configuration | ✓ (restricted) | ✓ (controlled migration) | ✗ (no unconfirmed material is collected) |
/// | `.blocked` — unreadable / corrupt / scope mismatch / incomplete / vanished while running | ✗ (previous trusted state kept) | ✗ | ✗ |
///
/// A stale or concurrently changed disk is detected under the write coordination by `revalidate()`: a commit
/// is rejected, GC is refused, nothing of the stale version is published. Once this vault has loaded or made a
/// commit, a missing manifest is `.blocked(.vanished)`, never first initialization again.
///
/// Commit order (one held write coordination): revalidate → write a complete fresh revision under new keys
/// (add-only) → verify every expected field → revalidate → atomically publish the new root manifest (the ONLY
/// visible commit point). The caller then publishes memory + registry (invalidating stale snapshots) and runs the lazy GC,
/// which takes the same coordination, never waits for it and sweeps only this account scope against the verified
/// current commit. A failure before the manifest publish leaves the previous revision complete; nothing is ever
/// rolled back by rewriting old Keychain items. Independent of UI state so real-process restart tests drive it.
public final class FleetCredentialVault {
    public struct Change: Sendable {
        public let reference: AirTTYCredentialRef
        /// Complete material of the new revision; `nil` / empty removes the record's material.
        public let material: MobileKeychainStore.StoredSSHSecrets?
        fileprivate var acceptedRevision: String?

        public init(reference: AirTTYCredentialRef, material: MobileKeychainStore.StoredSSHSecrets?) {
            self.reference = reference
            self.material = material
        }
    }

    /// What an explicit editor loaded when it opened (P1-7). The save is computed against exactly this basis.
    public enum EditBasis: Equatable, Sendable {
        /// The committed state of the record: `revision == nil && !legacy` means no saved material.
        case readable(revision: String?, legacy: Bool, material: MobileKeychainStore.StoredSSHSecrets)
        /// The saved material could not be read (locked device, Keychain failure): saving is refused.
        case unreadable

        /// A record without saved material (new record, agent / ssh_config authentication).
        public static let unsaved = EditBasis.readable(revision: nil, legacy: false, material: .init())

        /// The material the form starts from (empty when unreadable).
        public var material: MobileKeychainStore.StoredSSHSecrets {
            if case .readable(_, _, let material) = self { return material }
            return .init()
        }

        public var isUnreadable: Bool { self == .unreadable }
    }

    public let keychain: MobileKeychainStore
    public let scope: String
    let disk: FleetConfigurationDisk
    private let writeLock: FleetConfigurationWriteLock
    /// The last TRUSTED configuration (empty until one is loaded). Never replaced by an untrusted read.
    public private(set) var manifest: FleetConfigurationManifest
    public private(set) var state: LoadState = .firstInitialization
    /// Set once this vault loaded or made a commit: a missing manifest afterwards is `.vanished`.
    private var hasTrustedCommit = false
    /// Retired legacy records whose fixed-key items a GC confirmed gone; the next commit drops them.
    private var collectedLegacyRecords: Set<String> = []
    /// Test-only boundary hook (fault injection / real process exit). `nil` in production.
    public var faultHook: ((Step, String) throws -> Void)?
    /// Runs synchronously once a manifest is durably committed, BEFORE anything after the commit can fail: the
    /// owner publishes the new configuration to the binding registry, so a write whose later steps fail still
    /// rotates revisions and retires the snapshots of the replaced material (B.21 K9-6, partial writes).
    public var onCommitted: ((FleetConfigurationManifest) -> Void)?

    public init(
        directory: URL,
        keychain: MobileKeychainStore,
        scope: String = AirTTYCredentialBindingRegistry.localAccountScope
    ) {
        self.keychain = keychain
        self.scope = scope
        disk = FleetConfigurationDisk(directory: directory)
        writeLock = FleetConfigurationWriteLock(directory: directory)
        manifest = .empty(scope: scope)
        let initial = verifiedSnapshot()
        if requiresEmptyRevisions(initial) {
            do {
                // A concurrent initializer may already have published the upgrade. Re-read under the
                // writer lock before generating anything and never overwrite its chosen revisions.
                adopt(try writeLock.exclusive { try loadForPublication() })
            } catch {
                adopt(.failed(.unreadable(error.localizedDescription)))
            }
        } else {
            adopt(initial)
        }
    }

    // MARK: Load state machine

    /// Only attributes are needed to establish completeness. Never sweep on a partial Keychain view.
    private func verifiedSnapshot() -> FleetConfigurationSnapshot {
        let snapshot = disk.read(scope: scope)
        guard case .committed(let committed) = snapshot else { return snapshot }
        do {
            for (record, material) in committed.materials {
                guard let reference = Self.reference(forRecordKey: record) else { return .failed(.corrupt) }
                let key = MobileKeychainStore.RevisionKey(scope: scope, reference: reference, revision: material.revision)
                for field in material.fields {
                    guard try keychain.revisionFieldExists(key: key, field: field) else {
                        return .failed(.incomplete("missing Keychain field \(record).\(field.rawValue)"))
                    }
                }
            }
            return snapshot
        } catch {
            return .failed(.unreadable(error.localizedDescription))
        }
    }

    public func permits(_ operation: Operation) -> Bool {
        switch (state, operation) {
        case (.committed, _): true
        case (.firstInitialization, .publish), (.firstInitialization, .commit): true
        case (.legacy, .publish), (.legacy, .commit): true
        case (.firstInitialization, .collectGarbage), (.legacy, .collectGarbage), (.blocked, _): false
        }
    }

    private func require(_ operation: Operation) throws {
        guard !permits(operation) else { return }
        switch state {
        case .blocked(let block): throw Refusal.blocked(block)
        case .firstInitialization: throw Refusal.noTrustedCommit
        case .legacy: throw Refusal.legacyUnconfirmed
        case .committed: return
        }
    }

    /// The ONLY state transition from a disk observation.
    private func requiresEmptyRevisions(_ snapshot: FleetConfigurationSnapshot) -> Bool {
        guard case .committed(let current) = snapshot, current.emptyRevisions == nil else { return false }
        return current.liveRecordKeys.contains { current.materials[$0] == nil && !current.legacyRecords.contains($0) }
    }

    /// Caller holds the writer lock. Legacy fixed-key entries stay untouched until explicitly migrated.
    private func loadForPublication() throws -> FleetConfigurationSnapshot {
        let snapshot = verifiedSnapshot()
        guard requiresEmptyRevisions(snapshot), case .committed(var next) = snapshot else { return snapshot }
        stampRevisions(in: &next)
        next.version = UUID().uuidString.lowercased()
        if let problem = next.trustProblem(scope: scope) { return .failed(problem) }
        try disk.write(next)
        return .committed(next)
    }

    private func adopt(_ snapshot: FleetConfigurationSnapshot) {
        switch snapshot {
        case .committed(let committed):
            manifest = committed
            state = .committed
            hasTrustedCommit = true
        case .absent where hasTrustedCommit, .legacy where hasTrustedCommit:
            state = .blocked(.vanished)
        case .absent:
            manifest = .empty(scope: scope)
            state = .firstInitialization
        case .legacy(let legacy):
            manifest = legacy
            state = .legacy
        case .failed(let block):
            state = .blocked(block)
        }
    }

    /// Re-reads the committed configuration (process start, retry after unlock, after another writer committed).
    /// An untrusted read keeps the previous trusted manifest and throws the blocking reason.
    public func reload(publishing publish: () -> Void = {}) throws {
        try writeLock.exclusive {
            adopt(try loadForPublication())
            if case .blocked(let block) = state { throw Refusal.blocked(block) }
            publish()
        }
    }

    /// Under the write coordination: the disk must hold exactly the state this vault acts on. An untrusted or
    /// vanished disk blocks the vault; a different trusted state (another writer) is `stale`.
    private func revalidate() throws {
        let snapshot = verifiedSnapshot()
        let unchanged: Bool = switch (state, snapshot) {
        case (.committed, .committed(let current)): current == manifest
        case (.firstInitialization, .absent): true
        case (.legacy, .legacy(let current)): current == manifest
        default: false
        }
        if unchanged { return }
        let untrusted: Bool = switch snapshot {
        case .failed: true
        case .absent, .legacy: hasTrustedCommit
        case .committed: false
        }
        guard untrusted else { throw Refusal.stale }
        adopt(snapshot)
        if case .blocked(let block) = state { throw Refusal.blocked(block) }
        throw Refusal.stale
    }

    // MARK: Commit

    func commitAcceptedPassword(_ password: String, reference: AirTTYCredentialRef, revision: String) throws {
        let previous = manifest.authenticationRevision(for: reference)
        guard previous == nil || previous == revision else { throw Refusal.stale }
        var material = try currentMaterial(for: reference) ?? .init()
        guard material.password != password else { return }
        let firstSave = material.password.isEmpty
        material.password = password
        var change = Change(reference: reference, material: material)
        if firstSave { change.acceptedRevision = revision }
        try commit(servers: manifest.servers, jumps: manifest.jumps, changes: [change])
    }

    public func commit(
        servers: [ServerDefinition], jumps: [SSHJumpChannel], changes: [Change]
    ) throws {
        try require(.commit)
        try writeLock.exclusive {
            try revalidate()
            try writeAndPublish(servers: servers, jumps: jumps, changes: changes)
        }
    }

    private func writeAndPublish(
        servers: [ServerDefinition], jumps: [SSHJumpChannel], changes: [Change]
    ) throws {
        var written: [MobileKeychainStore.RevisionKey] = []
        var next = manifest
        do {
            next.servers = servers
            next.jumps = jumps
            for change in changes {
                let key = FleetConfigurationManifest.recordKey(change.reference)
                next.legacyRecords.remove(key)
                next.emptyRevisions?.removeValue(forKey: key)
                guard let material = change.material, !material.isEmpty else {
                    next.materials.removeValue(forKey: key)
                    if let revision = change.acceptedRevision {
                        if next.emptyRevisions == nil { next.emptyRevisions = [:] }
                        next.emptyRevisions?[key] = revision
                    }
                    continue
                }
                let revisionKey = MobileKeychainStore.RevisionKey(
                    scope: scope, reference: change.reference, revision: UUID().uuidString.lowercased()
                )
                var descriptor = try Self.descriptor(for: material, revision: revisionKey.revision)
                descriptor.acceptedRevision = change.acceptedRevision
                written.append(revisionKey)
                for (field, value) in Self.fieldValues(material) {
                    try keychain.addRevisionField(value, key: revisionKey, field: field)
                    try faultHook?(.fieldWritten, "\(key).\(field.rawValue)")
                }
                next.materials[key] = descriptor
            }
            for revisionKey in written {
                let fields = next.materials[FleetConfigurationManifest.recordKey(revisionKey.reference)]?.fields ?? []
                for field in fields {
                    guard try keychain.revisionFieldExists(key: revisionKey, field: field) else {
                        throw MobileKeychainStore.RevisionError.incomplete(field)
                    }
                }
            }
            try faultHook?(.materialsVerified, "")
            applyRevisions(to: &next)
            next.version = UUID().uuidString.lowercased()
            if case .incomplete(let reason) = next.trustProblem(scope: scope) { throw Refusal.invalidConfiguration(reason) }
            try faultHook?(.beforeManifestCommit, "")
            try revalidate()
            try disk.write(next)
        } catch let crash as SimulatedCrash {
            throw crash
        } catch {
            // New revisions are unreferenced: deleting them is cleanup, not rollback of any committed item.
            for revisionKey in written { keychain.deleteRevision(revisionKey) }
            throw error
        }
        manifest = next
        state = .committed
        hasTrustedCommit = true
        collectedLegacyRecords = []
        onCommitted?(next)
        try faultHook?(.manifestCommitted, "")
    }

    // MARK: Lazy GC

    /// Deletes, within this account scope only, every revision the verified current commit no longer references,
    /// plus the fixed-key items of retired legacy records (the only legacy items whose ownership is proven).
    /// Refused without a trusted current commit and while another write holds the coordination.
    @discardableResult
    public func collectGarbage() throws -> Int {
        try require(.collectGarbage)
        let deleted = try writeLock.exclusiveIfFree { () throws -> Int in
            try faultHook?(.beforeGC, "")
            try revalidate()
            return try sweep()
        }
        guard let deleted else { throw Refusal.writeInProgress }
        return deleted
    }

    private func sweep() throws -> Int {
        let referenced = Set(manifest.materials.compactMap { key, material -> String? in
            Self.reference(forRecordKey: key).map {
                MobileKeychainStore.RevisionKey(scope: scope, reference: $0, revision: material.revision).base
            }
        })
        let retired = manifest.retiredLegacyRecords
        var deleted = 0
        for account in try keychain.allAccounts() {
            if let base = MobileKeychainStore.RevisionKey.base(ofAccount: account, scope: scope) {
                guard !referenced.contains(base) else { continue }
            } else if let record = Self.legacyRecordKey(forAccount: account) {
                guard retired.contains(record) else { continue }
            } else {
                continue
            }
            keychain.delete(account: account)
            deleted += 1
        }
        let remaining = Set(try keychain.allAccounts().compactMap(Self.legacyRecordKey(forAccount:)))
        collectedLegacyRecords = retired.subtracting(remaining)
        return deleted
    }

    // MARK: Explicit edit (P1-7)

    /// The basis an explicit editor opens with: the committed revision (or legacy fixed keys) and its complete
    /// material. A failed read is `.unreadable`, never empty material.
    public func editBasis(for reference: AirTTYCredentialRef) -> EditBasis {
        let revision = manifest.material(for: reference)?.revision
        let legacy = manifest.isLegacy(reference)
        guard revision != nil || legacy else { return .unsaved }
        do {
            guard let material = try currentMaterial(for: reference) else { return .unreadable }
            return .readable(revision: revision, legacy: legacy, material: material)
        } catch {
            return .unreadable
        }
    }

    /// Explicit editor save of one record (plus the configuration lists it edits), as one transaction against the
    /// basis the editor opened with. `compose` receives the basis material while the authentication target is
    /// unchanged (`nil` otherwise: old material never follows an identity change) and returns the complete new
    /// material. Unchanged material of a migrated record writes no revision; nothing is re-read at save time.
    public func commitEdit(
        servers: [ServerDefinition], jumps: [SSHJumpChannel],
        reference: AirTTYCredentialRef, basis: EditBasis, sameTarget: Bool,
        material compose: (_ saved: MobileKeychainStore.StoredSSHSecrets?) -> MobileKeychainStore.StoredSSHSecrets
    ) throws {
        try require(.commit)
        guard case .readable(let revision, let legacy, let saved) = basis else { throw Refusal.editBasisUnreadable }
        try writeLock.exclusive {
            try revalidate()
            guard manifest.material(for: reference)?.revision == revision, manifest.isLegacy(reference) == legacy else {
                throw Refusal.editBasisChanged
            }
            let material = compose(sameTarget ? saved : nil)
            let unchanged = sameTarget && !legacy && material == saved
            try writeAndPublish(
                servers: servers, jumps: jumps,
                changes: unchanged ? [] : [Change(reference: reference, material: material)]
            )
        }
    }

    // MARK: Authorized legacy migration (§5.5)

    /// Migrates the unmigrated legacy records among `references` (a host and the jumps it depends on) as ONE
    /// transaction: every material is read first; any failure (locked device, wrong passphrase) throws before
    /// anything is written, leaving every record legacy so the next authorized attempt retries the whole set.
    /// Only called from an authorized, user-initiated authentication.
    @discardableResult
    public func migrateLegacy(
        _ references: [AirTTYCredentialRef], revisions: [AirTTYCredentialRef: String] = [:]
    ) throws -> Bool {
        var legacy: [AirTTYCredentialRef] = []
        for reference in references where manifest.isLegacy(reference) && !legacy.contains(reference) { legacy.append(reference) }
        guard !legacy.isEmpty else { return false }
        try require(.commit)
        let changes = try legacy.map { reference in
            var change = Change(reference: reference, material: try Self.readMaterial(readContext, reference: reference, revision: nil))
            change.acceptedRevision = revisions[reference]
            return change
        }
        try commit(servers: manifest.servers, jumps: manifest.jumps, changes: changes)
        return true
    }

    // MARK: Helpers

    /// Drops records that are gone, stamps every record with its committed revision, and moves legacy records that
    /// left `legacyRecords` (migrated or deleted) into `retiredLegacyRecords`, minus those a GC already swept.
    private func applyRevisions(to next: inout FleetConfigurationManifest) {
        let liveKeys = Set(next.liveRecordKeys)
        next.materials = next.materials.filter { liveKeys.contains($0.key) }
        next.legacyRecords = next.legacyRecords.intersection(liveKeys)
        next.retiredLegacyRecords = manifest.retiredLegacyRecords.subtracting(collectedLegacyRecords)
            .union(manifest.legacyRecords.subtracting(next.legacyRecords))
        stampRevisions(in: &next)
    }

    private func stampRevisions(in next: inout FleetConfigurationManifest) {
        let emptyKeys = Set(next.liveRecordKeys).subtracting(next.materials.keys).subtracting(next.legacyRecords)
        next.emptyRevisions = Dictionary(uniqueKeysWithValues: emptyKeys.map { key in
            (key, next.emptyRevisions?[key] ?? UUID().uuidString.lowercased())
        })
        next.servers = next.servers.map { server in
            var server = server
            server.credentialRevision = next.authenticationRevision(for: .server(server.id))
            return server
        }
        next.jumps = next.jumps.map { jump in
            var jump = jump
            jump.credentialRevision = next.authenticationRevision(for: .jump(jump.id))
            return jump
        }
    }

    static func reference(forRecordKey key: String) -> AirTTYCredentialRef? {
        let parts = key.split(separator: ".", maxSplits: 1).map(String.init)
        guard parts.count == 2, let id = UUID(uuidString: parts[1]) else { return nil }
        switch parts[0] {
        case "server": return .server(id)
        case "jump": return .jump(id)
        default: return nil
        }
    }

    private static func legacyRecordKey(forAccount account: String) -> String? {
        let parts = account.split(separator: ".").map(String.init)
        guard parts.count == 3, ["server", "jump"].contains(parts[0]), UUID(uuidString: parts[1]) != nil,
              MobileKeychainStore.CredentialField(rawValue: parts[2]) != nil else { return nil }
        return "\(parts[0]).\(parts[1])"
    }
}
