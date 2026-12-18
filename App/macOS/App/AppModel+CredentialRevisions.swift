import Foundation
import SSHMonCore
import SSHMonSSHMac

// A draft can predate a Keychain write performed by the same editor. Only the
// registry/editor binding authorizes writes. Never copy the draft's old revision.
protocol MacCredentialRecord: Identifiable where ID == UUID {
    var credentialRevision: String? { get set }
    func matchesConfiguration(_ draft: Self) -> Bool
}

extension Array where Element: MacCredentialRecord {
    /// Assign revisions before publishing a new snapshot. Editing a label or
    /// changing a parent record never changes an unrelated endpoint's key.
    func revisingCredentials(from previous: Self) -> Self? {
        let prior = Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var result = self
        var changed = false
        for (index, record) in enumerated() {
            let old = prior[record.id]
            if !AirTTYSourceRevisions.isCanonical(record.credentialRevision)
                || (old?.credentialRevision == record.credentialRevision && old?.matchesConfiguration(record) == false) {
                result[index].credentialRevision = UUID().uuidString.lowercased()
                changed = true
            }
        }
        return changed ? result : nil
    }
}

extension ServerDefinition: MacCredentialRecord {
    /// Local equality token for PasswordSubmission while the alias's login name
    /// is still unknown. Only the planner's resolved username goes on the wire.
    var passwordSubmissionUser: String {
        if usesSSHConfig && username.isEmpty && jumpChannelID == nil && peerNodeID == nil {
            return "\0ssh_config/" + id.uuidString
        }
        return username
    }

    func matchesConfiguration(_ draft: Self) -> Bool {
        var candidate = draft
        candidate.credentialRevision = credentialRevision
        return AirTTYCredentialBindingRegistry.sameAuthority(self, candidate)
    }
}

extension SSHJumpChannel: MacCredentialRecord {
    func matchesConfiguration(_ draft: Self) -> Bool {
        var candidate = draft
        candidate.credentialRevision = credentialRevision
        return AirTTYCredentialBindingRegistry.sameAuthority(self, candidate)
    }
}

extension AppModel: AirTTYConfirmedPasswordCommitter {
    var canCommitConfirmedPasswords: Bool { !isDemo && AirTTYCredentials.store.isAvailable }

    func commitConfirmedPassword(
        _ password: String, transaction: AirTTYPasswordSaveTransaction
    ) throws -> AirTTYVerifiedCredentialWrite {
        let reference = transaction.reference
        let previous = credentialBindingRegistry.editorRevision(reference)
        let owner = AirTTYMaterialOwner(reference)
        let accepted = transaction.jumpHop == nil ? transaction.snapshot.revisions.target : nil
        let old = materialFields(owner)
        // Only a one-time target has an independently issued authentication revision to promote.
        let promoted = accepted.flatMap {
            $0 != transaction.snapshot.binding.targetCredentialRevision && $0 != old[reference.passwordAccount] ? $0 : nil
        }
        let draft = SSHMaterialDraft(store: sshMaterialStorage.interactive, original: old,
                                     revision: promoted ?? UUID().uuidString.lowercased())
        let result = try credentialBindingRegistry.writeConfirmedPassword(
            snapshot: transaction.snapshot, target: transaction.target,
            reference: reference, jumpHop: transaction.jumpHop
        ) {
            try draft.save(password: password, for: reference)
        }
        if result == .written {
            publishMaterial(draft, for: owner, keepRevision: credentialBindingRegistry.editorRevision(reference) == previous)
        }
        return result
    }

    func saveJumpChannel(_ channel: SSHJumpChannel, didSave: (() -> Void)? = nil) {
        do { try saveJumpChannel(channel, password: nil, passphrase: nil, didSave: didSave) }
        catch { channelMessage = error.localizedDescription }
    }

    func saveJumpChannel(_ candidate: SSHJumpChannel, password: String?, passphrase: String?,
                         didSave: (() -> Void)? = nil) throws {
        guard !isUpdatingServers, !isShuttingDown else { throw CancellationError() }
        if let error = candidate.validationMessage { throw SSHError.invalidConfiguration(error) }
        let reference = AirTTYCredentialRef.jump(candidate.id)
        let original = AirTTYMacEditorBinding(reference, in: credentialBindingRegistry)
        let previous = jumpChannels.first { $0.id == candidate.id }
        let changed = previous?.matchesConfiguration(candidate) == false
        let material = SSHMaterialDraft(store: sshMaterialStorage.interactive, original: materialFields(.jump(candidate.id)))
        if !isDemo {
            if changed { try material.deleteSavedCredentials(for: reference) }
            if candidate.identityID == nil {
                if candidate.authentication == .password, let password, !password.isEmpty {
                    try material.save(password: password, for: reference)
                }
                if candidate.authentication == .privateKey, let passphrase, !passphrase.isEmpty {
                    try material.save(passphrase: passphrase, for: reference)
                }
            }
        }
        try original.validate(in: credentialBindingRegistry)
        guard !isUpdatingServers, !isShuttingDown else { throw CancellationError() }
        var channel = candidate
        channel.credentialFields = material.persistedFields
        channel.credentialRevision = !changed && (previous?.credentialFields ?? [:]) == material.fields
            ? previous?.credentialRevision ?? material.revision : material.revision
        var updated = jumpChannels
        if let index = updated.firstIndex(where: { $0.id == channel.id }) { updated[index] = channel }
        else { updated.append(channel) }
        let attached = serversUsingJumpChannel(channel.id)
        let data = try JSONEncoder().encode(updated)
        if !isDemo { defaults.set(data, forKey: "ssh.jump-channels.v1") }
        pendingMaterial.removeValue(forKey: .jump(channel.id))
        jumpChannels = updated
        material.collectAfterPublication()
        for server in attached {
            pendingPasswords.discard(for: server.id)
            pendingPasswordsRevision &+= 1
        }
        channelMessage = attached.isEmpty ? "通道已保存，可在服务器连接配置中选择。" : "通道已更新，新连接将使用新配置。"
        if attached.allSatisfy({ $0.portForwards.isEmpty }) {
            didSave?()
            return
        }
        isUpdatingServers = true
        Task {
            for server in attached { await refreshEditedForwards(for: server) }
            isUpdatingServers = false
            didSave?()
        }
    }

    func materialFields(_ owner: AirTTYMaterialOwner) -> [String: String] {
        if let draft = pendingMaterial[owner] { return draft.fields }
        switch owner {
        case .server(let id): return servers.first { $0.id == id }?.credentialFields ?? [:]
        case .jump(let id): return jumpChannels.first { $0.id == id }?.credentialFields ?? [:]
        case .identityProfile(let id): return identities.first { $0.id == id }?.credentialFields ?? [:]
        }
    }

    func publishMaterial(_ draft: SSHMaterialDraft, for owner: AirTTYMaterialOwner, keepRevision: Bool = false) {
        switch owner {
        case .server(let id):
            guard let index = servers.firstIndex(where: { $0.id == id }) else { pendingMaterial[owner] = draft; return }
            var record = servers[index]
            record.credentialFields = draft.persistedFields
            if !keepRevision { record.credentialRevision = draft.revision }
            servers[index] = record
            states[id]?.server = record
            persist()
        case .jump(let id):
            guard let index = jumpChannels.firstIndex(where: { $0.id == id }) else { pendingMaterial[owner] = draft; return }
            var record = jumpChannels[index]
            record.credentialFields = draft.persistedFields
            if !keepRevision { record.credentialRevision = draft.revision }
            jumpChannels[index] = record
            persistJumpChannels()
        case .identityProfile(let id):
            guard let index = identities.firstIndex(where: { $0.id == id }) else { pendingMaterial[owner] = draft; return }
            identities[index].credentialFields = draft.persistedFields
            publishProfileRevision(identities[index])
        }
        if !isDemo { draft.collectAfterPublication() }
    }

    func publishProfileRevision(_ profile: SSHIdentityProfile) {
        // Retire every binding before exposing the new shared profile.
        for i in servers.indices where servers[i].identityID == profile.id {
            servers[i].credentialRevision = UUID().uuidString.lowercased()
            states[servers[i].id]?.server = servers[i]
        }
        for i in jumpChannels.indices where jumpChannels[i].identityID == profile.id {
            jumpChannels[i].credentialRevision = UUID().uuidString.lowercased()
        }
        persist()
        persistJumpChannels()
        persistIdentities()
    }
}

extension MeshDaemonStatus {
    var sshAccountScope: String {
        let id = user?.id.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return loggedIn && !id.isEmpty ? id : AirTTYCredentialBindingRegistry.localAccountScope
    }
}
