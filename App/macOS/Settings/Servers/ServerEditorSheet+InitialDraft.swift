import Foundation
import SSHMonCore

extension ServerEditorSheet {
    static func makeInitialDraft(for model: AppModel) -> ServerDefinition {
        if let existing = model.selectedServer {
            return existing
        }

        var fresh = ServerDefinition(authentication: .password, usesSSHConfig: false)
        if let peerID = model.pendingPeerNodeIDForNewServer {
            fresh.peerNodeID = peerID
            fresh.isPeerSelfHost = false
        }
        if let firstIdentity = model.identities.first {
            fresh.identityID = firstIdentity.id
            fresh.authentication = firstIdentity.authentication
            fresh.privateKeyPath = firstIdentity.privateKeyPath
            fresh.privateKeyBookmarkBase64 = firstIdentity.privateKeyBookmarkBase64
            let defaultUser = firstIdentity.username.trimmingCharacters(in: .whitespacesAndNewlines)
            if !defaultUser.isEmpty { fresh.username = defaultUser }
        }
        return fresh
    }

    /// Normalizes editable text fields and resolves linked identity properties before dirty-checking or saving.
    @MainActor
    static func prepareDraft(_ draft: ServerDefinition, for model: AppModel) -> ServerDefinition {
        var value = draft
        value.name = value.name.trimmingCharacters(in: .whitespacesAndNewlines)
        value.host = value.host.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.usesPeerHostSSH && value.host.isEmpty {
            value.host = ServerDefinition.hostSSHPlaceholderHost
        }
        value.username = value.username.trimmingCharacters(in: .whitespacesAndNewlines)
        value.privateKeyPath = value.privateKeyPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if let linked = model.identity(for: value.identityID) {
            value.authentication = linked.authentication
            value.privateKeyPath = linked.privateKeyPath
            value.privateKeyBookmarkBase64 = linked.privateKeyBookmarkBase64
            if value.username.isEmpty {
                value.username = linked.username.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return value
    }
}
