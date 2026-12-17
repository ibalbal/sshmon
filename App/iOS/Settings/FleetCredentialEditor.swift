import Foundation
import SSHMonCore

/// One explicit edit. A record may have no material revision at all, so the vault CAS alone cannot
/// distinguish it from a deleted record, an account change or a replaced jump.
@MainActor
public struct FleetCredentialEditor {
    fileprivate struct Origin {
        let server: ServerDefinition?
        let jump: SSHJumpChannel?
        let target: AirTTYConnectionTarget
        let snapshot: AirTTYAuthSnapshot
    }

    let basis: FleetCredentialVault.EditBasis
    fileprivate let origin: Origin?
    var material: MobileKeychainStore.StoredSSHSecrets { basis.material }
    var isUnreadable: Bool { basis.isUnreadable }
    static let unsaved = Self(basis: .unsaved, origin: nil)
    fileprivate static let unavailable = Self(basis: .unreadable, origin: nil)

    func inherits(_ server: ServerDefinition) -> Bool {
        guard let original = origin?.server else { return false }
        var candidate = server
        candidate.credentialRevision = original.credentialRevision
        if original.usesPeerHostSSH, original.jumpChannelID == nil,
           candidate.usesPeerHostSSH, candidate.jumpChannelID == nil,
           candidate.host == ServerDefinition.hostSSHPlaceholderHost, candidate.port == origin?.target.port {
            candidate.port = original.port
        }
        return AirTTYCredentialBindingRegistry.sameAuthority(original, candidate)
    }

    func inherits(_ jump: SSHJumpChannel) -> Bool {
        guard let original = origin?.jump else { return false }
        var candidate = jump
        candidate.credentialRevision = original.credentialRevision
        return AirTTYCredentialBindingRegistry.sameAuthority(original, candidate)
    }

    /// Unchanged form fields must not follow a changed endpoint into a new record.
    func filtered(_ input: MobileKeychainStore.StoredSSHSecrets, inherits: Bool) -> MobileKeychainStore.StoredSSHSecrets {
        guard !inherits, origin != nil else { return input }
        var result = input
        if input.password == material.password { result.password = "" }
        if input.privateKeyPEM == material.privateKeyPEM { result.privateKeyPEM = "" }
        if input.passphrase == material.passphrase || result.privateKeyPEM.isEmpty { result.passphrase = "" }
        return result
    }
}

extension FleetConfigurationStore {
    func editor(for server: ServerDefinition, hostSSHPort: Int? = nil) -> FleetCredentialEditor {
        guard let committed = localServers.first(where: { $0.id == server.id }),
              AirTTYCredentialBindingRegistry.sameAuthority(server, committed),
              let target = try? connectionTarget(for: server, hostSSHPort: server.usesPeerHostSSH ? hostSSHPort : nil) else { return .unavailable }
        // Building the target may have migrated legacy PEM. Bind the editor to that committed revision.
        return editor(reference: .server(server.id), target: target, server: localServers.first { $0.id == server.id })
    }

    func editor(for jump: SSHJumpChannel) -> FleetCredentialEditor {
        guard let committed = jumpChannels.first(where: { $0.id == jump.id }),
              AirTTYCredentialBindingRegistry.sameAuthority(jump, committed),
              let target = try? connectionTarget(for: jump) else { return .unavailable }
        return editor(reference: .jump(jump.id), target: target, jump: jumpChannels.first { $0.id == jump.id })
    }

    private func editor(
        reference: AirTTYCredentialRef, target: AirTTYConnectionTarget,
        server: ServerDefinition? = nil, jump: SSHJumpChannel? = nil
    ) -> FleetCredentialEditor {
        let snapshot = credentialBindingRegistry.snapshot(for: target)
        guard credentialBindingRegistry.isCurrent(snapshot, target: target) else { return .unavailable }
        return .init(
            basis: credentialVault.editBasis(for: reference),
            origin: .init(server: server, jump: jump, target: target, snapshot: snapshot)
        )
    }

    func validate(_ editor: FleetCredentialEditor, for reference: AirTTYCredentialRef) throws {
        guard !editor.isUnreadable else { throw FleetCredentialVault.Refusal.editBasisUnreadable }
        let valid: Bool
        switch reference {
        case .server(let id):
            let current = localServers.first { $0.id == id }
            if let original = editor.origin?.server, let current {
                valid = AirTTYCredentialBindingRegistry.sameAuthority(original, current)
            } else { valid = editor.origin == nil && current == nil }
        case .jump(let id):
            let current = jumpChannels.first { $0.id == id }
            if let original = editor.origin?.jump, let current {
                valid = AirTTYCredentialBindingRegistry.sameAuthority(original, current)
            } else { valid = editor.origin == nil && current == nil }
        }
        guard valid else { throw FleetCredentialVault.Refusal.editBasisChanged }
        if let origin = editor.origin, !credentialBindingRegistry.isCurrent(origin.snapshot, target: origin.target) {
            throw FleetCredentialVault.Refusal.editBasisChanged
        }
    }

    func editorTarget(
        for draft: ServerDefinition, basis: FleetCredentialEditor,
        enteredPassword: String?, privateKeyPEM: String, passphrase: String, overridePassword: String?
    ) throws -> (target: AirTTYConnectionTarget, credentialSource: any AirTTYCredentialSource) {
        try validate(basis, for: .server(draft.id))
        let inherits = basis.inherits(draft)
        let override = overridePassword?.trimmingCharacters(in: .newlines)
        let password = override?.isEmpty == false ? override : (draft.authentication == .password ? enteredPassword : nil)
        let explicitPassword = password?.isEmpty == false
        let unchangedKey = privateKeyPEM == basis.material.privateKeyPEM && passphrase == basis.material.passphrase
        if inherits, unchangedKey || explicitPassword, let original = basis.origin {
            let target = original.target
            if password == nil { return (target, boundCredentialSource(for: target)) }
            let registry = credentialBindingRegistry
            let snapshot = registry.snapshot(for: target, oneTimeOverride: true)
            let jumps = target.jumpChain == nil ? nil : boundJumpOnlyCredentialSource(for: target)
            let source = AirTTYOneTimeOverrideCredentialSource(
                snapshot: snapshot,
                validity: { registry.isCurrent(snapshot, target: $0) },
                oneTimeTargetOverride: .init(password: password),
                savedResolver: { target, prompt, context in
                    try await jumps?.credentials(for: prompt, target: target, context: context)
                }
            )
            return (target, source)
        }

        // New address or changed key. A draft can use its own input and a saved jump, never a saved target.
        let input = basis.filtered(.init(privateKeyPEM: privateKeyPEM, passphrase: passphrase), inherits: inherits)
        let hasKey = !explicitPassword && draft.authentication == .privateKey && !input.privateKeyPEM.isEmpty
        var target = try connectionTarget(
            for: draft, hasInlinePrivateKey: hasKey, inlinePrivateKeyPEM: hasKey ? input.privateKeyPEM : nil
        )
        target.credentialRef = nil
        if explicitPassword { target.authMethod = "password" }
        let material = AirTTYEndpointCredentials(
            password: password, privateKeyPEM: hasKey ? input.privateKeyPEM : nil,
            passphrase: hasKey ? input.passphrase : nil
        )
        return (target, draftCredentialSource(for: target, oneTimeTarget: material.normalizedForWire))
    }
}
