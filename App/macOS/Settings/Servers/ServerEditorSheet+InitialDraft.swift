import Foundation
import SSHMonCore

extension ServerEditorSheet {
    static func makeInitialDraft(for model: AppModel) -> ServerDefinition {
        if let existing = model.selectedServer { return existing }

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
}
