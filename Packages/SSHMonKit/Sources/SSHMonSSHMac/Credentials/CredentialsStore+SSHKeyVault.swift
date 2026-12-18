#if os(macOS)
import Foundation
import SSHMonCore

struct CredentialBookmarkResolver: Sendable {
    let resolve: @Sendable (Data, URL.BookmarkResolutionOptions, inout Bool) throws -> URL

    static let system = Self { data, options, stale in
        try URL(resolvingBookmarkData: data, options: options, relativeTo: nil, bookmarkDataIsStale: &stale)
    }

    func url(for base64: String) throws -> URL? {
        guard let data = Data(base64Encoded: base64), !data.isEmpty else { return nil }
        let silent: URL.BookmarkResolutionOptions = [.withoutUI, .withoutMounting]
        // Older bookmarks may lack a security scope. A stale result ends both attempts
        // and must also prevent the caller from trying a stored path.
        for options in [silent.union(.withSecurityScope), silent] {
            var stale = false
            let url = try? resolve(data, options, &stale)
            guard !stale else { throw AirTTYCredentialReadError.stale }
            if let url { return url }
        }
        return nil
    }
}

public extension CredentialsStoring {
    func saveSSHPrivateKey(_ pem: String, for serverID: UUID) throws {
        let ref = CredentialsStore.sshPrivateKeyReference(for: serverID)
        if let metaStore = self as? any CredentialsPublicKeyMetadataProviding {
            try metaStore.save(pem, reference: ref, publicKeyMetadata: AirTTYOpenSSHPublicKey.extractPublicKeyLine(fromPEM: pem))
        } else {
            try save(pem, reference: ref)
        }
    }

    func readSSHPrivateKey(for serverID: UUID) throws -> String? {
        try read(reference: CredentialsStore.sshPrivateKeyReference(for: serverID))
    }

    func deleteSSHPrivateKey(for serverID: UUID) throws {
        try delete(reference: CredentialsStore.sshPrivateKeyReference(for: serverID))
    }

    func resolvePrivateKeyPEM(for configuration: SSHConnectionConfiguration) -> String? {
        CredentialsStore.resolvePrivateKeyPEM(for: configuration, credentialStore: self)
    }
}

public extension CredentialsStore {
    private static let maxReadableKeyBytes = 256 * 1024

    static func sshPrivateKeyReference(for serverID: UUID) -> String {
        "sshkey:server:\(serverID.uuidString.lowercased())"
    }

    static func serverID(fromKeychainPrivateKeyPath path: String) -> UUID? {
        let prefix = "keychain://server/"
        guard path.lowercased().hasPrefix(prefix) else { return nil }
        let suffix = String(path.dropFirst(prefix.count))
            .trimmingCharacters(in: CharacterSet(charactersIn: "/").union(.whitespacesAndNewlines))
        return UUID(uuidString: suffix)
    }

    static func makeSecurityScopedBookmarkBase64(for url: URL) throws -> String {
        let data = try url.bookmarkData(
            options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        return data.base64EncodedString()
    }

    static func resolvePrivateKeyPEM(
        for configuration: SSHConnectionConfiguration,
        credentialStore: (any CredentialsStoring)?
    ) -> String? {
        try? resolvePrivateKeyPEM(for: configuration, credentialStore: credentialStore, bookmarks: .system)
    }

    internal static func resolvePrivateKeyPEM(
        for configuration: SSHConnectionConfiguration,
        credentialStore: (any CredentialsStoring)?,
        bookmarks: CredentialBookmarkResolver
    ) throws -> String? {
        if let override = configuration.privateKeyPEMOverride, !override.isEmpty {
            return override
        }

        if let rawPath = configuration.identityFile, rawPath.hasPrefix("keychain://") {
            if let store = configuration.revisionStore(credentialStore) {
                if let serverID = serverID(fromKeychainPrivateKeyPath: rawPath) {
                    let pem = try? store.readSSHPrivateKey(for: serverID)
                    if let pem, !pem.isEmpty { return pem }
                    // A published field is authoritative even if deleted or unreadable.
                    if configuration.credentialFields?[sshPrivateKeyReference(for: serverID)] != nil { return nil }
                }
                if let configID = UUID(uuidString: configuration.identifier),
                   let pem = try? store.readSSHPrivateKey(for: configID),
                   !pem.isEmpty {
                    return pem
                }
                if let pem = try? store.read(reference: rawPath), !pem.isEmpty {
                    return pem
                }
            }
            return nil
        }

        if let bookmarkBase64 = configuration.privateKeyBookmarkBase64,
           !bookmarkBase64.isEmpty,
           let pem = try readPEMFromBookmarkBase64(bookmarkBase64, bookmarks: bookmarks) {
            return pem
        }

        if let rawPath = configuration.identityFile,
           !rawPath.isEmpty,
           !rawPath.lowercased().hasPrefix("keychain://"),
           !rawPath.lowercased().hasPrefix("se://") {
            let expanded = NSString(string: rawPath).expandingTildeInPath
            if let pem = readBoundedKeyFile(at: URL(fileURLWithPath: expanded)) {
                return pem
            }
        }

        return nil
    }

    static func resolveCertificateAuthorizedKey(for configuration: SSHConnectionConfiguration) -> String? {
        try? resolveCertificateAuthorizedKey(for: configuration, bookmarks: .system)
    }

    internal static func resolveCertificateAuthorizedKey(
        for configuration: SSHConnectionConfiguration,
        bookmarks: CredentialBookmarkResolver
    ) throws -> String? {
        if let inline = configuration.certificatePEMOverride?.trimmingCharacters(in: .whitespacesAndNewlines),
           !inline.isEmpty {
            return inline
        }
        if let certBookmark = configuration.certificateBookmarkBase64,
           !certBookmark.isEmpty,
           let text = try readPEMFromBookmarkBase64(certBookmark, bookmarks: bookmarks)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !text.isEmpty {
            return text
        }
        if let certPath = configuration.certificatePath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !certPath.isEmpty {
            let expanded = NSString(string: certPath).expandingTildeInPath
            if let text = readBoundedKeyFile(at: URL(fileURLWithPath: expanded))?.trimmingCharacters(in: .whitespacesAndNewlines),
               !text.isEmpty {
                return text
            }
        }
        if let rawKey = configuration.identityFile?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawKey.isEmpty,
           !rawKey.lowercased().hasPrefix("keychain://"),
           !rawKey.lowercased().hasPrefix("se://") {
            let expanded = NSString(string: rawKey).expandingTildeInPath
            let base = expanded.hasSuffix(".pub") ? String(expanded.dropLast(4)) : expanded
            let companion = base + "-cert.pub"
            if let text = readBoundedKeyFile(at: URL(fileURLWithPath: companion))?.trimmingCharacters(in: .whitespacesAndNewlines),
               !text.isEmpty {
                return text
            }
        }
        return nil
    }

    static func resolveCertificatePublicBlob(for configuration: SSHConnectionConfiguration) -> Data? {
        guard let line = resolveCertificateAuthorizedKey(for: configuration) else { return nil }
        let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard parts.count >= 2, parts[0].contains("-cert-v01@openssh.com") else { return nil }
        return Data(base64Encoded: String(parts[1]))
    }

    /// Reads non-secret public key metadata stored alongside Keychain/vault private keys (never reads secret data).
    static func resolveStoredKeychainPublicKeyLine(
        for configuration: SSHConnectionConfiguration,
        credentialStore: (any CredentialsStoring)?
    ) -> String? {
        guard let metaStore = configuration.revisionStore(credentialStore) as? any CredentialsPublicKeyMetadataProviding else {
            return nil
        }
        if let identityID = configuration.identityID,
           let pub = metaStore.readPublicKeyMetadata(reference: identityPrivateKeyReference(for: identityID)) {
            return pub
        }
        if let rawPath = configuration.identityFile?.trimmingCharacters(in: .whitespacesAndNewlines),
           rawPath.lowercased().hasPrefix("keychain://") {
            if let pathIdentityID = identityID(fromKeychainPrivateKeyPath: rawPath),
               let pub = metaStore.readPublicKeyMetadata(reference: identityPrivateKeyReference(for: pathIdentityID)) {
                return pub
            }
            if let channelID = jumpChannelID(fromKeychainPrivateKeyPath: rawPath),
               let pub = metaStore.readPublicKeyMetadata(reference: jumpPrivateKeyReference(for: channelID)) {
                return pub
            }
            if let serverID = serverID(fromKeychainPrivateKeyPath: rawPath),
               let pub = metaStore.readPublicKeyMetadata(reference: sshPrivateKeyReference(for: serverID)) {
                return pub
            }
            if let configID = UUID(uuidString: configuration.identifier),
               let pub = metaStore.readPublicKeyMetadata(reference: sshPrivateKeyReference(for: configID)) {
                return pub
            }
            if let pub = metaStore.readPublicKeyMetadata(reference: rawPath) {
                return pub
            }
        }
        return nil
    }

    /// Reads ONLY companion `.pub` files for file/bookmark private keys without ever reading private key secrets.
    static func resolveCompanionPublicKeyLine(for configuration: SSHConnectionConfiguration) -> String? {
        try? resolveCompanionPublicKeyLine(for: configuration, bookmarks: .system)
    }

    internal static func resolveCompanionPublicKeyLine(
        for configuration: SSHConnectionConfiguration,
        bookmarks: CredentialBookmarkResolver
    ) throws -> String? {
        var candidatePaths: [String] = []
        if let rawKey = configuration.identityFile?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawKey.isEmpty,
           !rawKey.lowercased().hasPrefix("keychain://"),
           !rawKey.lowercased().hasPrefix("se://") {
            let expanded = NSString(string: rawKey).expandingTildeInPath
            candidatePaths.append(expanded.hasSuffix(".pub") ? expanded : expanded + ".pub")
        }
        if let bookmarkBase64 = configuration.privateKeyBookmarkBase64,
           !bookmarkBase64.isEmpty,
           let url = try bookmarks.url(for: bookmarkBase64) {
            let path = url.path
            candidatePaths.append(path.hasSuffix(".pub") ? path : path + ".pub")
        }
        for path in candidatePaths {
            if let text = readBoundedKeyFile(at: URL(fileURLWithPath: path)),
               let normalized = AirTTYOpenSSHPublicKey.normalizedPublicKeyLine(from: text) {
                return normalized
            }
        }
        return nil
    }

    private static func readPEMFromBookmarkBase64(
        _ base64: String, bookmarks: CredentialBookmarkResolver
    ) throws -> String? {
        guard let url = try bookmarks.url(for: base64) else { return nil }
        let started = url.startAccessingSecurityScopedResource()
        defer {
            if started {
                url.stopAccessingSecurityScopedResource()
            }
        }
        return readBoundedKeyFile(at: url)
    }

    private static func readBoundedKeyFile(at url: URL) -> String? {
        guard FileManager.default.isReadableFile(atPath: url.path) else { return nil }
        if let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]) {
            if values.isRegularFile == false { return nil }
            if let size = values.fileSize, size > maxReadableKeyBytes { return nil }
        }
        guard let data = try? Data(contentsOf: url),
              data.count <= maxReadableKeyBytes,
              let text = String(data: data, encoding: .utf8),
              !text.isEmpty else {
            return nil
        }
        return text
    }
}
#endif
