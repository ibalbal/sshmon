import Foundation
import Observation
import SSHMonCore

/// Constrained configuration entry points of `FleetStore`: every host / jump save, deletion, confirmed
/// "remember password" and legacy-key migration goes through ONE manifest commit (P2-09 R2 §5.4).
@MainActor @Observable
public final class FleetConfigurationStore {
    let credentialVault: FleetCredentialVault
    let credentialBindingRegistry = AirTTYCredentialBindingRegistry()
    let publishedReadContext = FleetReadContextBox()
    var localServers: [ServerDefinition] = []
    var jumpChannels: [SSHJumpChannel] = []

    init(directory: URL, keychain: MobileKeychainStore) {
        credentialVault = FleetCredentialVault(directory: directory, keychain: keychain)
        credentialBindingRegistry.setRetirementTargetResolver { [weak self] reference in
            guard let self else { return nil }
            switch reference {
            case .server(let id):
                guard let server = localServers.first(where: { $0.id == id }) else { return nil }
                return try connectionTarget(for: server, forDisplay: true)
            case .jump(let id):
                guard let jump = jumpChannels.first(where: { $0.id == id }) else { return nil }
                return try connectionTarget(for: jump, forDisplay: true)
            }
        }
        credentialVault.onCommitted = { [weak self] _ in
            MainActor.assumeIsolated { self?.publishCommittedConfiguration() }
        }
    }

    nonisolated static func defaultConfigDirectory() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("SSHMonIOSConfigs", isDirectory: true)
    }

    /// Reloads the committed manifest (process start, retry) and lazily collects unreferenced revisions. An
    /// unreadable, corrupt, untrusted or vanished configuration keeps the previously published trusted state.
    public func loadLocalConfigurations() throws {
        try credentialVault.reload { publishCommittedConfiguration() }
        collectGarbageLazily()
    }

    /// The single lazy-GC call site. The vault itself refuses (deleting nothing) without a trusted current commit
    /// or while another write holds the coordination; the next commit or start retries, so a refusal is not an error.
    private func collectGarbageLazily() {
        _ = try? credentialVault.collectGarbage()
    }

    /// Publish under the file writer lock. Drain verified reads and invalidate old bindings before
    /// exposing the new Keychain addresses. New operations are created on this same main actor.
    func publishCommittedConfiguration() {
        let manifest = credentialVault.manifest
        credentialBindingRegistry.syncSnapshot(servers: manifest.servers, jumps: manifest.jumps)
        publishedReadContext.publish(credentialVault.readContext)
        localServers = manifest.servers
        jumpChannels = manifest.jumps
    }

    private func commitConfiguration(
        servers: [ServerDefinition], jumps: [SSHJumpChannel], changes: [FleetCredentialVault.Change]
    ) throws {
        try credentialVault.commit(servers: servers, jumps: jumps, changes: changes)
        collectGarbageLazily()
    }

    /// Explicit editor save against the basis the editor opened with (`FleetCredentialEditor.unsaved` for
    /// a new record). A `nil` password is untouched: it keeps the saved password only while the authentication
    /// target is unchanged; `""` clears it. An identity change never carries old material to the new endpoint; an
    /// unreadable or outdated basis refuses the save (P1-7).
    public func upsertServer(
        _ server: ServerDefinition, basis: FleetCredentialEditor,
        password: String?, privateKeyPEM: String, passphrase: String
    ) throws {
        _ = try configuredJumpChannel(for: server)
        try validate(basis, for: .server(server.id))
        let inherits = basis.inherits(server)
        var nextServers = localServers
        if let index = nextServers.firstIndex(where: { $0.id == server.id }) { nextServers[index] = server }
        else { nextServers.append(server) }
        try credentialVault.commitEdit(
            servers: nextServers, jumps: jumpChannels, reference: .server(server.id), basis: basis.basis,
            sameTarget: inherits
        ) { saved in
            var material = MobileKeychainStore.StoredSSHSecrets()
            guard !server.isPeerSelfHost else { return material }
            if server.authentication == .password { material.password = password ?? saved?.password ?? "" }
            let key = basis.filtered(.init(privateKeyPEM: privateKeyPEM, passphrase: passphrase), inherits: inherits)
            material.privateKeyPEM = key.privateKeyPEM
            material.passphrase = key.passphrase
            return material
        }
        collectGarbageLazily()
    }

    public func deleteServer(id: UUID) throws {
        try commitConfiguration(servers: localServers.filter { $0.id != id }, jumps: jumpChannels, changes: [])
    }

    /// A jump edit updates every dependent server's effective identity in the same manifest commit: servers
    /// reference the jump by ID and the jump's single credential revision lives in that manifest. `secrets` is the
    /// complete form (fields start from `basis`; a cleared field is empty).
    public func upsertJumpChannel(
        _ jump: SSHJumpChannel, basis: FleetCredentialEditor, secrets: MobileKeychainStore.StoredSSHSecrets
    ) throws {
        var nextJumps = jumpChannels
        if let idx = nextJumps.firstIndex(where: { $0.id == jump.id }) { nextJumps[idx] = jump }
        else { nextJumps.append(jump) }
        try validate(basis, for: .jump(jump.id))
        _ = try SSHJumpChannel.resolveChain(leafID: jump.id, channels: nextJumps)
        let sameTarget = basis.inherits(jump)
        try credentialVault.commitEdit(
            servers: localServers, jumps: nextJumps, reference: .jump(jump.id), basis: basis.basis, sameTarget: sameTarget
        ) { _ in basis.filtered(secrets, inherits: sameTarget) }
        collectGarbageLazily()
    }

    func jumpChannelDeletionError(for id: UUID) -> String? {
        if localServers.contains(where: { $0.jumpChannelID == id }) {
            return String(localized: "此跳板仍被主机使用，请先为关联主机改选通道。")
        }
        if jumpChannels.contains(where: { $0.id != id && $0.parentJumpChannelID == id }) {
            return String(localized: "此跳板是其他通道的上级跳板，请先解除关联。")
        }
        return nil
    }

    public func deleteJumpChannel(id: UUID) throws {
        if let message = jumpChannelDeletionError(for: id) {
            throw MobileBridgeError.message(message)
        }
        try commitConfiguration(servers: localServers, jumps: jumpChannels.filter { $0.id != id }, changes: [])
    }

    /// Preserve the issued authentication revisions when moving the host and its hops to immutable storage.
    func migrateLegacy(for snapshot: AirTTYAuthSnapshot, jumpOnly: Bool) throws {
        let binding = snapshot.binding
        var revisions: [AirTTYCredentialRef: String] = [:]
        if !jumpOnly, let reference = binding.credentialRef {
            revisions[reference] = snapshot.revisions.target
        }
        for hop in binding.jumpHops {
            if let reference = hop.credentialRef { revisions[reference] = snapshot.revisions.hops[hop.id] }
        }
        let references = Set(revisions.keys.filter(credentialVault.manifest.isLegacy))
        guard !references.isEmpty else { return }
        let migrated = try credentialBindingRegistry.performMigration(references) {
            try credentialVault.migrateLegacy(Array(references), revisions: revisions)
        }
        if migrated { collectGarbageLazily() }
    }
}

/// Late "remember password" confirmations go through the same verified, revisioned commit (R2 §5.4).
extension FleetConfigurationStore {
    public var canCommitConfirmedPasswords: Bool { credentialVault.permits(.commit) && credentialVault.keychain.isAvailable }

    public func commitConfirmedPassword(
        _ password: String, transaction: AirTTYPasswordSaveTransaction
    ) throws -> AirTTYVerifiedCredentialWrite {
        // Window 4 and the CAS commit below run on the main actor without suspension: no edit can interleave.
        guard credentialBindingRegistry.verifiesConfirmation(
            snapshot: transaction.snapshot, target: transaction.target,
            reference: transaction.reference, jumpHop: transaction.jumpHop
        ) else { return .discarded }
        let result = try credentialVault.commitConfirmedPassword(
            password, reference: transaction.reference,
            binding: credentialBindingRegistry.effectiveBinding(for: transaction.snapshot.binding), jumpHop: transaction.jumpHop
        )
        if result == .written { collectGarbageLazily() }
        return result
    }
}
