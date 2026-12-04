#if os(macOS)
import Foundation
import SSHMonCore

extension NativeSSHConnectionPayload {
    static func resolveIdentity(
        for identityID: UUID?,
        explicit: SSHIdentityProfile?,
        identities: [SSHIdentityProfile]?
    ) -> SSHIdentityProfile? {
        guard let identityID else { return nil }
        if let found = identities?.first(where: { $0.id == identityID }) {
            return found
        }
        if let explicit, explicit.id == identityID {
            return explicit
        }
        return SSHIdentityRegistry.shared.profile(for: identityID)
    }

    static func applyingIdentityIfNeeded(
        to configuration: SSHConnectionConfiguration,
        identities: [SSHIdentityProfile]?
    ) -> SSHConnectionConfiguration {
        guard let identity = resolveIdentity(
            for: configuration.identityID,
            explicit: configuration.identityProfile,
            identities: identities
        ) else {
            return configuration
        }
        var updated = configuration
        updated.identityProfile = identity
        updated.authentication = identity.sshAuthenticationMethod
        let hostUser = configuration.username?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if hostUser.isEmpty {
            let idUser = identity.username.trimmingCharacters(in: .whitespacesAndNewlines)
            updated.username = idUser.isEmpty ? nil : idUser
        } else {
            updated.username = hostUser
        }
        let keyPath = identity.privateKeyPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !keyPath.isEmpty {
            updated.identityFile = keyPath
        }
        if let bm = identity.privateKeyBookmarkBase64, !bm.isEmpty {
            updated.privateKeyBookmarkBase64 = bm
        }
        if updated.certificatePath == nil, let cert = identity.certificatePath, !cert.isEmpty {
            updated.certificatePath = cert
        }
        if updated.certificateBookmarkBase64 == nil, let certBM = identity.certificateBookmarkBase64, !certBM.isEmpty {
            updated.certificateBookmarkBase64 = certBM
        }
        if updated.identityAgent == nil, let ag = identity.identityAgent, !ag.isEmpty {
            updated.identityAgent = ag
        }
        return updated
    }

    static func wireAuthMethod(_ method: SSHAuthenticationMethod) -> String {
        switch method {
        case .password: return "password"
        case .privateKey: return "privateKey"
        case .automatic: return "agent"
        }
    }

    static func expandedKeyPath(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        return NSString(string: raw).expandingTildeInPath
    }

    static func canonicalPasswordPrompt(for configuration: SSHConnectionConfiguration) -> String {
        let user = configuration.username?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !user.isEmpty && !configuration.host.isEmpty {
            return "\(user)@\(configuration.host)'s password: "
        }
        return "native:password"
    }

    static func canonicalPassphrasePrompt(for configuration: SSHConnectionConfiguration, keyPath: String? = nil) -> String {
        if let expanded = expandedKeyPath(keyPath ?? configuration.identityFile) {
            return "Enter passphrase for key '\(expanded)': "
        }
        return "native:passphrase"
    }

    static func readSavedPassword(
        for configuration: SSHConnectionConfiguration,
        from store: any CredentialsStoring
    ) -> String? {
        if let identityID = configuration.identityID,
           let shared = try? store.readIdentityPassword(for: identityID),
           !shared.isEmpty {
            return shared
        }
        var prompts = [canonicalPasswordPrompt(for: configuration)]
        if let user = configuration.username, !user.isEmpty, !configuration.host.isEmpty {
            prompts.append("(\(user)@\(configuration.host)) Password: ")
        }
        prompts.append("native:password")
        for prompt in prompts {
            let ref = SSHCredentialReference.make(configuration, prompt: prompt)
            if let value = try? store.read(reference: ref), !value.isEmpty {
                return value
            }
        }
        return nil
    }

    static func readSavedPassphrase(
        for configuration: SSHConnectionConfiguration,
        rawKeyPath: String?,
        expandedKeyPath: String?,
        from store: any CredentialsStoring
    ) -> String? {
        if let identityID = configuration.identityID,
           let shared = try? store.readIdentityPassphrase(for: identityID),
           !shared.isEmpty {
            return shared
        }
        var prompts: [String] = []
        if let expandedKeyPath {
            prompts.append("Enter passphrase for key '\(expandedKeyPath)': ")
        }
        if let rawKeyPath, !rawKeyPath.isEmpty, rawKeyPath != expandedKeyPath {
            prompts.append("Enter passphrase for key '\(rawKeyPath)': ")
        }
        prompts.append("native:passphrase")
        for prompt in prompts {
            let ref = SSHCredentialReference.make(configuration, prompt: prompt)
            if let value = try? store.read(reference: ref), !value.isEmpty {
                return value
            }
        }
        return nil
    }
}
#endif
