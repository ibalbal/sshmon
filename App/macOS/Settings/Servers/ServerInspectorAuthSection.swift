import SwiftUI
import SSHMonCore

struct ServerInspectorAuthSection: View {
    var model: AppModel
    @Binding var draft: ServerDefinition
    @Binding var password: String
    @Binding var passphrase: String
    @Binding var rememberPassword: Bool
    @Binding var saveAsIdentity: Bool
    @Binding var newIdentityName: String
    let editingExisting: Bool
    let invalidField: IdentitySelectorInvalidField?
    let onDeployPublicKey: (String) async throws -> SSHPublicKeyDeployResult

    private var optionalInConfig: Bool {
        draft.usesSSHConfig && draft.jumpChannelID == nil && draft.peerNodeID == nil
    }

    var body: some View {
        IdentityCredentialSelectorSection(
            model: model,
            title: "身份凭证与认证",
            identityID: $draft.identityID,
            username: $draft.username,
            authentication: $draft.authentication,
            privateKeyPath: $draft.privateKeyPath,
            privateKeyBookmarkBase64: $draft.privateKeyBookmarkBase64,
            password: $password,
            passphrase: $passphrase,
            rememberPassword: $rememberPassword,
            saveAsIdentity: $saveAsIdentity,
            newIdentityName: $newIdentityName,
            editingExisting: editingExisting,
            showRememberPasswordToggle: true,
            usernamePlaceholder: optionalInConfig ? "留空则沿用配置" : "例如 ubuntu / root",
            invalidField: invalidField,
            ownerServerIDForKeygen: draft.id,
            ownerDisplayName: draft.displayName,
            onDeployPublicKey: onDeployPublicKey
        )
    }
}
