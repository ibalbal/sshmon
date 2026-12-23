import SSHMonShared
#if os(macOS)
import Foundation
import SSHMonCore

/// Splits macOS SSH target metadata construction (zero secret reads) from on-demand
/// endpoint resolution for directed credential prompts.
public enum AirTTYMacCredentials {
    /// Pure non-secret metadata resolution used to construct `AirTTYConnectionTarget` / `AirTTYConnectionHop`.
    /// Public certificates identify a key even when the path stays the same.
    public static func targetIdentityMetadata(
        for configuration: SSHConnectionConfiguration,
        credentialStore: (any CredentialsStoring)? = nil
    ) -> AirTTYTargetIdentityMetadata {
        let credentialStore = configuration.revisionStore(credentialStore)
        let rawKey = configuration.identityFile?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let lowerKey = rawKey.lowercased()
        let isKeychainKey = lowerKey.hasPrefix("keychain://")
        let isSEKey = lowerKey.hasPrefix("se://")
        let expandedPath = (isKeychainKey || isSEKey) ? nil : expandedKeyPath(configuration.identityFile)

        let resolvedIdentity = resolveIdentity(
            for: configuration.identityID,
            explicit: configuration.identityProfile
        )
        let hasPrivateKeyOverride = !(configuration.privateKeyPEMOverride?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let hasPrivateKeyBookmark = !(configuration.privateKeyBookmarkBase64?.isEmpty ?? true)
            || !(resolvedIdentity?.privateKeyBookmarkBase64?.isEmpty ?? true)
        let hasCertOverride = !(configuration.certificatePEMOverride?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let hasCertBookmark = !(configuration.certificateBookmarkBase64?.isEmpty ?? true)
            || !(resolvedIdentity?.certificateBookmarkBase64?.isEmpty ?? true)
        let hasVaultIdentityKey = resolvedIdentity?.usesKeychainPrivateKey == true

        let declaresInlinePrivateKey = !isSEKey && (
            hasPrivateKeyOverride || isKeychainKey || hasPrivateKeyBookmark || hasVaultIdentityKey
        )
        let certPath = expandedKeyPath(configuration.certificatePath)
        let certificateFingerprint: String? = (hasCertOverride || hasCertBookmark || certPath != nil || isSEKey)
            ? Self.certificateFingerprint(for: configuration, resolvedIdentity: resolvedIdentity)
            : nil
        let declaresInlineCertificate = !isSEKey && (hasCertOverride || hasCertBookmark || certificateFingerprint != nil)
        let wireCertPath = (hasCertOverride || hasCertBookmark || declaresInlineCertificate) ? nil : certPath

        var externalKeys: [AirTTYExternalKeySpec]?
        if isSEKey {
            if let pubLine = SecureEnclaveKeyManager.shared.resolvePublicKeyLine(
                keyURI: rawKey,
                fallbackPublicKey: resolvedIdentity?.publicKey,
                credentialStore: credentialStore,
                allowTokenRead: false
            ) {
                externalKeys = [AirTTYExternalKeySpec(
                    keyRef: rawKey.lowercased(),
                    publicKey: pubLine,
                    certificateFingerprint: certificateFingerprint
                )]
            }
        }

        let wirePrivateKeyPath: String?
        if isSEKey {
            wirePrivateKeyPath = rawKey.lowercased()
        } else if declaresInlinePrivateKey {
            wirePrivateKeyPath = nil
        } else {
            wirePrivateKeyPath = expandedPath
        }

        let inlineIdentity: AirTTYInlineIdentity?
        if declaresInlinePrivateKey {
            let publicKeyLine = resolveNonSecretInlinePublicKeyLine(
                for: configuration,
                resolvedIdentity: resolvedIdentity,
                isKeychainKey: isKeychainKey || hasVaultIdentityKey,
                credentialStore: credentialStore
            )
            let resolvedKeyType = publicKeyLine.flatMap { try? AirTTYOpenSSHPublicKey.parsePublicKey($0).algorithm }
                ?? publicKeyAlgorithm(from: resolvedIdentity?.publicKey)
            inlineIdentity = AirTTYInlineIdentity(
                kind: .privateKey,
                keyType: resolvedKeyType,
                publicKey: publicKeyLine,
                hasCertificate: declaresInlineCertificate,
                certificateFingerprint: declaresInlineCertificate ? certificateFingerprint : nil
            )
        } else if declaresInlineCertificate {
            var publicKeyLine = resolveNonSecretInlinePublicKeyLine(
                for: configuration,
                resolvedIdentity: resolvedIdentity,
                isKeychainKey: false,
                credentialStore: credentialStore
            )
            if publicKeyLine == nil, let certOverride = configuration.certificatePEMOverride {
                publicKeyLine = AirTTYOpenSSHPublicKey.extractBarePublicKeyLine(fromCertificateLine: certOverride)
            }
            let resolvedKeyType = publicKeyLine.flatMap { try? AirTTYOpenSSHPublicKey.parsePublicKey($0).algorithm }
                ?? publicKeyAlgorithm(from: resolvedIdentity?.publicKey)
            inlineIdentity = AirTTYInlineIdentity(
                kind: .none,
                keyType: resolvedKeyType,
                publicKey: publicKeyLine,
                hasCertificate: true,
                certificateFingerprint: certificateFingerprint
            )
        } else {
            inlineIdentity = nil
        }

        let expandedFiles = expandedIdentityFiles(configuration)
        let rawAgent = configuration.identityAgent?.trimmingCharacters(in: .whitespacesAndNewlines)
        let wireAgent = (rawAgent?.isEmpty == false) ? rawAgent : nil

        return AirTTYTargetIdentityMetadata(
            wirePrivateKeyPath: wirePrivateKeyPath,
            expandedIdentityFiles: expandedFiles.isEmpty ? nil : expandedFiles,
            certificatePath: wireCertPath,
            identityAgent: wireAgent,
            externalKeys: externalKeys,
            inlineIdentity: inlineIdentity
        )
    }

    /// SHA256 of the complete SSH user-certificate blob bound to this endpoint, or `nil` when none is bound.
    static func certificateFingerprint(
        for configuration: SSHConnectionConfiguration,
        resolvedIdentity: SSHIdentityProfile?
    ) -> String? {
        var certConfig = configuration
        if certConfig.certificateBookmarkBase64 == nil {
            certConfig.certificateBookmarkBase64 = resolvedIdentity?.certificateBookmarkBase64
        }
        guard let line = CredentialsStore.resolveCertificateAuthorizedKey(for: certConfig),
              let fingerprint = certificateFingerprint(of: line) else { return nil }
        return fingerprint
    }

    static func certificateFingerprint(of line: String) -> String? {
        guard let parsed = try? AirTTYOpenSSHPublicKey.parseAuthorizedKeyOrCertificate(line),
              parsed.isCertificate else { return nil }
        return parsed.fingerprintSHA256
    }

    /// Resolve only the factors requested by this endpoint's authentication attempt.
    private static func readEndpoint(
        _ configuration: SSHConnectionConfiguration,
        store: (any CredentialsStoring)?,
        needs: Set<AirTTYCredentialPrompt.Need>,
        declaration: AirTTYEndpointAuthDeclaration? = nil,
        bookmarks: CredentialBookmarkResolver = .system
    ) throws -> AirTTYEndpointCredentials? {
        let store = configuration.revisionStore(store)
        var answer = AirTTYEndpointCredentials()
        if needs.contains(.password) {
            if let override = configuration.passwordOverride, !override.isEmpty {
                answer.password = override
            } else if configuration.useSavedCredentials, let store {
                answer.password = try readSavedPassword(for: configuration, from: store)
            }
        }
        let rawKey = configuration.identityFile?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let external = rawKey.hasPrefix("se://")
        if needs.contains(.passphrase), !external {
            if let override = configuration.passphraseOverride, !override.isEmpty {
                answer.passphrase = override
            } else if configuration.useSavedCredentials, let store {
                answer.passphrase = try readSavedPassphrase(for: configuration, from: store)
            }
        }

        let wantsCertificate = needs.contains(external ? .externalKeyCertificates : .certificatePEM)
        guard wantsCertificate || needs.contains(.privateKey) else { return answer }
        let identity = resolveIdentity(for: configuration.identityID, explicit: configuration.identityProfile)
        var config = configuration
        config.privateKeyBookmarkBase64 = config.privateKeyBookmarkBase64 ?? identity?.privateKeyBookmarkBase64
        config.certificateBookmarkBase64 = config.certificateBookmarkBase64 ?? identity?.certificateBookmarkBase64
        if wantsCertificate, let line = try CredentialsStore.resolveCertificateAuthorizedKey(for: config, bookmarks: bookmarks) {
            if let declaration {
                let expected = external
                    ? declaration.externalKeys?.first { $0.keyRef.lowercased() == rawKey }?.certificateFingerprint
                    : declaration.inlineIdentity?.certificateFingerprint
                guard let expected, certificateFingerprint(of: line) == expected else { return nil }
            }
            if external {
                answer.externalKeyCertificates = [rawKey: line]
            } else {
                answer.certificatePEM = line
            }
        }
        if needs.contains(.privateKey), !external,
           rawKey.hasPrefix("keychain://") || identity?.usesKeychainPrivateKey == true ||
            config.privateKeyBookmarkBase64?.isEmpty == false || config.privateKeyPEMOverride?.isEmpty == false {
            answer.privateKeyPEM = try CredentialsStore.resolveIdentityOrKeychainPEM(
                for: config, credentialStore: store, bookmarks: bookmarks
            )
        }
        return answer
    }

    public static func resolveEndpointCredentials(
        for configuration: SSHConnectionConfiguration,
        credentialStore: (any CredentialsStoring)?
    ) -> AirTTYEndpointCredentials? {
        try? readEndpoint(configuration, store: credentialStore,
                          needs: [.password, .passphrase, .privateKey, .certificatePEM, .externalKeyCertificates])?.normalizedForWire
    }

    public static func resolveCredentials(
        for configuration: SSHConnectionConfiguration,
        hopID: String? = nil,
        local: Bool = false,
        peerNodeID directPeerID: String? = nil,
        credentialStore: (any CredentialsStoring)? = nil
    ) -> AirTTYEndpointCredentials? {
        guard !local, directPeerID == nil else { return nil }
        let store = credentialStore ?? CredentialsStore(service: AirTTYDataRoot.process.macCredentialService, allowInteraction: configuration.allowsAuthenticationInteraction)
        guard let hopID else { return resolveEndpointCredentials(for: configuration, credentialStore: store) }
        guard let hop = configuration.jumpChain.first(where: { $0.id.uuidString.lowercased() == hopID }) else { return nil }
        let config = hop.configuration(useSavedCredentials: configuration.jumpUsesSavedCredentials ?? configuration.useSavedCredentials)
        return resolveEndpointCredentials(for: config, credentialStore: store)
    }

    private static func readPrompt(
        _ prompt: AirTTYCredentialPrompt,
        configuration: SSHConnectionConfiguration,
        snapshot: AirTTYAuthSnapshot,
        credentialStore: (any CredentialsStoring)?,
        bookmarks: CredentialBookmarkResolver
    ) throws -> AirTTYEndpointCredentials? {
        let endpoint = prompt.endpoint
        let binding = snapshot.binding
        guard !binding.local, binding.peerService != .peer, !prompt.need.isEmpty else { return nil }
        let config: SSHConnectionConfiguration
        let declaration: AirTTYEndpointAuthDeclaration
        switch endpoint.role {
        case "target":
            guard prompt.credentialRevision == snapshot.revisions.target,
                  endpoint.index == binding.jumpHops.count,
                  binding.serverID.isEmpty || endpoint.recordID == binding.serverID else { return nil }
            config = configuration
            declaration = binding.declaration
        case "transit":
            guard binding.jumpHops.indices.contains(endpoint.index),
                  configuration.jumpChain.indices.contains(endpoint.index),
                  prompt.credentialRevision == snapshot.revisions.hops[endpoint.recordID] else { return nil }
            let hop = binding.jumpHops[endpoint.index]
            let channel = configuration.jumpChain[endpoint.index]
            guard endpoint.recordID == hop.id, channel.id.uuidString.lowercased() == hop.id else { return nil }
            config = channel.configuration(useSavedCredentials: configuration.jumpUsesSavedCredentials ?? configuration.useSavedCredentials)
            declaration = hop.declaration
        default:
            return nil
        }
        guard !prompt.need.contains(.password) || config.useSavedCredentials else { return nil }
        try Task.checkCancellation()
        return try readEndpoint(config, store: credentialStore ?? CredentialsStore(service: AirTTYDataRoot.process.macCredentialService, allowInteraction: false),
                                needs: Set(prompt.need), declaration: declaration, bookmarks: bookmarks)
    }

    /// Returns the platform `AirTTYCredentialSource` for one immutable snapshot of `target`.
    ///
    /// With a registry the snapshot (and its `configVersion`) is shared by every business channel of the same
    /// committed identity and retires on any edit. Manual overrides (or `oneTimeTargetOverride`) move into a true
    /// single-use container; the retained configuration holds zero raw secret overrides. Saved material is read
    /// only when `ConnectionClient` leads a new authentication — never for borrow, resume or rendering.
    public static func credentialSource(
        for configuration: SSHConnectionConfiguration,
        target: AirTTYConnectionTarget,
        registry: AirTTYCredentialBindingRegistry?,
        local: Bool = false,
        peerNodeID directPeerID: String? = nil,
        credentialStore: (any CredentialsStoring)? = nil,
        oneTimeTargetOverride: AirTTYEndpointCredentials? = nil
    ) -> any AirTTYCredentialSource {
        let extractedOverride = overrideCredentials(for: configuration, target: target, input: oneTimeTargetOverride)
        let snapshot = registry?.snapshot(for: target, oneTimeOverride: extractedOverride != nil || target.credentialRef == nil)
            ?? .standalone(for: target)
        return makeSource(
            for: configuration, target: target, registry: registry, snapshot: snapshot,
            local: local, peerNodeID: directPeerID, credentialStore: credentialStore, extractedOverride: extractedOverride
        )
    }

    static func overrideCredentials(
        for configuration: SSHConnectionConfiguration, target: AirTTYConnectionTarget,
        input oneTimeTargetOverride: AirTTYEndpointCredentials?
    ) -> AirTTYEndpointCredentials? {
        var extractedOverride = AirTTYEndpointCredentials(
            password: oneTimeTargetOverride?.password ?? configuration.passwordOverride,
            privateKeyPEM: oneTimeTargetOverride?.privateKeyPEM ?? configuration.privateKeyPEMOverride,
            passphrase: oneTimeTargetOverride?.passphrase ?? configuration.passphraseOverride,
            certificatePEM: oneTimeTargetOverride?.certificatePEM ?? configuration.certificatePEMOverride,
            externalKeyCertificates: oneTimeTargetOverride?.externalKeyCertificates
        ).normalizedForWire
        if let line = extractedOverride?.certificatePEM,
           let fingerprint = certificateFingerprint(of: line),
           let key = target.externalKeys?.first(where: { $0.certificateFingerprint == fingerprint }) {
            extractedOverride?.certificatePEM = nil
            extractedOverride?.externalKeyCertificates = [key.keyRef: line]
        }
        return extractedOverride
    }

    static func makeSource(
        for configuration: SSHConnectionConfiguration, target: AirTTYConnectionTarget,
        registry: AirTTYCredentialBindingRegistry?, snapshot: AirTTYAuthSnapshot,
        aliasSnapshot: AirTTYAuthSnapshot? = nil, local: Bool, peerNodeID directPeerID: String?,
        credentialStore: (any CredentialsStoring)?, extractedOverride: AirTTYEndpointCredentials?,
        bookmarks: CredentialBookmarkResolver = .system
    ) -> any AirTTYCredentialSource {
        var clean = configuration.strippingSecretOverrides()
        if extractedOverride?.password != nil || target.credentialRef == nil && registry != nil {
            clean.jumpUsesSavedCredentials = configuration.jumpUsesSavedCredentials ?? configuration.useSavedCredentials
            clean.useSavedCredentials = false
        }
        let sanitizedConfig = clean
        let pinned = clean.revisionStore(
            credentialStore ?? CredentialsStore(service: AirTTYDataRoot.process.macCredentialService, allowInteraction: false), includingJumps: true
        )
        let registered = aliasSnapshot ?? snapshot
        // After one-shot input is consumed, never fall through to a different saved
        // value for that factor. Retain only the set of supplied factor names.
        let overridden: Set<AirTTYCredentialPrompt.Need> = {
            var needs: Set<AirTTYCredentialPrompt.Need> = []
            if extractedOverride?.password != nil { needs.insert(.password) }
            if extractedOverride?.passphrase != nil { needs.insert(.passphrase) }
            if extractedOverride?.privateKeyPEM != nil { needs.insert(.privateKey) }
            if extractedOverride?.certificatePEM != nil { needs.insert(.certificatePEM) }
            if extractedOverride?.externalKeyCertificates != nil { needs.insert(.externalKeyCertificates) }
            return needs
        }()
        let read: @Sendable (AirTTYCredentialIdentityBinding, AirTTYCredentialPrompt) throws -> AirTTYEndpointCredentials? = { verified, prompt in
            guard !local, directPeerID == nil else { return nil }
            if prompt.endpoint.role == "target", !overridden.isDisjoint(with: prompt.need) { return nil }
            let view = verified.verifiedFields.isEmpty ? pinned : pinned.map {
                CredentialRevisionStore($0, fields: verified.verifiedFields)
            }
            return try readPrompt(prompt, configuration: sanitizedConfig, snapshot: snapshot,
                                  credentialStore: view, bookmarks: bookmarks)
        }
        if let registry, extractedOverride == nil {
            return AirTTYBoundCredentialSource(snapshot: snapshot, registry: registry) { verified, prompt, _ in
                try read(verified, prompt)
            }
        }
        return AirTTYOneTimeOverrideCredentialSource(
            snapshot: snapshot,
            validity: { _ in registry?.isCurrent(registered, target: target) ?? true },
            oneTimeTargetOverride: extractedOverride
        ) { _, prompt, _ in
            guard let registry else { return try read(registered.binding, prompt) }
            let result = try registry.readVerifiedCredentials(binding: registered.binding, target: target) { verified in
                try read(verified, prompt)
            }
            guard case .verified(let value) = result else { return nil }
            return value
        }
    }

    private static func resolveNonSecretInlinePublicKeyLine(
        for configuration: SSHConnectionConfiguration,
        resolvedIdentity: SSHIdentityProfile?,
        isKeychainKey: Bool,
        credentialStore: (any CredentialsStoring)?
    ) -> String? {
        if let pemOverride = configuration.privateKeyPEMOverride?.trimmingCharacters(in: .whitespacesAndNewlines),
           !pemOverride.isEmpty,
           let extracted = AirTTYOpenSSHPublicKey.extractPublicKeyLine(fromPEM: pemOverride) {
            return extracted
        }
        if let profilePub = AirTTYOpenSSHPublicKey.normalizedPublicKeyLine(from: resolvedIdentity?.publicKey) {
            return profilePub
        }
        if isKeychainKey,
           let storedMetaPub = CredentialsStore.resolveStoredKeychainPublicKeyLine(
               for: configuration, credentialStore: credentialStore
           ) {
            return storedMetaPub
        }
        return CredentialsStore.resolveCompanionPublicKeyLine(for: configuration)
    }

    private static func expandedIdentityFiles(_ configuration: SSHConnectionConfiguration) -> [String] {
        configuration.identityFiles
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.lowercased().hasPrefix("keychain://") && !$0.lowercased().hasPrefix("se://") }
            .map { NSString(string: $0).expandingTildeInPath }
    }

    private static func resolveIdentity(
        for identityID: UUID?,
        explicit: SSHIdentityProfile?
    ) -> SSHIdentityProfile? {
        guard let identityID else { return explicit }
        if let explicit, explicit.id == identityID {
            return explicit
        }
        return SSHIdentityRegistry.shared.profile(for: identityID)
    }

    private static func publicKeyAlgorithm(from publicKey: String?) -> String? {
        guard let trimmed = publicKey?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        guard let token = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" }).first.map(String.init),
              !token.isEmpty,
              !token.contains("-cert-v01@openssh.com"),
              !token.contains("\r"), !token.contains("\n"), !token.contains("\0") else {
            return nil
        }
        return token
    }

    static func expandedKeyPath(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        return NSString(string: raw).expandingTildeInPath
    }

    static func readSavedPassword(
        for configuration: SSHConnectionConfiguration,
        from store: any CredentialsStoring
    ) throws -> String? {
        if let reference = configuration.credentialRef,
           let saved = try store.readPassword(for: reference), !saved.isEmpty {
            return saved
        }
        if let identityID = configuration.identityID,
           let shared = try store.readIdentityPassword(for: identityID), !shared.isEmpty {
            return shared
        }
        return nil
    }

    static func readSavedPassphrase(
        for configuration: SSHConnectionConfiguration,
        from store: any CredentialsStoring
    ) throws -> String? {
        if let identityID = configuration.identityID,
           let shared = try store.readIdentityPassphrase(for: identityID), !shared.isEmpty {
            return shared
        }
        if let reference = configuration.credentialRef,
           let saved = try store.readPassphrase(for: reference), !saved.isEmpty {
            return saved
        }
        return nil
    }
}
#endif
