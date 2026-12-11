#if os(macOS)
import Foundation
import os
import SSHMonCore

extension AirTTYConnectionCredentials {
    private static let credentialLog = Logger(subsystem: "com.airtty", category: "credentials")

    public static func resolve(
        configuration: SSHConnectionConfiguration,
        credentialStore: (any CredentialsStoring)?
    ) -> AirTTYConnectionCredentials {
        let rawKey = configuration.identityFile?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let lowerKey = rawKey.lowercased()
        let isKeychainKey = lowerKey.hasPrefix("keychain://")
        let isSEKey = lowerKey.hasPrefix("se://")
        let hasBookmark = !(configuration.privateKeyBookmarkBase64?.isEmpty ?? true)
        let expandedKeyPath = (isKeychainKey || isSEKey) ? nil : Self.expandedKeyPath(configuration.identityFile)

        // Resolve User Certificate (inline / bookmark / explicit path)
        let certPEMFromBookmark: String?
        if let override = configuration.certificatePEMOverride, !override.isEmpty {
            certPEMFromBookmark = override
        } else if !(configuration.certificateBookmarkBase64?.isEmpty ?? true) {
            certPEMFromBookmark = CredentialsStore.resolveCertificateAuthorizedKey(for: configuration)
        } else {
            certPEMFromBookmark = nil
        }
        let wireCertPath: String? = (certPEMFromBookmark == nil)
            ? Self.expandedKeyPath(configuration.certificatePath)
            : nil

        // Resolve Secure Enclave hardware key (`se://...`)
        var externalKeys: [AirTTYExternalKeySpec]?
        if isSEKey {
            if let pubLine = SecureEnclaveKeyManager.shared.resolvePublicKeyLine(
                keyURI: rawKey,
                fallbackPublicKey: configuration.identityProfile?.publicKey,
                credentialStore: credentialStore
            ) {
                let explicitCert = certPEMFromBookmark ?? CredentialsStore.resolveCertificateAuthorizedKey(for: configuration)
                externalKeys = [AirTTYExternalKeySpec(
                    keyRef: rawKey.lowercased(),
                    publicKey: pubLine,
                    certificate: explicitCert
                )]
            }
        }

        let resolvedPrivateKeyPEM: String?
        if isSEKey {
            resolvedPrivateKeyPEM = nil
        } else if let override = configuration.privateKeyPEMOverride, !override.isEmpty {
            resolvedPrivateKeyPEM = override
        } else if isKeychainKey || hasBookmark || configuration.identityID != nil {
            let candidate = CredentialsStore.resolveIdentityOrKeychainPEM(
                for: configuration,
                credentialStore: credentialStore
            )
            if isKeychainKey || hasBookmark {
                resolvedPrivateKeyPEM = candidate
            } else if let identityID = configuration.identityID,
                      let vaultPEM = try? credentialStore?.readIdentityPrivateKey(for: identityID),
                      !vaultPEM.isEmpty {
                resolvedPrivateKeyPEM = vaultPEM
            } else {
                resolvedPrivateKeyPEM = nil
            }
        } else {
            resolvedPrivateKeyPEM = nil
        }

        let wirePrivateKeyPath: String?
        if isSEKey {
            wirePrivateKeyPath = rawKey.lowercased()
        } else if isKeychainKey || resolvedPrivateKeyPEM != nil {
            wirePrivateKeyPath = nil
        } else {
            wirePrivateKeyPath = expandedKeyPath
        }

        let expandedFiles = Self.expandedIdentityFiles(configuration)

        let resolvedPassword: String?
        if let override = configuration.passwordOverride, !override.isEmpty {
            resolvedPassword = override
        } else if configuration.useSavedCredentials, let store = credentialStore {
            resolvedPassword = Self.readSavedPassword(for: configuration, from: store)
        } else {
            resolvedPassword = nil
        }

        let resolvedPassphrase: String?
        if let override = configuration.passphraseOverride, !override.isEmpty {
            resolvedPassphrase = override
        } else if configuration.useSavedCredentials, let store = credentialStore {
            resolvedPassphrase = Self.readSavedPassphrase(for: configuration, from: store)
        } else {
            resolvedPassphrase = nil
        }

        let rawAgent = configuration.identityAgent?.trimmingCharacters(in: .whitespacesAndNewlines)
        let wireAgent = (rawAgent?.isEmpty == false) ? rawAgent : nil

        return AirTTYConnectionCredentials(
            password: resolvedPassword,
            wirePrivateKeyPath: wirePrivateKeyPath,
            expandedIdentityFiles: expandedFiles.isEmpty ? nil : expandedFiles,
            privateKeyPEM: resolvedPrivateKeyPEM,
            passphrase: resolvedPassphrase,
            certificatePath: wireCertPath,
            certificatePEM: certPEMFromBookmark,
            identityAgent: wireAgent,
            externalKeys: externalKeys
        )
    }
    public static func forEngineInspection(_ configuration: SSHConnectionConfiguration) -> AirTTYConnectionCredentials {
        let keyPath = expandedKeyPath(configuration.identityFile)
        let prefix = keyPath?.lowercased() ?? ""
        let files = expandedIdentityFiles(configuration)
        return AirTTYConnectionCredentials(
            wirePrivateKeyPath: prefix.hasPrefix("keychain://") || prefix.hasPrefix("se://") ? nil : keyPath,
            expandedIdentityFiles: files.isEmpty ? nil : files,
            certificatePath: expandedKeyPath(configuration.certificatePath),
            identityAgent: configuration.identityAgent
        )
    }

    private static func expandedIdentityFiles(_ configuration: SSHConnectionConfiguration) -> [String] {
        configuration.identityFiles
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.lowercased().hasPrefix("keychain://") && !$0.lowercased().hasPrefix("se://") }
            .map { NSString(string: $0).expandingTildeInPath }
    }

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

    static func expandedKeyPath(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        return NSString(string: raw).expandingTildeInPath
    }

    static func readSavedPassword(
        for configuration: SSHConnectionConfiguration,
        from store: any CredentialsStoring
    ) -> String? {
        if let reference = configuration.credentialRef,
           let saved = readKeychainSecret({ try store.readPassword(for: reference) }) {
            return saved
        }
        if let identityID = configuration.identityID,
           let shared = readKeychainSecret({ try store.readIdentityPassword(for: identityID) }) {
            return shared
        }
        return nil
    }

    static func readSavedPassphrase(
        for configuration: SSHConnectionConfiguration,
        from store: any CredentialsStoring
    ) -> String? {
        if let identityID = configuration.identityID,
           let shared = readKeychainSecret({ try store.readIdentityPassphrase(for: identityID) }) {
            return shared
        }
        if let reference = configuration.credentialRef,
           let saved = readKeychainSecret({ try store.readPassphrase(for: reference) }) {
            return saved
        }
        return nil
    }

    private static func readKeychainSecret(_ read: () throws -> String?) -> String? {
        do {
            guard let secret = try read(), !secret.isEmpty else { return nil }
            return secret
        } catch {
            credentialLog.warning("Could not read a saved SSH credential: \(error.localizedDescription, privacy: .private)")
            return nil
        }
    }
}
#endif
