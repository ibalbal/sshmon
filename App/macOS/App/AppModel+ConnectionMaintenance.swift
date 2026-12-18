import AppKit
import Foundation
import SSHMonCore
import SSHMonSSHMac

/// Captured when opening an editor, before its draft can diverge from the saved record.
/// A same-address replacement, parent change, deletion or account switch invalidates it.
struct AirTTYMacEditorBinding: Sendable {
    let id = UUID()
    private let issuer: AirTTYCredentialBindingRegistry
    let reference: AirTTYCredentialRef
    private let revision: String?

    init(_ reference: AirTTYCredentialRef, in registry: AirTTYCredentialBindingRegistry) {
        self.issuer = registry
        self.reference = reference
        self.revision = registry.editorRevision(reference)
    }

    func validate(in registry: AirTTYCredentialBindingRegistry?) throws {
        guard issuer === registry, revision == issuer.editorRevision(reference) else {
            throw AirTTYConnError.authRequired(.configChanged, message: "凭据已更改，请重新打开编辑器。")
        }
    }
}

extension AppModel {
    func configureRecordRetirement() {
        credentialBindingRegistry.setRetirementTargetResolver { [weak self] reference in
            guard let self else { return nil }
            switch reference {
            case .server(let id):
                guard let record = servers.first(where: { $0.id == id }) else { return nil }
                let configuration = try maintenanceConfiguration(for: record, useSavedCredentials: true)
                return try configuration.connectionTarget(
                    peerNodeID: record.isPeerSelfHost ? record.peerNodeID : nil, credentialStore: sshMaterialStorage.silent
                )
            case .jump(let id):
                guard let jump = jumpChannels.first(where: { $0.id == id }) else { return nil }
                let configuration = try jumpMaintenanceConfiguration(for: jump, useSavedCredentials: true, interactive: false)
                return try configuration.connectionTarget(credentialStore: sshMaterialStorage.silent)
            }
        }
    }

    func requireConnectionService() throws -> any ConnectionService {
        guard let connectionService else {
            throw AirTTYConnError(code: .daemonUnavailable, message: "连接服务不可用。")
        }
        return connectionService
    }

    func maintenanceTarget(for draft: ServerDefinition) throws -> AirTTYConnectionTarget {
        let configuration = try maintenanceConfiguration(for: draft, useSavedCredentials: false)
        return try configuration.connectionTarget(
            peerNodeID: draft.isPeerSelfHost ? draft.peerNodeID : nil
        )
    }

    func maintenanceConfiguration(
        for draft: ServerDefinition,
        useSavedCredentials: Bool,
        interactive: Bool = false
    ) throws -> SSHConnectionConfiguration {
        let prepared = sanitizedDraft(draft)
        if let message = prepared.validationMessage {
            throw SSHError.invalidConfiguration(message)
        }
        let chain = try prepared.jumpChannelID.map {
            try SSHJumpChannel.resolveChain(leafID: $0, channels: jumpChannels)
        }
        return prepared.sshConfiguration(
            useSavedCredentials: useSavedCredentials, allowsAuthenticationInteraction: interactive,
            jumpChain: chain, identity: identity(for: prepared.identityID)
        )
    }

    func testServerConnection(
        draft: ServerDefinition,
        password: String? = nil,
        passphrase: String? = nil,
        editor: AirTTYMacEditorBinding? = nil
    ) async throws -> AirTTYProbeReport {
        try editor?.validate(in: credentialBindingRegistry)
        let service = try requireConnectionService()
        var configuration = try editorMaintenanceConfiguration(for: draft, hasPassword: password?.isEmpty == false)
        configuration.passwordOverride = password
        configuration.passphraseOverride = passphrase
        requestConnectionNetworkAccess(for: configuration)
        let directPeerID = draft.isPeerSelfHost ? draft.peerNodeID : nil
        let target = try configuration.connectionTarget(peerNodeID: directPeerID, credentialStore: sshMaterialStorage.silent)
        let prepared = try await configuration.preparedCredentials(
            target: target, registry: credentialBindingRegistry, service: requireConnectionService(),
            peerNodeID: directPeerID, credentialStore: sshMaterialStorage.interactive
        )
        do {
            return try await service.maintenance.test(
                prepared.target, credentialSource: prepared.source, requestContext: .init(source: .foreground)
            )
        } catch let error as AirTTYConnError {
            AirTTYConnectionPresentation.shared.reportOpenFailure(error, host: draft.host, username: draft.username)
            throw error
        }
    }

    func deploySSHPublicKey(
        draft: ServerDefinition,
        publicKey: String,
        password: String? = nil,
        editor: AirTTYMacEditorBinding? = nil
    ) async throws -> AirTTYDeployKeyResult {
        try editor?.validate(in: credentialBindingRegistry)
        let key = publicKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            throw SSHError.invalidConfiguration("请先生成或选择包含 .pub 公钥的 SSH 密钥。")
        }
        let hasPassword = !(password?.isEmpty ?? true)
        var configuration = try editorMaintenanceConfiguration(for: draft, hasPassword: hasPassword)
        if hasPassword {
            configuration.passwordOverride = password
        }
        requestConnectionNetworkAccess(for: configuration)
        let directPeerID = draft.isPeerSelfHost ? draft.peerNodeID : nil
        let target = try configuration.connectionTarget(peerNodeID: directPeerID, credentialStore: sshMaterialStorage.silent)
        let prepared = try await configuration.preparedCredentials(
            target: target, registry: credentialBindingRegistry, service: requireConnectionService(),
            peerNodeID: directPeerID, credentialStore: sshMaterialStorage.interactive
        )
        do {
            return try await requireConnectionService().maintenance.deployKey(
                prepared.target, publicKey: key, credentialSource: prepared.source, requestContext: .init(source: .foreground)
            )
        } catch let error as AirTTYConnError {
            AirTTYConnectionPresentation.shared.reportOpenFailure(error, host: draft.host, username: draft.username)
            throw error
        }
    }

    private func editorMaintenanceConfiguration(for draft: ServerDefinition, hasPassword: Bool) throws -> SSHConnectionConfiguration {
        let state = states[draft.id]
        let matchesSavedTarget = state.map { $0.server.matchesConfiguration(sanitizedDraft(draft)) } == true
        let useSaved = !hasPassword && matchesSavedTarget && state?.useSavedCredentials == true
        var configuration = try maintenanceConfiguration(for: draft, useSavedCredentials: useSaved, interactive: true)
        configuration.jumpUsesSavedCredentials = state?.useSavedCredentials ?? true
        if !matchesSavedTarget { configuration.credentialRef = nil }
        return configuration
    }

    func generateRawEd25519KeyPair(displayName: String, ownerID: UUID) async throws -> AirTTYGeneratedKeyPair {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        let tag = String(displayName.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.filter {
            allowed.contains($0)
        }.prefix(24))
        let shortID = ownerID.uuidString.prefix(8).lowercased()
        let key = try await requireConnectionService().maintenance.generateKey(comment: "sshmon-\(tag.isEmpty ? shortID : tag)")
        guard !key.privateKeyPEM.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SSHError.localPreparationFailed("生成的私钥内容为空，未能存入钥匙串。")
        }
        return key
    }

    func requestConnectionNetworkAccess(for configuration: SSHConnectionConfiguration) {
        if !isDemo && (configuration.peerNodeID != nil || LocalNetworkPermissionService.isPrivateLANHost(configuration.host)) {
            LocalNetworkPermissionService.shared.triggerAuthorizationIfNeeded()
        }
    }

    private func sanitizedDraft(_ draft: ServerDefinition) -> ServerDefinition {
        var value = draft
        value.host = value.host.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.usesPeerHostSSH && value.jumpChannelID == nil && value.host.isEmpty {
            value.host = ServerDefinition.hostSSHPlaceholderHost
        }
        value.username = value.username.trimmingCharacters(in: .whitespacesAndNewlines)
        value.privateKeyPath = value.privateKeyPath.trimmingCharacters(in: .whitespacesAndNewlines)
        return value
    }

}
